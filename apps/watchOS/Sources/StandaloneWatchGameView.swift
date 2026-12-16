import CoreGraphics
import SwiftUI
import WatchKit

/// View model driving the 30 fps Standalone `320x240` ARM NEON Watch Engine (`WatchEngineBridge`).
@MainActor
final class StandaloneWatchEngineModel: ObservableObject {
    enum SteeringInputMode: String {
        case wristTilt = "TILT"
        case crown = "CROWN"
    }

    @Published private(set) var currentFrame: CGImage?
    @Published private(set) var speedMph: Int = 0
    @Published private(set) var gamePhase: XG2GamePhase = XG2_PHASE_BOOT_OR_ATTRACT
    @Published private(set) var rasterMs: Double = 0
    @Published private(set) var bootError: String = ""
    @Published private(set) var isBooting: Bool = false

    @Published var steeringMode: SteeringInputMode = .crown
    @Published var crownSteerValue: Double = 0
    @Published var autoThrottle: Bool = true
    @Published var attractClockOverlay: Bool = false
    @Published var audioMuted: Bool = WatchEngineBridge.shared().isAudioMuted {
        didSet {
            if WatchEngineBridge.shared().isAudioMuted != audioMuted {
                WatchEngineBridge.shared().isAudioMuted = audioMuted
            }
        }
    }

    @Published var selectedTrackId: UInt8 = 0
    @Published var selectedBikeId: UInt8 = 0

    private var laserPulseUntil: TimeInterval = 0
    private var missilePulseUntil: TimeInterval = 0
    private var startPulseUntil: TimeInterval = 0
    private var padPumpTimer: Timer?
    private var bridgeSessionToken: UInt64 = 0
    private var bootTask: Task<Void, Never>?

    var isMenuOrAttractPhase: Bool {
        gamePhase == XG2_PHASE_BOOT_OR_ATTRACT || gamePhase == XG2_PHASE_FRONTEND_MENU
    }

    func startIfRomReady(romReceiver: WatchRomReceiver, motionController: WatchMotionController) {
        audioMuted = WatchEngineBridge.shared().isAudioMuted
        guard romReceiver.isRomInstalled else {
            teardownSession(motionController: motionController)
            return
        }

        let sessionToken = WatchEngineBridge.shared().acquireSessionToken()
        bridgeSessionToken = sessionToken
        let romPath = romReceiver.romFileURL.path
        let docsPath = romReceiver.documentsDirectoryURL.path

        bootTask?.cancel()
        isBooting = !WatchEngineBridge.shared().isEngineStarted

        let handler: XG2WatchFrameHandler = { [weak self] cgImage, snapshot, ms in
            guard let self, self.bridgeSessionToken == sessionToken else { return }
            self.currentFrame = cgImage
            self.speedMph = WatchMotionController.sanitizeSpeedMph(snapshot.speed_mph)
            self.gamePhase = snapshot.phase
            self.rasterMs = ms
            if (snapshot.pulse_flags & UInt32(XG2_PULSE_MACH1_BOOM)) != 0 {
                WKInterfaceDevice.current().play(.notification)
            }
        }

        // Boot / resume off MainActor; bridge enforces `sessionToken` ownership so a superseded task never clobbers a newer session.
        bootTask = Task { [weak self, weak romReceiver, weak motionController] in
            let (ok, errString): (Bool, String) = await Task.detached(priority: .userInitiated) {
                var nsErr: NSString?
                let started = WatchEngineBridge.shared().start(
                    withRomPath: romPath,
                    documentsDirPath: docsPath,
                    sessionToken: sessionToken,
                    frameHandler: handler,
                    errorMessage: &nsErr
                )
                return (started, (nsErr as String?) ?? "Boot failed")
            }.value

            romReceiver?.recheckDivergence()

            guard !Task.isCancelled, let self, self.bridgeSessionToken == sessionToken else {
                // Scene became inactive, tore down, or started a newer session; ensure this token stays torn down.
                WatchEngineBridge.shared().teardownSessionToken(sessionToken)
                return
            }
            self.isBooting = false
            if !ok {
                self.bootError = errString
                return
            }
            self.bootError = ""
            WatchEngineBridge.shared().setPaused(false, forSessionToken: sessionToken)
            if let motionController {
                self.syncMotionMode(motionController: motionController)
                self.startPadPump(motionController: motionController, sessionToken: sessionToken)
            }
        }
    }

    func pauseForSceneInactive(motionController: WatchMotionController) {
        // Revoke active session token immediately so an in-flight background boot cannot unpause while the scene is inactive.
        teardownSession(motionController: motionController)
    }

    func teardownSession(motionController: WatchMotionController) {
        let token = bridgeSessionToken
        bridgeSessionToken = 0
        bootTask?.cancel()
        bootTask = nil
        isBooting = false
        stopPadPump(motionController: motionController)
        if token != 0 {
            WatchEngineBridge.shared().teardownSessionToken(token)
        }
    }

    func toggleSteeringMode(motionController: WatchMotionController) {
        steeringMode = (steeringMode == .crown) ? .wristTilt : .crown
        if steeringMode == .wristTilt {
            motionController.recalibrateNeutralPose()
        } else {
            crownSteerValue = 0
        }
        syncMotionMode(motionController: motionController)
        WKInterfaceDevice.current().play(.click)
    }

    func triggerHotLap() {
        let accepted = WatchEngineBridge.shared().requestQuickRace(
            withTrack: selectedTrackId,
            bike: selectedBikeId,
            laps: 1
        )
        attractClockOverlay = false
        autoThrottle = true
        WKInterfaceDevice.current().play(accepted ? .start : .click)
    }

    func firePrimaryLaser() {
        let now = ProcessInfo.processInfo.systemUptime
        if isMenuOrAttractPhase {
            startPulseUntil = now + 0.16
        } else {
            laserPulseUntil = now + 0.18
        }
        WKInterfaceDevice.current().play(.click)
    }

    func fireSecondaryMissile() {
        missilePulseUntil = ProcessInfo.processInfo.systemUptime + 0.16
        WKInterfaceDevice.current().play(.directionUp)
    }

    // MARK: - Internal Input Pump

    private func syncMotionMode(motionController: WatchMotionController) {
        motionController.setStandaloneMotionActive(steeringMode == .wristTilt)
    }

    private func startPadPump(motionController: WatchMotionController, sessionToken: UInt64) {
        padPumpTimer?.invalidate()
        padPumpTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self, weak motionController] _ in
            Task { @MainActor in
                guard let self, self.bridgeSessionToken == sessionToken else { return }
                self.pushCurrentPadState(motionController: motionController)
            }
        }
    }

    private func stopPadPump(motionController: WatchMotionController) {
        padPumpTimer?.invalidate()
        padPumpTimer = nil
        motionController.setStandaloneMotionActive(false)
        WatchEngineBridge.shared().setExternalPadStickX(0, stickY: 0, buttons: 0, active: false)
    }

    private func pushCurrentPadState(motionController: WatchMotionController?) {
        if attractClockOverlay && gamePhase == XG2_PHASE_BOOT_OR_ATTRACT {
            WatchEngineBridge.shared().setExternalPadStickX(0, stickY: 0, buttons: 0, active: false)
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        var stickX: Int8 = 0
        var stickY: Int8 = 0
        var buttons: UInt16 = 0

        if steeringMode == .wristTilt, let mc = motionController {
            let snap = mc.currentStandalonePadSnapshot()
            stickX = snap.stickX
            stickY = snap.stickY
            if (snap.buttons & UInt16(XG2_BTN_CRIGHT)) != 0 {
                buttons |= UInt16(XG2_BTN_CRIGHT)
            }
            if (snap.buttons & UInt16(XG2_BTN_R)) != 0 {
                buttons |= UInt16(XG2_BTN_R)
            }
        } else {
            let clamped = min(80.0, max(-80.0, crownSteerValue))
            stickX = Int8(clamped.rounded())
        }

        if autoThrottle && (gamePhase == XG2_PHASE_RACING || gamePhase == XG2_PHASE_COUNTDOWN) {
            buttons |= UInt16(XG2_BTN_Z)  // Standard N64 Accelerate
        }
        if now < laserPulseUntil {
            buttons |= UInt16(XG2_BTN_A)  // Primary pulse laser / confirm
        }
        if now < missilePulseUntil {
            buttons |= UInt16(XG2_BTN_CRIGHT)  // Standard N64 Use Pick-Up
        }
        if now < startPulseUntil {
            buttons |= UInt16(XG2_BTN_START) | UInt16(XG2_BTN_A)
        }

        let active = (stickX != 0) || (stickY != 0) || (buttons != 0) || (gamePhase == XG2_PHASE_RACING)
        WatchEngineBridge.shared().setExternalPadStickX(stickX, stickY: stickY, buttons: buttons, active: active)
    }
}

/// Mode 2: Standalone `320x240` 30 fps ARM NEON Watch Engine with 1-Lap Hot Lap & Live 3D Attract Clock.
struct StandaloneWatchGameView: View {
    @ObservedObject var romReceiver: WatchRomReceiver
    @ObservedObject var motionController: WatchMotionController
    let onSwitchToPaired: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = StandaloneWatchEngineModel()

    private static let clockFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        return df
    }()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if romReceiver.isRomInstalled {
                liveGameSurface
            } else {
                romTransferWaitingView
            }
        }
        .focusable()
        .digitalCrownRotation(
            $model.crownSteerValue,
            from: -80.0,
            through: 80.0,
            by: 2.5,
            sensitivity: .medium,
            isContinuous: false,
            isHapticFeedbackEnabled: true
        )
        .onAppear {
            romReceiver.refreshRomPresence()
            if scenePhase == .active && romReceiver.isRomInstalled {
                model.startIfRomReady(romReceiver: romReceiver, motionController: motionController)
            }
        }
        .onChange(of: romReceiver.isRomInstalled) { _, installed in
            if installed {
                if scenePhase == .active {
                    model.startIfRomReady(romReceiver: romReceiver, motionController: motionController)
                }
            } else {
                model.teardownSession(motionController: motionController)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                if romReceiver.isRomInstalled {
                    model.startIfRomReady(romReceiver: romReceiver, motionController: motionController)
                }
            } else {
                model.pauseForSceneInactive(motionController: motionController)
            }
        }
        .onDisappear {
            model.teardownSession(motionController: motionController)
        }
    }

    // MARK: - Live Viewport + Minimal Overlay Controls

    private var liveGameSurface: some View {
        VStack(spacing: 3) {
            topOverlayBar

            ZStack {
                if let frame = model.currentFrame {
                    Image(decorative: frame, scale: 1.0)
                        .resizable()
                        .interpolation(.medium)
                        .aspectRatio(4.0 / 3.0, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                        .aspectRatio(4.0 / 3.0, contentMode: .fit)
                        .overlay {
                            if !model.bootError.isEmpty {
                                Text(model.bootError)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.red)
                                    .multilineTextAlignment(.center)
                                    .padding(6)
                            } else {
                                ProgressView()
                            }
                        }
                }

                viewportFireOverlay

                if model.attractClockOverlay {
                    TimelineView(.everyMinute) { context in
                        Text(Self.clockFormatter.string(from: context.date))
                            .font(.system(size: 34, weight: .black, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(Color(red: 0.16, green: 0.98, blue: 0.90))
                            .shadow(color: .black.opacity(0.85), radius: 4, x: 0, y: 1)
                            .allowsHitTesting(false)
                            .accessibilityLabel("Live attract clock")
                            .accessibilityValue(Self.clockFormatter.string(from: context.date))
                    }
                }

                if !romReceiver.statusNote.isEmpty {
                    VStack {
                        Spacer()
                        Text(romReceiver.statusNote)
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.75), in: Capsule())
                            .padding(.bottom, 3)
                    }
                    .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            bottomControlBar
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var viewportFireOverlay: some View {
        let actionLabel = model.isMenuOrAttractPhase ? "Select menu option" : "Fire twin lasers"
        let tapBtn = Button {
            model.firePrimaryLaser()
        } label: {
            Color.clear
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(actionLabel)

        if #available(watchOS 11.0, *) {
            tapBtn.handGestureShortcut(.primaryAction)
        } else {
            tapBtn
        }
    }

    private var topOverlayBar: some View {
        HStack(spacing: 4) {
            Button {
                onSwitchToPaired()
            } label: {
                Text("LINK")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color(red: 0.14, green: 0.94, blue: 0.88))
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(Color.white.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Switch to paired WristLink controller")

            Spacer(minLength: 2)

            Button {
                model.attractClockOverlay.toggle()
                WKInterfaceDevice.current().play(.click)
            } label: {
                Image(systemName: model.attractClockOverlay ? "clock.fill" : "clock")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(model.attractClockOverlay ? .black : .white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        model.attractClockOverlay
                            ? Color(red: 0.16, green: 0.98, blue: 0.90)
                            : Color.white.opacity(0.12),
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Live attract clock overlay")
            .accessibilityValue(model.attractClockOverlay ? "On" : "Off")

            Button {
                model.audioMuted.toggle()
            } label: {
                Image(systemName: model.audioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Game audio")
            .accessibilityValue(model.audioMuted ? "Muted" : "Active")
        }
    }

    private var bottomControlBar: some View {
        HStack(spacing: 4) {
            Button {
                model.triggerHotLap()
            } label: {
                Text("HOT LAP")
                    .font(.system(size: 9, weight: .heavy, design: .monospaced))
                    .foregroundStyle(.black)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4.5)
                    .background(Color(red: 1.0, green: 0.82, blue: 0.16), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Start 1-lap Hot Lap race")

            Button {
                model.toggleSteeringMode(motionController: motionController)
            } label: {
                Text(model.steeringMode.rawValue)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4.5)
                    .background(Color.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Steering input mode")
            .accessibilityValue(model.steeringMode == .crown ? "Digital Crown" : "Wrist tilt")

            Button {
                model.fireSecondaryMissile()
            } label: {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4.5)
                    .background(Color(red: 0.92, green: 0.26, blue: 0.18), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Fire heavy missile")
        }
    }

    // MARK: - Waiting for User-Supplied WatchConnectivity ROM

    private var romTransferWaitingView: some View {
        VStack(spacing: 8) {
            HStack {
                Button {
                    onSwitchToPaired()
                } label: {
                    Text("LINK")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color(red: 0.14, green: 0.94, blue: 0.88))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Switch to paired WristLink controller")
                Spacer()
            }

            Spacer(minLength: 2)

            if romReceiver.isValidating {
                ProgressView()
            } else {
                Image(systemName: "applewatch.radiowaves.left.and.right")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(Color(red: 0.16, green: 0.96, blue: 0.88))
            }

            Text("SEND .Z64")
                .font(.system(size: 13, weight: .heavy, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(1)

            if !romReceiver.statusNote.isEmpty {
                Text(romReceiver.statusNote)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }

            Spacer(minLength: 2)

            Button {
                romReceiver.refreshRomPresence()
                WKInterfaceDevice.current().play(.click)
            } label: {
                Text("CHECK")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Check Watch Documents folder for transferred ROM")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }
}
