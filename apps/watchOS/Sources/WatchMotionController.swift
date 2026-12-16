import Foundation
import Network
import WatchKit
import WristStickKit

/// Manages 100 Hz Apple Watch motion steering (`MotionSteeringFilter`), orthogonal recoil missile
/// detection (`RecoilImpulseDetector`), `WKExtendedRuntimeSession` + `isAutorotating` keep-alive,
/// and 100 Hz `WristLinkClient` UDP streaming / telemetry haptics.
@MainActor
final class WatchMotionController: NSObject, ObservableObject {
    enum ConnectionStatus: Equatable {
        case scanning
        case connected(String)
        case error(String)
    }

    // MARK: - Published UI State (throttled to ~30 Hz for smooth Watch rendering)
    @Published private(set) var stickX: Int8 = 0
    @Published private(set) var stickY: Int8 = 0
    @Published private(set) var normalizedSteer: Double = 0
    @Published private(set) var isSteerLocked: Bool = false
    @Published private(set) var recoilFlashActive: Bool = false

    @Published var autoThrottleEnabled: Bool = true {
        didSet { syncButtonConfigToWorker() }
    }

    @Published private(set) var connectionStatus: ConnectionStatus = .scanning
    @Published private(set) var discoveredCount: Int = 0
    @Published var hostAddress: String = "127.0.0.1"
    @Published var hostPortText: String = "49264"

    // Validated Safe Display Telemetry from Host
    @Published private(set) var displaySpeedMph: Int = 0
    @Published private(set) var shieldNorm: Float = 1.0
    @Published private(set) var energyNorm: Float = 1.0
    @Published private(set) var lap: UInt8 = 1
    @Published private(set) var totalLaps: UInt8 = 3
    @Published private(set) var position: UInt8 = 1
    @Published private(set) var isSupersonic: Bool = false

    // MARK: - Runtime Dependencies
    private let motionSource = CoreMotionSource(sampleRateHz: 100.0)
    private let wristClient = WristLinkClient()
    private let worker = MotionPipelineWorker()
    private var extendedSession: WKExtendedRuntimeSession?
    private var fallbackTickTimer: Timer?
    private var directConnectTask: Task<Void, Never>?
    private var pairedSessionGeneration: UInt64 = 0
    private var pairedStreamingActive = false
    private var standaloneMotionActive = false

    override init() {
        super.init()
        configureClientCallbacks()
    }

    nonisolated static func sanitizeSpeedMph(_ raw: Float) -> Int {
        guard raw.isFinite else { return 0 }
        let clamped = min(9999.0, max(0.0, Double(raw)))
        return Int(clamped.rounded())
    }

    nonisolated static func sanitizeUnitNorm(_ raw: Float, fallback: Float = 0.0) -> Float {
        guard raw.isFinite else { return fallback }
        return min(1.0, max(0.0, raw))
    }

    // MARK: - Mode & Scene Lifecycle

    func activatePairedController() {
        guard !pairedStreamingActive else { return }
        pairedSessionGeneration &+= 1
        pairedStreamingActive = true
        worker.setPairedStreamingEnabled(true)
        enableAutorotationAndExtendedSession()
        syncButtonConfigToWorker()
        startMotionPipeline()
        wristClient.startBonjourDiscovery(autoConnectFirst: true)
    }

    func deactivatePairedController() {
        guard pairedStreamingActive else { return }
        pairedSessionGeneration &+= 1
        pairedStreamingActive = false
        directConnectTask?.cancel()
        directConnectTask = nil
        worker.setPairedStreamingEnabled(false)
        wristClient.disconnect()
        connectionStatus = .scanning
        discoveredCount = 0
        if !standaloneMotionActive {
            stopMotionPipelineAndExtendedSession()
        }
    }

    func setStandaloneMotionActive(_ active: Bool) {
        standaloneMotionActive = active
        if active {
            enableAutorotationAndExtendedSession()
            syncButtonConfigToWorker()
            startMotionPipeline()
        } else if !pairedStreamingActive {
            stopMotionPipelineAndExtendedSession()
        }
    }

    // MARK: - User Actions

    func recalibrateNeutralPose() {
        motionSource.recalibrateZeroPose()
        worker.requestFilterZeroReset()
        WKInterfaceDevice.current().play(.click)
    }

    /// Fires twin primary pulse lasers (`XG2_BTN_A`), triggered by screen tap or Apple Watch Double Tap.
    func triggerPrimaryLaserBurst() {
        worker.pulsePrimaryLaser(durationSeconds: 0.16)
    }

    func setPrimaryLaserHeld(_ held: Bool) {
        worker.setPrimaryLaserHeld(held)
    }

    /// Manually triggers armed secondary pick-up / missile (`XG2_BTN_CRIGHT`) with Taptic rail-kick.
    func triggerMissileManual() {
        worker.pulseMissile(durationSeconds: 0.14)
        playMissileRailKickHaptic()
    }

    func requestRemoteQuickRace() {
        worker.flagQuickRaceNextPacket()
        WKInterfaceDevice.current().play(.start)
    }

    func connectDirectHost() {
        guard pairedStreamingActive else { return }
        let trimmedHost = hostAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, let port = UInt16(hostPortText), port > 0 else {
            connectionStatus = .error("Port")
            return
        }

        directConnectTask?.cancel()
        let expectedGen = pairedSessionGeneration
        connectionStatus = .scanning

        directConnectTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.wristClient.connect(host: trimmedHost, port: port)
                guard !Task.isCancelled,
                      self.pairedStreamingActive,
                      self.pairedSessionGeneration == expectedGen else {
                    return
                }
                self.connectionStatus = .connected("\(trimmedHost):\(port)")
                WKInterfaceDevice.current().play(.success)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled,
                      self.pairedStreamingActive,
                      self.pairedSessionGeneration == expectedGen else {
                    return
                }
                self.connectionStatus = .error("Unreachable")
            }
        }
    }

    func restartBonjourScan() {
        guard pairedStreamingActive else { return }
        directConnectTask?.cancel()
        directConnectTask = nil
        connectionStatus = .scanning
        wristClient.startBonjourDiscovery(autoConnectFirst: true)
    }

    /// Snapshot of current 100 Hz worker steering/button state for Standalone 240p mode.
    func currentStandalonePadSnapshot() -> (stickX: Int8, stickY: Int8, buttons: UInt16) {
        worker.currentPadSnapshot()
    }

    // MARK: - Internal Helpers

    private func syncButtonConfigToWorker() {
        worker.setAutoThrottle(autoThrottleEnabled)
    }

    private func enableAutorotationAndExtendedSession() {
        WKApplication.shared().isAutorotating = true
        if extendedSession == nil || extendedSession?.state == .invalid {
            let session = WKExtendedRuntimeSession()
            session.delegate = self
            session.start()
            extendedSession = session
        }
    }

    private func stopMotionPipelineAndExtendedSession() {
        motionSource.stop()
        fallbackTickTimer?.invalidate()
        fallbackTickTimer = nil
        extendedSession?.invalidate()
        extendedSession = nil
        WKApplication.shared().isAutorotating = false
    }

    private func startMotionPipeline() {
        let client = wristClient
        let workerRef = worker

        if motionSource.isAvailable {
            fallbackTickTimer?.invalidate()
            fallbackTickTimer = nil
            motionSource.start { [weak self] sample in
                let result = workerRef.ingest(sample: sample)
                if result.sendPairedUDP {
                    client.sendControl(result.packet)
                }
                if result.recoilTriggered {
                    Task { @MainActor [weak self] in
                        guard let self, self.pairedStreamingActive || self.standaloneMotionActive else { return }
                        self.playMissileRailKickHaptic()
                    }
                }
                if result.shouldPublishUI {
                    Task { @MainActor [weak self] in
                        guard let self, self.pairedStreamingActive || self.standaloneMotionActive else { return }
                        self.stickX = result.steering.stickX
                        self.stickY = result.steering.stickY
                        self.normalizedSteer = result.steering.normalizedSteer
                        self.isSteerLocked = result.steering.isSteerLocked
                    }
                }
            }
        } else if fallbackTickTimer == nil {
            fallbackTickTimer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self] _ in
                let now = ProcessInfo.processInfo.systemUptime
                let sample = MotionSample(timestamp: now, rollRad: 0)
                let result = workerRef.ingest(sample: sample)
                if result.sendPairedUDP {
                    client.sendControl(result.packet)
                }
                if result.shouldPublishUI {
                    Task { @MainActor [weak self] in
                        guard let self, self.pairedStreamingActive || self.standaloneMotionActive else { return }
                        self.stickX = result.steering.stickX
                        self.stickY = result.steering.stickY
                    }
                }
            }
        }
    }

    private func playMissileRailKickHaptic() {
        WKInterfaceDevice.current().play(.directionUp)
        recoilFlashActive = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            self?.recoilFlashActive = false
        }
    }

    private func configureClientCallbacks() {
        wristClient.onDiscoveredEndpoints = { [weak self] endpoints in
            let count = endpoints.count
            Task { @MainActor [weak self] in
                guard let self, self.pairedStreamingActive else { return }
                self.discoveredCount = count
            }
        }

        wristClient.onStateChange = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.pairedStreamingActive else { return }
                switch state {
                case .ready:
                    if case .connected = self.connectionStatus {
                        break
                    } else {
                        self.connectionStatus = .connected("LINKED")
                    }
                case .waiting, .preparing, .setup:
                    self.connectionStatus = .scanning
                case .failed:
                    self.connectionStatus = .error("Retry")
                case .cancelled:
                    self.connectionStatus = .scanning
                @unknown default:
                    break
                }
            }
        }

        wristClient.onTelemetryPacket = { [weak self] packet in
            let machBoom = (packet.pulseFlags & UInt32(XG2_PULSE_MACH1_BOOM)) != 0
            let safeSpeed = Self.sanitizeSpeedMph(packet.speedMph)
            let safeShield = Self.sanitizeUnitNorm(packet.shieldNorm, fallback: 1.0)
            let safeEnergy = Self.sanitizeUnitNorm(packet.energyNorm, fallback: 1.0)
            Task { @MainActor [weak self] in
                guard let self, self.pairedStreamingActive else { return }
                self.displaySpeedMph = safeSpeed
                self.shieldNorm = safeShield
                self.energyNorm = safeEnergy
                self.lap = max(1, packet.lap)
                self.totalLaps = max(1, packet.totalLaps)
                self.position = max(1, packet.position)
                self.isSupersonic = packet.isSupersonicActive
                if machBoom {
                    WKInterfaceDevice.current().play(.notification)
                }
            }
        }
    }
}

extension WatchMotionController: WKExtendedRuntimeSessionDelegate {
    nonisolated func extendedRuntimeSessionDidStart(_ extendedRuntimeSession: WKExtendedRuntimeSession) {}

    nonisolated func extendedRuntimeSessionWillExpire(_ extendedRuntimeSession: WKExtendedRuntimeSession) {
        Task { @MainActor [weak self] in
            guard let self, self.pairedStreamingActive || self.standaloneMotionActive else { return }
            WKInterfaceDevice.current().play(.retry)
        }
    }

    nonisolated func extendedRuntimeSession(
        _ extendedRuntimeSession: WKExtendedRuntimeSession,
        didInvalidateWith reason: WKExtendedRuntimeSessionInvalidationReason,
        error: (any Error)?
    ) {}
}

// MARK: - Lock-Protected 100 Hz Motion + Packet Builder

private final class MotionPipelineWorker: @unchecked Sendable {
    struct StepResult: Sendable {
        var steering: SteeringOutput
        var packet: ControlPacket
        var recoilTriggered: Bool
        var shouldPublishUI: Bool
        var sendPairedUDP: Bool
    }

    private let lock = NSLock()
    private var steeringFilter = MotionSteeringFilter()
    private var recoilDetector = RecoilImpulseDetector(
        configuration: RecoilImpulseConfiguration(
            preLockG: 0.9,
            steerLockDuration: 0.15,
            triggerG: 1.8,
            minimumPositiveJerkGPerSec: 5.0,
            cooldownDuration: 0.25
        )
    )

    private var sequence: UInt32 = 0
    private var autoThrottle: Bool = true
    private var pairedUDPActive: Bool = false
    private var laserHeld: Bool = false
    private var laserUntilUptime: TimeInterval = 0
    private var missileUntilUptime: TimeInterval = 0
    private var pendingZeroReset: Bool = false
    private var pendingQuickRaceFlag: Bool = false
    private var lastUIPublishTimestamp: TimeInterval = 0
    private var lastSteering: SteeringOutput = .neutral
    private var lastButtons: UInt16 = UInt16(XG2_BTN_Z)

    func setAutoThrottle(_ enabled: Bool) {
        lock.lock()
        autoThrottle = enabled
        lock.unlock()
    }

    func setPairedStreamingEnabled(_ enabled: Bool) {
        lock.lock()
        pairedUDPActive = enabled
        lock.unlock()
    }

    func setPrimaryLaserHeld(_ held: Bool) {
        lock.lock()
        laserHeld = held
        lock.unlock()
    }

    func pulsePrimaryLaser(durationSeconds: TimeInterval) {
        let until = ProcessInfo.processInfo.systemUptime + durationSeconds
        lock.lock()
        laserUntilUptime = max(laserUntilUptime, until)
        lock.unlock()
    }

    func pulseMissile(durationSeconds: TimeInterval) {
        let until = ProcessInfo.processInfo.systemUptime + durationSeconds
        lock.lock()
        missileUntilUptime = max(missileUntilUptime, until)
        lock.unlock()
    }

    func requestFilterZeroReset() {
        lock.lock()
        pendingZeroReset = true
        lock.unlock()
    }

    func flagQuickRaceNextPacket() {
        lock.lock()
        pendingQuickRaceFlag = true
        lock.unlock()
    }

    func currentPadSnapshot() -> (stickX: Int8, stickY: Int8, buttons: UInt16) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        let btns = computeButtonsLocked(nowUptime: now)
        return (lastSteering.stickX, lastSteering.stickY, btns)
    }

    func ingest(sample: MotionSample) -> StepResult {
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let micros = UInt64(nowUptime * 1_000_000.0)

        lock.lock()
        defer { lock.unlock() }

        if pendingZeroReset {
            steeringFilter.calibrateZeroPose(from: sample)
            steeringFilter.clearSteerLock()
            recoilDetector.reset()
            pendingZeroReset = false
        }

        let (steering, recoil) = recoilDetector.process(sample: sample, steeringFilter: &steeringFilter)
        if recoil.didTrigger {
            missileUntilUptime = max(missileUntilUptime, nowUptime + 0.14)
        }

        lastSteering = steering
        let buttons = computeButtonsLocked(nowUptime: nowUptime)
        lastButtons = buttons

        var flags: WristLinkWire.ControlFlags = []
        if recoil.didTrigger { flags.insert(.recoilImpulseFired) }
        if steering.isSteerLocked { flags.insert(.steerLocked) }
        if steering.driftLeft { flags.insert(.driftLeft) }
        if steering.driftRight { flags.insert(.driftRight) }
        if pendingQuickRaceFlag {
            flags.insert(.quickRaceRequested)
            pendingQuickRaceFlag = false
        }

        sequence &+= 1
        let pkt = ControlPacket(
            sequence: sequence,
            stickX: steering.stickX,
            stickY: steering.stickY,
            buttons: buttons,
            selectSlot: -1,
            flags: flags.rawValue,
            timestampMicros: micros
        )

        let publishUI = recoil.didTrigger || (sample.timestamp - lastUIPublishTimestamp) >= 0.032
        if publishUI {
            lastUIPublishTimestamp = sample.timestamp
        }

        return StepResult(
            steering: steering,
            packet: pkt,
            recoilTriggered: recoil.didTrigger,
            shouldPublishUI: publishUI,
            sendPairedUDP: pairedUDPActive
        )
    }

    private func computeButtonsLocked(nowUptime: TimeInterval) -> UInt16 {
        var buttons: UInt16 = 0
        if autoThrottle {
            buttons |= UInt16(XG2_BTN_Z)  // Standard N64 Accelerate
        }
        if laserHeld || nowUptime < laserUntilUptime {
            buttons |= UInt16(XG2_BTN_A)  // Primary pulse laser / confirm
        }
        if nowUptime < missileUntilUptime {
            buttons |= UInt16(XG2_BTN_CRIGHT)  // Standard N64 Use Pick-Up
        }
        if lastSteering.driftLeft || lastSteering.driftRight {
            buttons |= UInt16(XG2_BTN_R)  // Standard N64 Quick Turn
        }
        return buttons
    }
}
