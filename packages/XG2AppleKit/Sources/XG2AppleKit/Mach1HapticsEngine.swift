import Foundation

/// Discrete transient haptic shock/impact kinds planned per game frame.
public enum HapticTransientKind: String, Sendable, Equatable {
    /// Peak `1.0 / 1.0` sonic shockwave emitted upon crossing the ~750 MPH Mach-1 sound barrier.
    case mach1SonicShockwave
    /// Crisp high-sharpness recoil snap when firing heavy ordinance.
    case missileFired
    /// Heavy hull impact thud on weapon or wall collision.
    case shieldHit
    /// Super Nitro plasma ignition punch.
    case nitroBoost
    /// Subtle recharge pulse while riding over an energy/shield pool.
    case energyPool
}

/// A single transient haptic event scheduled for the current frame.
public struct HapticTransientCommand: Sendable, Equatable {
    public var kind: HapticTransientKind
    public var intensity: Float
    public var sharpness: Float

    public init(kind: HapticTransientKind, intensity: Float, sharpness: Float) {
        self.kind = kind
        self.intensity = min(1.0, max(0.0, intensity))
        self.sharpness = min(1.0, max(0.0, sharpness))
    }
}

/// Deterministic per-frame output of `Mach1HapticsEngine.planHaptics(prev:curr:)`.
public struct HapticFramePlan: Sendable, Equatable {
    /// Continuous turbine intensity (`[0.15 -> 0.85]` subsonic, `0.0` in supersonic silence).
    public var continuousIntensity: Float
    /// Continuous turbine sharpness (`[0.20 -> 0.90]` subsonic, `0.0` in supersonic silence).
    public var continuousSharpness: Float
    /// True while riding above the Mach-1 barrier in frictionless supersonic silence.
    public var isSupersonicSilence: Bool
    /// Ordered transient shockwaves/impacts to fire on this tick.
    public var transients: [HapticTransientCommand]

    public init(
        continuousIntensity: Float,
        continuousSharpness: Float,
        isSupersonicSilence: Bool,
        transients: [HapticTransientCommand]
    ) {
        self.continuousIntensity = continuousIntensity
        self.continuousSharpness = continuousSharpness
        self.isSupersonicSilence = isSupersonicSilence
        self.transients = transients
    }
}

/// Supersonic Mach-1 Sonic Boom -> Supersonic Frictionless Silence haptics planner and driver.
public struct Mach1HapticsEngine: Sendable {
    /// Nominal Mach-1 sound barrier speed in MPH.
    public static let mach1SpeedMph: Float = 750.0
    public static let subsonicMinIntensity: Float = 0.15
    public static let subsonicMaxIntensity: Float = 0.85
    public static let subsonicMinSharpness: Float = 0.20
    public static let subsonicMaxSharpness: Float = 0.90

    private var previousTelemetry: XG2LiveTelemetry?

    public init() {}

    public mutating func reset() {
        previousTelemetry = nil
    }

    /// Stateful frame-by-frame convenience planner.
    public mutating func nextPlan(for curr: XG2LiveTelemetry) -> HapticFramePlan {
        let plan = Self.planHaptics(prev: previousTelemetry, curr: curr)
        previousTelemetry = curr
        return plan
    }

    /// Pure deterministic state-machine planner:
    /// - `0..<750 mph` (`!curr.isSupersonic`): continuous turbine vibration ramping intensity `[0.15 -> 0.85]`
    ///   and sharpness `[0.20 -> 0.90]`.
    /// - Transition `!prev.isSupersonic -> curr.isSupersonic` (or `XG2_PULSE_MACH1_BOOM`): emits a peak
    ///   `1.0` intensity / `1.0` sharpness Mach-1 Sonic Shockwave transient, then **immediately drops
    ///   continuous intensity to `0.0`** (supersonic frictionless silence) for as long as `isSupersonic == true`.
    /// - Emits crisp transients for `XG2_PULSE_MISSILE_FIRED`, `XG2_PULSE_SHIELD_HIT`, and `XG2_PULSE_NITRO_BOOST`.
    public static func planHaptics(
        prev: XG2LiveTelemetry?,
        curr: XG2LiveTelemetry
    ) -> HapticFramePlan {
        if curr.phase == .paused {
            return HapticFramePlan(
                continuousIntensity: 0.0,
                continuousSharpness: 0.0,
                isSupersonicSilence: false,
                transients: []
            )
        }

        var transients: [HapticTransientCommand] = []

        let wasSupersonic = prev?.isSupersonic ?? false
        let crossedMach1 = (!wasSupersonic && curr.isSupersonic) || curr.pulseFlags.contains(.mach1Boom)
        if crossedMach1 {
            transients.append(
                HapticTransientCommand(
                    kind: .mach1SonicShockwave,
                    intensity: 1.0,
                    sharpness: 1.0
                )
            )
        }

        if curr.pulseFlags.contains(.missileFired) {
            transients.append(
                HapticTransientCommand(
                    kind: .missileFired,
                    intensity: 0.92,
                    sharpness: 0.88
                )
            )
        }

        if curr.pulseFlags.contains(.shieldHit) {
            transients.append(
                HapticTransientCommand(
                    kind: .shieldHit,
                    intensity: 0.95,
                    sharpness: 0.35
                )
            )
        }

        if curr.pulseFlags.contains(.nitroBoost) {
            transients.append(
                HapticTransientCommand(
                    kind: .nitroBoost,
                    intensity: 0.90,
                    sharpness: 0.78
                )
            )
        }

        if curr.pulseFlags.contains(.energyPool) {
            transients.append(
                HapticTransientCommand(
                    kind: .energyPool,
                    intensity: 0.35,
                    sharpness: 0.65
                )
            )
        }

        if curr.isSupersonic {
            // Signature XG2 Mach-1 audio/haptic cutout: frictionless supersonic silence!
            return HapticFramePlan(
                continuousIntensity: 0.0,
                continuousSharpness: 0.0,
                isSupersonicSilence: true,
                transients: transients
            )
        }

        let clampedSpeed = min(mach1SpeedMph, max(0.0, curr.speedMph))
        let progress = clampedSpeed / mach1SpeedMph
        let intensity = subsonicMinIntensity + (subsonicMaxIntensity - subsonicMinIntensity) * progress
        let sharpness = subsonicMinSharpness + (subsonicMaxSharpness - subsonicMinSharpness) * progress

        return HapticFramePlan(
            continuousIntensity: intensity,
            continuousSharpness: sharpness,
            isSupersonicSilence: false,
            transients: transients
        )
    }
}

#if canImport(CoreHaptics) && (os(iOS) || os(macOS))
import CoreHaptics

/// Testable internal seam over `CHHapticAdvancedPatternPlayer` so lifecycle and error-recovery
/// invariants can be verified deterministically without physical Taptic hardware.
internal protocol HapticContinuousPlaying: AnyObject {
    func startImmediate() throws
    func stopImmediate() throws
    func updateContinuous(intensity: Float, sharpness: Float) throws
}

/// Testable internal seam over `CHHapticEngine`.
internal protocol HapticEngineControlling: AnyObject {
    var onReset: (@Sendable () -> Void)? { get set }
    var onStopped: (@Sendable () -> Void)? { get set }
    func startSync() throws
    func stopAsync(completion: @escaping @Sendable () -> Void)
    func makeContinuousTurbinePlayer() throws -> HapticContinuousPlaying
    func playTransients(_ commands: [HapticTransientCommand]) throws
}

private final class SystemCHContinuousPlayer: HapticContinuousPlaying {
    private let player: CHHapticAdvancedPatternPlayer

    init(player: CHHapticAdvancedPatternPlayer) {
        self.player = player
    }

    func startImmediate() throws {
        try player.start(atTime: CHHapticTimeImmediate)
    }

    func stopImmediate() throws {
        try player.stop(atTime: CHHapticTimeImmediate)
    }

    func updateContinuous(intensity: Float, sharpness: Float) throws {
        let params = [
            CHHapticDynamicParameter(
                parameterID: .hapticIntensityControl,
                value: intensity,
                relativeTime: 0
            ),
            CHHapticDynamicParameter(
                parameterID: .hapticSharpnessControl,
                value: sharpness,
                relativeTime: 0
            )
        ]
        try player.sendParameters(params, atTime: CHHapticTimeImmediate)
    }
}

private final class SystemCHEngineAdapter: HapticEngineControlling {
    private let engine: CHHapticEngine

    var onReset: (@Sendable () -> Void)? {
        didSet {
            let callback = onReset
            engine.resetHandler = {
                callback?()
            }
        }
    }

    var onStopped: (@Sendable () -> Void)? {
        didSet {
            let callback = onStopped
            engine.stoppedHandler = { _ in
                callback?()
            }
        }
    }

    init() throws {
        let created = try CHHapticEngine()
        created.isAutoShutdownEnabled = false
        self.engine = created
    }

    func startSync() throws {
        try engine.start()
    }

    func stopAsync(completion: @escaping @Sendable () -> Void) {
        engine.stop { _ in
            completion()
        }
    }

    func makeContinuousTurbinePlayer() throws -> HapticContinuousPlaying {
        let baseEvent = CHHapticEvent(
            eventType: .hapticContinuous,
            parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: 1.0),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.5)
            ],
            relativeTime: 0,
            duration: 30.0
        )
        let pattern = try CHHapticPattern(events: [baseEvent], parameters: [])
        let advPlayer = try engine.makeAdvancedPlayer(with: pattern)
        advPlayer.loopEnabled = true
        return SystemCHContinuousPlayer(player: advPlayer)
    }

    func playTransients(_ commands: [HapticTransientCommand]) throws {
        guard !commands.isEmpty else { return }
        let events = commands.enumerated().map { idx, cmd in
            CHHapticEvent(
                eventType: .hapticTransient,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: cmd.intensity),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: cmd.sharpness)
                ],
                relativeTime: TimeInterval(idx) * 0.008
            )
        }
        let pattern = try CHHapticPattern(events: events, parameters: [])
        let oneShot = try engine.makePlayer(with: pattern)
        try oneShot.start(atTime: CHHapticTimeImmediate)
    }
}

/// Live `CoreHaptics` driver executing `HapticFramePlan` commands via `CHHapticEngine`
/// and a persistent `CHHapticAdvancedPatternPlayer`.
///
/// All mutable engine, player, playback-intent, and callback state is owned by a single
/// serial lock so `start()`, `stop()`, `apply(_:)`, and off-main `resetHandler`/`stoppedHandler`
/// callbacks never race.
public final class Mach1CoreHapticsDriver: @unchecked Sendable {
    private let lock = NSLock()
    private let hardwareSupportsHaptics: @Sendable () -> Bool
    private let makeEngine: @Sendable () throws -> HapticEngineControlling

    private var engine: HapticEngineControlling?
    private var continuousPlayer: HapticContinuousPlaying?
    private var engineGeneration: UInt64 = 0
    private var wantsPlayback = false
    private var isEngineRunning = false
    private var isContinuousActive = false
    private var isStoppingEngine = false

    public convenience init() {
        self.init(
            hardwareSupportsHaptics: { CHHapticEngine.capabilitiesForHardware().supportsHaptics },
            makeEngine: { try SystemCHEngineAdapter() }
        )
    }

    internal init(
        hardwareSupportsHaptics: @escaping @Sendable () -> Bool,
        makeEngine: @escaping @Sendable () throws -> HapticEngineControlling
    ) {
        self.hardwareSupportsHaptics = hardwareSupportsHaptics
        self.makeEngine = makeEngine
    }

    public var supportsHaptics: Bool {
        hardwareSupportsHaptics()
    }

    internal var debugSnapshot: (wantsPlayback: Bool, isEngineRunning: Bool, isContinuousActive: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (wantsPlayback, isEngineRunning, isContinuousActive)
    }

    public func start() throws {
        guard supportsHaptics else { return }

        lock.lock()
        defer { lock.unlock() }

        wantsPlayback = true

        // If a previous engine is still completing an asynchronous stop(), retire its generation
        // and create a fresh engine instance so its pending stop completion cannot clobber the new run.
        if engine == nil || isStoppingEngine {
            engineGeneration &+= 1
            let generation = engineGeneration
            isStoppingEngine = false
            continuousPlayer = nil
            isContinuousActive = false
            isEngineRunning = false

            let created = try makeEngine()
            created.onReset = { [weak self] in
                self?.handleEngineReset(generation: generation)
            }
            created.onStopped = { [weak self] in
                self?.handleEngineStopped(generation: generation)
            }
            engine = created
        }

        guard let activeEngine = engine else { return }
        if !isEngineRunning {
            do {
                try activeEngine.startSync()
                isEngineRunning = true
            } catch {
                isEngineRunning = false
                throw error
            }
        }

        if continuousPlayer == nil {
            continuousPlayer = try activeEngine.makeContinuousTurbinePlayer()
            isContinuousActive = false
        }
    }

    public func stop() {
        let engineToStop: HapticEngineControlling?
        let stopGeneration: UInt64

        lock.lock()
        wantsPlayback = false
        isEngineRunning = false
        if isContinuousActive {
            try? continuousPlayer?.stopImmediate()
        }
        isContinuousActive = false
        continuousPlayer = nil
        engineToStop = engine
        stopGeneration = engineGeneration
        if engineToStop != nil {
            isStoppingEngine = true
        }
        lock.unlock()

        engineToStop?.stopAsync { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard self.engineGeneration == stopGeneration else { return }
            self.isStoppingEngine = false
            // If start() was requested again on this same generation (unlikely because start creates
            // a new generation while isStoppingEngine is true), leave that new generation intact.
        }
    }

    /// Applies a deterministic `HapticFramePlan` to the live `CHHapticEngine`.
    public func apply(_ plan: HapticFramePlan) {
        lock.lock()
        defer { lock.unlock() }

        guard wantsPlayback, isEngineRunning, !isStoppingEngine, let activeEngine = engine else {
            return
        }

        if !plan.transients.isEmpty {
            try? activeEngine.playTransients(plan.transients)
        }

        if continuousPlayer == nil {
            continuousPlayer = try? activeEngine.makeContinuousTurbinePlayer()
            isContinuousActive = false
        }
        guard let player = continuousPlayer else { return }

        if plan.continuousIntensity <= 0.0001 {
            if isContinuousActive {
                try? player.updateContinuous(intensity: 0.0, sharpness: 0.0)
            }
        } else {
            if !isContinuousActive {
                do {
                    try player.startImmediate()
                    isContinuousActive = true
                } catch {
                    // Leave isContinuousActive == false so subsequent frames retry cleanly.
                    isContinuousActive = false
                    return
                }
            }
            do {
                try player.updateContinuous(
                    intensity: plan.continuousIntensity,
                    sharpness: plan.continuousSharpness
                )
            } catch {
                // Player invalidated (e.g. mid-reset); force recreation/restart on next frame.
                isContinuousActive = false
            }
        }
    }

    private func handleEngineReset(generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }

        guard engineGeneration == generation else { return }
        continuousPlayer = nil
        isContinuousActive = false
        isEngineRunning = false

        // Never auto-restart after an explicit stop().
        guard wantsPlayback, !isStoppingEngine, let activeEngine = engine else {
            return
        }

        do {
            try activeEngine.startSync()
            isEngineRunning = true
            continuousPlayer = try? activeEngine.makeContinuousTurbinePlayer()
        } catch {
            isEngineRunning = false
        }
    }

    private func handleEngineStopped(generation: UInt64) {
        lock.lock()
        defer { self.lock.unlock() }

        guard engineGeneration == generation else { return }
        isEngineRunning = false
        isContinuousActive = false
        continuousPlayer = nil
    }
}
#endif
