import CoreGraphics
import DuoDeckKit
import SwiftUI
import UIKit
import XG2AppleKit

/// Root foldable cockpit view adapting across Clamshell 115°, Tabletop 180° 2P Face-to-Face, Tent, Cover, and Full Canvas.
struct DuoCockpitRootView: View {
    @Bindable var session: DuoGameSessionController

    var body: some View {
        let _ = session.simulationController.simulatedPosture
        DuoCockpitScene(
            simulationController: session.simulationController,
            prefersTwoPlayerTabletop: session.prefersTwoPlayerTabletop,
            onMetricsChanged: { metrics in
                session.applyLayoutMetrics(metrics)
            },
            primaryViewport: { metrics in
                primaryPane(for: metrics)
            },
            cockpitDeck: { metrics in
                clamshellBottomDeck(for: metrics)
            },
            secondaryViewport: { metrics in
                if metrics.posture == .tabletopTwoPlayerFaceToFace {
                    tabletopPlayerTwoPane
                } else {
                    Color.clear
                }
            }
        )
        .background(
            HardwareHingeObserverRepresentable { hasDivision, status, angle in
                session.updateHardwareHingeObservation(
                    hasDivisionRegion: hasDivision,
                    hingeStatus: status,
                    hingeAngleRadians: angle
                )
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        )
        .background(Color.black)
        .ignoresSafeArea()
        .sheet(item: $session.pendingShareGhostLink) { item in
            GhostActivityShareSheet(activityItems: [item.url])
                .presentationDetents([.medium, .large])
        }
        .alert(
            "Ghost Challenge Error",
            isPresented: Binding(
                get: { session.ghostShareErrorMessage != nil },
                set: { if !$0 { session.ghostShareErrorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                session.ghostShareErrorMessage = nil
            }
        } message: {
            Text(session.ghostShareErrorMessage ?? "")
        }
        .confirmationDialog(
            "Pair Apple Watch?",
            isPresented: $session.isPresentingWatchPairDialog,
            titleVisibility: .visible,
            presenting: session.dialogWatchPairingCandidate
        ) { candidate in
            Button("Pair Watch (\(candidate.displayHost))") {
                session.approveWatchPairing(candidate)
            }
            Button("Block Device", role: .destructive) {
                session.blockWatchPairing(candidate)
            }
            Button(session.isTiltSteeringEnabled ? "Disable iPhone Tilt" : "Enable iPhone Tilt") {
                session.toggleTiltSteering()
            }
            Button("Cancel", role: .cancel) {}
        } message: { candidate in
            Text("Allow WristStick controller at \(candidate.displayHost) to steer Player 1?")
        }
    }

    // MARK: - Primary Pane (Clamshell Windshield / Tabletop P1 / Full & Tent Canvas)

    @ViewBuilder
    private func primaryPane(for metrics: DuoLayoutMetrics) -> some View {
        switch metrics.posture {
        case .clamshellCockpit:
            // 100% HUD-free panoramic Metal + EDR windshield
            ZStack(alignment: .bottom) {
                    XG2MetalViewportRepresentable(role: .primary, prefersEDR: true)
                    .accessibilityLabel("Primary 3D windshield")

                LinearGradient(
                    colors: [
                        session.telemetry.bikeTheme.primaryColor.opacity(0.65),
                        session.telemetry.bikeTheme.secondaryColor.opacity(0.45)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(height: 1.5)
                .accessibilityHidden(true)
            }

        case .tabletopTwoPlayerFaceToFace:
            let p1Tint = session.telemetry.bikeTheme.primaryColor
            ZStack {
                XG2MetalViewportRepresentable(role: .primary, prefersEDR: true)
                    .accessibilityLabel("Player 1 3D viewport")

                VStack {
                    HStack(alignment: .top, spacing: 8) {
                        PlayerCornerBadge(label: "P1", tint: p1Tint)
                        ActionPillButton(
                            icon: "play.fill",
                            title: "START",
                            isActive: false,
                            tint: .white.opacity(0.90),
                            accessibleLabel: "Player 1 start or pause game"
                        ) {
                            session.pulseButton(.start, frames: 5, player: 0)
                        }
                        ActionPillButton(
                            icon: "person.2.fill",
                            title: "1P EXIT",
                            isActive: true,
                            tint: session.telemetry.bikeTheme.secondaryColor,
                            accessibleLabel: "Exit two-player tabletop mode"
                        ) {
                            session.toggleTwoPlayerTabletop()
                        }
                        if session.isTabletopRearWindowOpen(player: 0) {
                            TabletopRearViewInsetView(
                                cgImage: session.rearMirrorImage,
                                label: "P1 REAR",
                                theme: session.telemetry.bikeTheme,
                                tint: p1Tint
                            )
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 10)

                    Spacer()

                    CompactTouchDriveBar(
                        session: session,
                        playerIndex: 0,
                        tint: p1Tint
                    )
                    .padding(.horizontal, 12)
                    .padding(.bottom, 28)
                }
                .safeAreaPadding(.horizontal)
            }

        case .fullCanvas, .tentArcade, .coverCompact:
            let isTent: Bool = {
                if case .tentArcade = metrics.posture { return true }
                return false
            }()
            ZStack(alignment: .bottom) {
                XG2MetalViewportRepresentable(role: .primary, prefersEDR: true)
                    .accessibilityLabel("Primary 3D viewport")

                FloatingSingleScreenDock(session: session)
                    .padding(.horizontal, 12)
                    .padding(.bottom, isTent ? 12 : 28)
                    .safeAreaPadding(.horizontal)
                    .safeAreaPadding(.bottom, 4)
            }
        }
    }

    // MARK: - Tabletop 180° Player 2 Pane (Rotated .pi by DuoCockpitContainerView)

    private var tabletopPlayerTwoPane: some View {
        let p2Tint = session.telemetry.bikeTheme.secondaryColor
        return ZStack {
            XG2MetalViewportRepresentable(role: .secondary, prefersEDR: true)
                .accessibilityLabel("Player 2 3D viewport")

            VStack {
                HStack(alignment: .top, spacing: 8) {
                    PlayerCornerBadge(label: "P2", tint: p2Tint)
                    if !session.isSoloRaceActiveInTabletop {
                        ActionPillButton(
                            icon: "play.fill",
                            title: "START",
                            isActive: false,
                            tint: .white.opacity(0.90),
                            accessibleLabel: "Player 2 start or pause game"
                        ) {
                            session.pulseButton(.start, frames: 5, player: 1)
                        }
                        .frame(width: 92)
                    }
                    Spacer()
                    if !session.isSoloRaceActiveInTabletop && session.isTabletopRearWindowOpen(player: 1) {
                        TabletopRearViewInsetView(
                            cgImage: session.tabletopRearMirrorImageP2,
                            label: "P2 REAR",
                            theme: session.telemetry.bikeTheme,
                            tint: p2Tint
                        )
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)

                Spacer()

                if !session.isSoloRaceActiveInTabletop {
                    CompactTouchDriveBar(
                        session: session,
                        playerIndex: 1,
                        tint: p2Tint
                    )
                    .padding(.horizontal, 12)
                    // Extra rotated bottom clearance (58pt) keeps P2's controls clear of Dynamic Island & posture pill
                    .padding(.bottom, 58)
                }
            }
        }
    }

    // MARK: - Clamshell Bottom Cyber-Bike Cockpit Deck

    private func clamshellBottomDeck(for metrics: DuoLayoutMetrics) -> some View {
        let theme = session.telemetry.bikeTheme
        _ = metrics

        let deckBody = VStack(spacing: 2) {
            ZStack(alignment: .bottom) {
                CyberBikeCockpitView(
                    telemetry: session.telemetry,
                    onSelectWeaponSlot: { slot in
                        session.selectWeaponSlot(slot)
                    },
                    onTriggerNitro: {
                        session.triggerSuperNitro()
                    },
                    rearMirror: {
                        LiveRearMirrorSlotView(
                            cgImage: session.rearMirrorImage,
                            theme: theme
                        )
                    }
                )
                .scaleEffect(0.94, anchor: .top)
                .padding(.bottom, -13)

                // Full 20-item visual bay overlay so tactical ordinance IDs outside XG2AppleKit's 9-case
                // summary enum display their active bay slot and short code.
                if let tacticalPickup = session.armedTacticalPickup {
                    TacticalArmedWeaponBayOverlay(
                        telemetry: session.telemetry,
                        pickup: tacticalPickup,
                        theme: theme,
                        onFire: { session.selectWeaponSlot(tacticalPickup.bayIndex) }
                    )
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityChildren {
                CockpitAuthenticAccessibilityChildren(
                    session: session,
                    hasLiveRearMirror: session.rearMirrorImage != nil
                )
            }

            // Quick Tactical Actions: 1-Lap Hot Lap, Ghost Challenge, Tilt/Watch, 2P Tabletop, Start
            HStack(spacing: 5) {
                ActionPillButton(
                    icon: "flag.checkered",
                    title: "HOT LAP",
                    isActive: false,
                    tint: theme.primaryColor,
                    minHeight: 26,
                    accessibleLabel: "Start 1-lap hot lap quick race"
                ) {
                    session.triggerOneLapHotLap()
                }

                ActionPillButton(
                    icon: "sparkles",
                    title: session.ghostStatusBadge ?? "GHOST",
                    isActive: session.isGhostHologramArmed,
                    tint: Color.cyan,
                    minHeight: 26,
                    accessibleLabel: "Ghost challenge hologram and deep link share"
                ) {
                    session.toggleOrShareGhostChallenge()
                }

                WatchOrTiltActionPill(session: session, tint: theme.secondaryColor, minHeight: 26)

                ActionPillButton(
                    icon: "person.2.fill",
                    title: "2P",
                    isActive: session.isTwoPlayerTabletopActive,
                    tint: theme.secondaryColor,
                    minHeight: 26,
                    accessibleLabel: "Enter two-player 180 degree tabletop mode"
                ) {
                    session.toggleTwoPlayerTabletop()
                }
                .accessibilityValue(session.isTwoPlayerTabletopActive ? "On" : "Off")

                ActionPillButton(
                    icon: "play.fill",
                    title: "START",
                    isActive: false,
                    tint: .white.opacity(0.88),
                    minHeight: 26,
                    accessibleLabel: "Start or pause game"
                ) {
                    session.pulseButton(.start, frames: 5, player: 0)
                }
            }

            CompactTouchDriveBar(
                session: session,
                playerIndex: 0,
                tint: theme.primaryColor,
                isCompact: true
            )
        }
        .padding(.horizontal, 10)
        .padding(.top, 1)
        .padding(.bottom, 2)

        return ViewThatFits(in: .vertical) {
            deckBody
            ScrollView(.vertical, showsIndicators: false) {
                deckBody
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(red: 0.02, green: 0.03, blue: 0.06))
    }
}

// MARK: - CAMetalLayer UIKit Bridge

enum MetalViewportRole {
    case primary
    case secondary
}

struct XG2MetalViewportRepresentable: UIViewRepresentable {
    var role: MetalViewportRole
    var prefersEDR: Bool = true

    func makeUIView(context: Context) -> XG2MetalViewportView {
        let view = XG2MetalViewportView(frame: .zero)
        view.prefersEDR = prefersEDR
        attach(view)
        return view
    }

    func updateUIView(_ uiView: XG2MetalViewportView, context: Context) {
        uiView.prefersEDR = prefersEDR
        attach(uiView)
    }

    static func dismantleUIView(_ uiView: XG2MetalViewportView, coordinator: ()) {
        IOSXG2EngineHost.shared.detach(uiView.metalLayer)
    }

    private func attach(_ view: XG2MetalViewportView) {
        let host = IOSXG2EngineHost.shared
        let ds = view.metalLayer.drawableSize
        switch role {
        case .primary:
            host.attachPrimaryMetalLayer(view.metalLayer, drawableSize: ds)
        case .secondary:
            host.attachSecondaryMetalLayer(view.metalLayer, drawableSize: ds)
        }
    }
}

// MARK: - Live 256x96 3D Rear Threat Corridor Feed Slot

private struct LiveRearMirrorSlotView: View {
    var cgImage: CGImage?
    var theme: XG2BikeTheme

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let cgImage {
                Image(decorative: cgImage, scale: 1.0, orientation: .up)
                    .resizable()
                    .interpolation(.medium)
                    .scaledToFill()
            } else {
                XG2DefaultRearMirrorPlaceholder(theme: theme)
            }

            Text("3D REAR")
                .font(.system(size: 8, weight: .black, design: .monospaced))
                .foregroundStyle(theme.primaryColor.opacity(0.90))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.58), in: Capsule())
                .padding(4)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(cgImage != nil ? "3D rear threat corridor active" : "3D rear threat corridor standby")
    }
}

private struct TabletopRearViewInsetView: View {
    var cgImage: CGImage?
    var label: String
    var theme: XG2BikeTheme
    var tint: Color

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let cgImage {
                Image(decorative: cgImage, scale: 1.0, orientation: .up)
                    .resizable()
                    .interpolation(.medium)
                    .scaledToFill()
            } else {
                XG2DefaultRearMirrorPlaceholder(theme: theme)
            }

            Text(label)
                .font(.system(size: 7.5, weight: .black, design: .monospaced))
                .foregroundStyle(tint)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(Color.black.opacity(0.65), in: Capsule())
                .padding(3)
                .accessibilityHidden(true)
        }
        .frame(width: 132, height: 50)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(tint.opacity(0.82), lineWidth: 1.2)
        )
        .shadow(color: .black.opacity(0.45), radius: 5, y: 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(cgImage != nil ? "\(label) 3D rear-view window active" : "\(label) rear-view window standby")
    }
}

// MARK: - Floating Glass Controls for Full / Tent / Cover Postures

private struct FloatingSingleScreenDock: View {
    var session: DuoGameSessionController

    var body: some View {
        let theme = session.telemetry.bikeTheme
        VStack(spacing: 6) {
            HStack(spacing: 5) {
                ActionPillButton(
                    icon: "flag.checkered",
                    title: "HOT LAP",
                    isActive: false,
                    tint: theme.primaryColor,
                    accessibleLabel: "Start 1-lap hot lap"
                ) {
                    session.triggerOneLapHotLap()
                }

                ActionPillButton(
                    icon: "sparkles",
                    title: session.ghostStatusBadge ?? "GHOST",
                    isActive: session.isGhostHologramArmed,
                    tint: .cyan,
                    accessibleLabel: "Ghost challenge hologram and share"
                ) {
                    session.toggleOrShareGhostChallenge()
                }

                WatchOrTiltActionPill(session: session, tint: theme.secondaryColor)

                ActionPillButton(
                    icon: "person.2.fill",
                    title: "2P",
                    isActive: session.isTwoPlayerTabletopActive,
                    tint: theme.secondaryColor,
                    accessibleLabel: "Toggle two-player 180 degree tabletop mode"
                ) {
                    session.toggleTwoPlayerTabletop()
                }
                .accessibilityValue(session.isTwoPlayerTabletopActive ? "On" : "Off")

                ActionPillButton(
                    icon: "play.fill",
                    title: "START",
                    isActive: false,
                    tint: .white.opacity(0.88),
                    accessibleLabel: "Start or pause game"
                ) {
                    session.pulseButton(.start, frames: 5, player: 0)
                }
            }

            CompactTouchDriveBar(
                session: session,
                playerIndex: 0,
                tint: theme.primaryColor
            )
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(theme.primaryColor.opacity(0.45), lineWidth: 1)
                )
        )
    }
}

// MARK: - Cancellation-Safe & VoiceOver-Operable 2-Axis Touch Steering + Trigger Bar

private struct CompactTouchDriveBar: View {
    var session: DuoGameSessionController
    var playerIndex: Int
    var tint: Color
    var isCompact: Bool = false

    @State private var localSteerNorm: Double = 0.0
    @State private var localPitchNorm: Double = 0.0
    @GestureState private var isDraggingSteer: Bool = false

    private func resetSteering() {
        if localSteerNorm != 0.0 || localPitchNorm != 0.0 {
            withAnimation(.spring(duration: 0.16)) {
                localSteerNorm = 0.0
                localPitchNorm = 0.0
            }
        }
        session.setTouchSteering(0.0, pitch: 0.0, player: playerIndex)
    }

    var body: some View {
        let utilHeight: CGFloat = isCompact ? 20 : 24
        let trigHeight: CGFloat = isCompact ? 26 : 30
        let steerHeight: CGFloat = isCompact ? 55 : 64
        let rowSpacing: CGFloat = isCompact ? 3 : 4
        let rearActive = session.isTabletopRearWindowOpen(player: playerIndex)

        VStack(spacing: rowSpacing) {
            utilityRow(utilHeight: utilHeight, rearActive: rearActive)
            HStack(spacing: 7) {
                steeringPad(steerHeight: steerHeight)
                triggerCluster(trigHeight: trigHeight, rowSpacing: rowSpacing)
            }
        }
    }

    @ViewBuilder
    private func utilityRow(utilHeight: CGFloat, rearActive: Bool) -> some View {
        // Stock N64 utility & camera controls across ALL postures & both players (menu.cpp:1606-1610):
        // DROP (C-Left Drop Pick-Up), LOOK (C-Up Reverse View), REAR (L Rear-View Window / 2P 3D Rear Window), CAM+ (D-Up Closer), CAM- (D-Down Farther)
        HStack(spacing: 4) {
            UtilityHoldPillButton(
                title: "DROP",
                icon: "eject.fill",
                tint: Color(red: 1.0, green: 0.56, blue: 0.24),
                minHeight: utilHeight,
                accessibleLabel: "Player \(playerIndex + 1) drop pickup",
                onAccessibleActivate: {
                    session.pulseButton(.cLeft, frames: 6, player: playerIndex)
                }
            ) { pressed in
                session.setButton(.cLeft, pressed: pressed, player: playerIndex)
            }

            UtilityHoldPillButton(
                title: "LOOK",
                icon: "arrow.uturn.backward",
                tint: .cyan,
                minHeight: utilHeight,
                accessibleLabel: "Player \(playerIndex + 1) reverse view",
                onAccessibleActivate: {
                    session.pulseButton(.cUp, frames: 30, player: playerIndex)
                }
            ) { pressed in
                session.setButton(.cUp, pressed: pressed, player: playerIndex)
            }

            UtilityHoldPillButton(
                title: "REAR",
                icon: "rectangle.inset.topright.filled",
                tint: tint,
                isToggledOn: rearActive,
                minHeight: utilHeight,
                accessibleLabel: "Player \(playerIndex + 1) rear-view window",
                onAccessibleActivate: {
                    session.activateAccessibleRearView(player: playerIndex)
                }
            ) { pressed in
                session.setRearViewButtonPressed(pressed, player: playerIndex)
            }

            UtilityHoldPillButton(
                title: "CAM+",
                icon: "plus.magnifyingglass",
                tint: Color.white.opacity(0.88),
                minHeight: utilHeight,
                accessibleLabel: "Player \(playerIndex + 1) camera closer",
                onAccessibleActivate: {
                    session.pulseButton(.dUp, frames: 6, player: playerIndex)
                }
            ) { pressed in
                session.setButton(.dUp, pressed: pressed, player: playerIndex)
            }

            UtilityHoldPillButton(
                title: "CAM-",
                icon: "minus.magnifyingglass",
                tint: Color.white.opacity(0.88),
                minHeight: utilHeight,
                accessibleLabel: "Player \(playerIndex + 1) camera farther",
                onAccessibleActivate: {
                    session.pulseButton(.dDown, frames: 6, player: playerIndex)
                }
            ) { pressed in
                session.setButton(.dDown, pressed: pressed, player: playerIndex)
            }
        }
    }

    @ViewBuilder
    private func steeringPad(steerHeight: CGFloat) -> some View {
        let steerPct = Int((localSteerNorm * 100.0).rounded())
        let pitchPct = Int((localPitchNorm * 100.0).rounded())
        // 2-axis touch steering & pitch track (X = steer left/right, Y = nose pitch/menu up/down)
        GeometryReader { geo in
            let width: CGFloat = max(1.0, geo.size.width)
            let height: CGFloat = max(1.0, geo.size.height)
            let puckX: CGFloat = (width * 0.5) + CGFloat(localSteerNorm) * (width * 0.38)
            let puckY: CGFloat = (height * 0.5) - CGFloat(localPitchNorm) * (height * 0.28)

            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(tint.opacity(0.45), lineWidth: 1.1)
                    )

                HStack {
                    Image(systemName: "chevron.left")
                    Spacer()
                    Capsule()
                        .fill(Color.white.opacity(0.18))
                        .frame(width: 2, height: 14)
                    Spacer()
                    Image(systemName: "chevron.right")
                }
                .font(.caption2.weight(.bold))
                .foregroundStyle(Color.white.opacity(0.50))
                .padding(.horizontal, 10)

                Circle()
                    .fill(tint)
                    .frame(width: 22, height: 22)
                    .shadow(color: tint.opacity(0.6), radius: 6)
                    .position(x: puckX, y: puckY)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isDraggingSteer) { _, state, _ in
                        state = true
                    }
                    .onChanged { value in
                        let dx: CGFloat = value.location.x - (width * 0.5)
                        let dy: CGFloat = (height * 0.5) - value.location.y
                        let normX = Double(dx / (width * 0.42))
                        let normY = Double(dy / (height * 0.42))
                        let clampedX = min(1.0, max(-1.0, normX))
                        let clampedY = min(1.0, max(-1.0, normY))
                        localSteerNorm = clampedX
                        localPitchNorm = clampedY
                        session.setTouchSteering(clampedX, pitch: clampedY, player: playerIndex)
                    }
                    .onEnded { _ in
                        resetSteering()
                    }
            )
            .onChange(of: isDraggingSteer) { _, dragging in
                // Guarantees touch cancellation (system gesture, incoming alert, fold transition) releases stick
                if !dragging {
                    resetSteering()
                }
            }
            .onDisappear {
                resetSteering()
            }
        }
        .frame(minHeight: steerHeight, maxHeight: steerHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Player \(playerIndex + 1) steering and pitch control")
        .accessibilityValue("Steer \(steerPct) percent, pitch \(pitchPct) percent")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                let next = min(1.0, localSteerNorm + 0.25)
                localSteerNorm = next
                session.nudgeAccessibleSteering(deltaX: 0.25, player: playerIndex)
            case .decrement:
                let next = max(-1.0, localSteerNorm - 0.25)
                localSteerNorm = next
                session.nudgeAccessibleSteering(deltaX: -0.25, player: playerIndex)
            @unknown default:
                break
            }
        }
        .accessibilityAction(named: "Pitch up") {
            let next = min(1.0, localPitchNorm + 0.5)
            localPitchNorm = next
            session.nudgeAccessiblePitch(deltaY: 0.5, player: playerIndex)
        }
        .accessibilityAction(named: "Pitch down") {
            let next = max(-1.0, localPitchNorm - 0.5)
            localPitchNorm = next
            session.nudgeAccessiblePitch(deltaY: -0.5, player: playerIndex)
        }
        .accessibilityAction(named: "D-Pad left") {
            session.pulseButton(.dLeft, frames: 6, player: playerIndex)
        }
        .accessibilityAction(named: "D-Pad right") {
            session.pulseButton(.dRight, frames: 6, player: playerIndex)
        }
        .accessibilityAction(named: "Center steering and pitch") {
            resetSteering()
        }
        .accessibilityAction(named: "Toggle rear-view window") {
            session.activateAccessibleRearView(player: playerIndex)
        }
    }

    @ViewBuilder
    private func triggerCluster(trigHeight: CGFloat, rowSpacing: CGFloat) -> some View {
        // Full stock N64 racing controls across ALL postures (Clamshell, Full Canvas, Tent, Cover, Tabletop P1 & P2):
        // Top row:    DRIFT (R Quick Turn), NITRO (C-Down Super Nitro), LASER (A Primary Pulse Laser / Confirm)
        // Bottom row: BRAKE (B Brake / Back), FIRE (C-Right Use Pick-Up), DRIVE (Z Accelerate + P1 cruise lock)
        VStack(spacing: rowSpacing) {
            HStack(spacing: 4) {
                HoldTriggerButton(
                    title: "DRIFT",
                    icon: "arrow.turn.up.right",
                    tint: Color(red: 0.52, green: 0.78, blue: 1.0),
                    isLocked: false,
                    height: trigHeight,
                    accessibleLabel: "Player \(playerIndex + 1) quick turn drift",
                    onAccessibleActivate: {
                        session.pulseButton(XG2GameplayInputMapping.driftSlide, frames: 10, player: playerIndex)
                    }
                ) { pressed in
                    session.setButton(XG2GameplayInputMapping.driftSlide, pressed: pressed, player: playerIndex)
                }

                HoldTriggerButton(
                    title: "NITRO",
                    icon: "flame.fill",
                    tint: session.telemetry.bikeTheme.secondaryColor,
                    isLocked: false,
                    height: trigHeight,
                    accessibleLabel: "Player \(playerIndex + 1) super nitro boost",
                    onAccessibleActivate: {
                        session.triggerSuperNitro(player: playerIndex)
                    }
                ) { pressed in
                    session.setButton(XG2GameplayInputMapping.superNitro, pressed: pressed, player: playerIndex)
                }

                HoldTriggerButton(
                    title: "LASER",
                    icon: "rays",
                    tint: .cyan,
                    isLocked: false,
                    height: trigHeight,
                    accessibleLabel: "Player \(playerIndex + 1) twin lasers",
                    onAccessibleActivate: {
                        session.pulseButton(XG2GameplayInputMapping.twinLaserAndConfirm, frames: 10, player: playerIndex)
                    }
                ) { pressed in
                    session.setButton(XG2GameplayInputMapping.twinLaserAndConfirm, pressed: pressed, player: playerIndex)
                }
            }

                HStack(spacing: 4) {
                    HoldTriggerButton(
                        title: "BRAKE",
                        icon: "octagon.fill",
                        tint: Color(red: 0.96, green: 0.72, blue: 0.22),
                        isLocked: false,
                        height: trigHeight,
                        accessibleLabel: "Player \(playerIndex + 1) brake or back",
                        onAccessibleActivate: {
                            session.pulseButton(XG2GameplayInputMapping.brakeAndBack, frames: 10, player: playerIndex)
                        }
                    ) { pressed in
                        session.setButton(XG2GameplayInputMapping.brakeAndBack, pressed: pressed, player: playerIndex)
                    }

                    HoldTriggerButton(
                        title: (playerIndex == 0 ? session.armedTacticalPickup?.shortCode : nil) ?? "FIRE",
                        icon: (playerIndex == 0 ? session.armedTacticalPickup?.symbolName : nil) ?? "scope",
                        tint: Color(red: 1.0, green: 0.38, blue: 0.20),
                        isLocked: false,
                        height: trigHeight,
                        accessibleLabel: playerIndex == 0 && session.armedTacticalPickup != nil
                            ? "Player 1 fire \(session.armedTacticalPickup!.displayName)"
                            : "Player \(playerIndex + 1) fire armed pickup",
                        onAccessibleActivate: {
                            session.pulseButton(XG2GameplayInputMapping.armedOrdinanceFire, frames: 10, player: playerIndex)
                        }
                    ) { pressed in
                        session.setButton(XG2GameplayInputMapping.armedOrdinanceFire, pressed: pressed, player: playerIndex)
                    }

                    HoldTriggerButton(
                        title: "DRIVE",
                        icon: "bolt.fill",
                        tint: tint,
                        isLocked: playerIndex == 0 && session.isCruiseThrottleLocked,
                        height: trigHeight,
                        accessibleLabel: "Player \(playerIndex + 1) turbine throttle",
                        onTapToggle: playerIndex == 0 ? { session.toggleCruiseThrottle() } : nil,
                        onAccessibleActivate: {
                            if playerIndex == 0 {
                                session.toggleCruiseThrottle()
                            } else {
                                session.pulseButton(XG2GameplayInputMapping.turbineGas, frames: 30, player: playerIndex)
                            }
                        }
                    ) { pressed in
                        session.setButton(XG2GameplayInputMapping.turbineGas, pressed: pressed, player: playerIndex)
                    }
                }
            }
    }
}

private struct WatchOrTiltActionPill: View {
    var session: DuoGameSessionController
    var tint: Color
    var minHeight: CGFloat = 30

    private var hasPendingPair: Bool {
        session.pendingWatchPairingCandidate != nil
    }

    private var hasPairedWatch: Bool {
        session.pairedWatchDisplayHost != nil
    }

    private var pillIcon: String {
        if hasPendingPair || session.isWatchConnected {
            return "applewatch.radiowaves.left.and.right"
        }
        return "gyroscope"
    }

    private var pillTitle: String {
        if hasPendingPair {
            return "PAIR"
        }
        if session.isWatchConnected {
            return "WATCH"
        }
        return "TILT"
    }

    private var accessibleTitle: String {
        if let candidate = session.pendingWatchPairingCandidate {
            return "Pair Apple Watch request from \(candidate.displayHost)"
        }
        if session.isWatchConnected {
            return "Apple Watch WristStick connected, tap to toggle iPhone tilt steering"
        }
        return "Toggle iPhone gyroscope tilt steering"
    }

    var body: some View {
        let basePill = ActionPillButton(
            icon: pillIcon,
            title: pillTitle,
            isActive: hasPendingPair || session.isTiltSteeringEnabled || session.isWatchConnected,
            tint: hasPendingPair ? .cyan : tint,
            minHeight: minHeight,
            accessibleLabel: accessibleTitle
        ) {
            session.handleWatchOrTiltControlTap()
        }
        .contextMenu {
            if let candidate = session.pendingWatchPairingCandidate {
                Button("Pair Watch (\(candidate.displayHost))") {
                    session.approveWatchPairing(candidate)
                }
                Button("Block Device", role: .destructive) {
                    session.blockWatchPairing(candidate)
                }
            }
            if let pairedHost = session.pairedWatchDisplayHost {
                Button("Unpair Watch (\(pairedHost))", role: .destructive) {
                    session.unpairWatch()
                }
            }
            Button(session.isTiltSteeringEnabled ? "Disable iPhone Tilt" : "Enable iPhone Tilt") {
                session.toggleTiltSteering()
            }
        }

        if hasPairedWatch {
            basePill.accessibilityAction(named: Text("Unpair Apple Watch")) {
                session.unpairWatch()
            }
        } else {
            basePill
        }
    }
}

private struct ActionPillButton: View {
    var icon: String
    var title: String
    var isActive: Bool
    var tint: Color
    var minHeight: CGFloat = 30
    var accessibleLabel: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .bold))
                Text(title)
                    .font(.system(size: 9.5, weight: .black, design: .monospaced))
                    .lineLimit(1)
                    .minimumScaleFactor(0.80)
            }
            .foregroundStyle(isActive ? Color.black : tint)
            .frame(maxWidth: .infinity, minHeight: minHeight)
            .padding(.horizontal, 5)
            .background(
                Capsule()
                    .fill(isActive ? tint : tint.opacity(0.12))
            )
            .overlay(
                Capsule()
                    .strokeBorder(isActive ? Color.white : tint.opacity(0.55), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibleLabel)
    }
}

private struct HoldTriggerButton: View {
    var title: String
    var icon: String
    var tint: Color
    var isLocked: Bool
    var height: CGFloat = 30
    var accessibleLabel: String
    var onTapToggle: (() -> Void)? = nil
    var onAccessibleActivate: () -> Void
    var onPressChanged: (Bool) -> Void

    @State private var isPressed = false
    @State private var pressStartTime: Date?
    @GestureState private var isFingerDown = false

    private func releaseIfHeld(allowTapToggle: Bool) {
        guard isPressed else { return }
        let elapsed = pressStartTime.map { Date().timeIntervalSince($0) } ?? 1.0
        isPressed = false
        pressStartTime = nil
        onPressChanged(false)
        if allowTapToggle && elapsed < 0.22 {
            onTapToggle?()
        }
    }

    var body: some View {
        let active = isPressed || isLocked
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .bold))
            Text(title)
                .font(.system(size: 9, weight: .black, design: .monospaced))
                .lineLimit(1)
        }
        .foregroundStyle(active ? Color.black : .white)
        .frame(width: 68, height: height)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(active ? tint : tint.opacity(0.16))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(active ? Color.white : tint.opacity(0.65), lineWidth: active ? 1.5 : 1.0)
        )
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($isFingerDown) { _, state, _ in
                    state = true
                }
                .onChanged { _ in
                    if !isPressed {
                        isPressed = true
                        pressStartTime = Date()
                        onPressChanged(true)
                    }
                }
                .onEnded { _ in
                    releaseIfHeld(allowTapToggle: true)
                }
        )
        .onChange(of: isFingerDown) { _, down in
            // System touch cancellation resets @GestureState to false even when .onEnded is skipped
            if !down && isPressed {
                releaseIfHeld(allowTapToggle: false)
            }
        }
        .onDisappear {
            releaseIfHeld(allowTapToggle: false)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibleLabel)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(isLocked ? "Cruise throttle locked" : (isPressed ? "Held" : ""))
        .accessibilityAction {
            onAccessibleActivate()
        }
    }
}

private struct UtilityHoldPillButton: View {
    var title: String
    var icon: String
    var tint: Color
    var isToggledOn: Bool = false
    var minHeight: CGFloat = 24
    var accessibleLabel: String
    var onAccessibleActivate: () -> Void
    var onPressChanged: (Bool) -> Void

    @State private var isPressed = false
    @GestureState private var isFingerDown = false

    private func releaseIfHeld() {
        guard isPressed else { return }
        isPressed = false
        onPressChanged(false)
    }

    var body: some View {
        let active = isPressed || isToggledOn
        HStack(spacing: 2.5) {
            Image(systemName: icon)
                .font(.system(size: 8.5, weight: .bold))
            Text(title)
                .font(.system(size: 8.5, weight: .black, design: .monospaced))
                .lineLimit(1)
        }
        .foregroundStyle(active ? Color.black : .white.opacity(0.92))
        .frame(maxWidth: .infinity, minHeight: minHeight)
        .background(
            Capsule()
                .fill(active ? tint : tint.opacity(0.14))
        )
        .overlay(
            Capsule()
                .strokeBorder(active ? Color.white : tint.opacity(0.55), lineWidth: active ? 1.3 : 0.9)
        )
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($isFingerDown) { _, state, _ in
                    state = true
                }
                .onChanged { _ in
                    if !isPressed {
                        isPressed = true
                        onPressChanged(true)
                    }
                }
                .onEnded { _ in
                    releaseIfHeld()
                }
        )
        .onChange(of: isFingerDown) { _, down in
            if !down && isPressed {
                releaseIfHeld()
            }
        }
        .onDisappear {
            releaseIfHeld()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibleLabel)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(isToggledOn ? "On" : (isPressed ? "Held" : ""))
        .accessibilityAction {
            onAccessibleActivate()
        }
    }
}

private struct PlayerCornerBadge: View {
    var label: String
    var tint: Color

    var body: some View {
        Text(label)
            .font(.system(.caption, design: .monospaced, weight: .black))
            .foregroundStyle(.black)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(tint, in: Capsule())
            .accessibilityLabel("Player \(label.dropFirst())")
    }
}

private struct HardwareHingeObserverRepresentable: UIViewRepresentable {
    var onUpdate: @MainActor (Bool, DuoHingeStatus?, Double?) -> Void

    func makeUIView(context: Context) -> HardwareHingeProbeView {
        let view = HardwareHingeProbeView()
        view.onUpdate = onUpdate
        return view
    }

    func updateUIView(_ uiView: HardwareHingeProbeView, context: Context) {
        uiView.onUpdate = onUpdate
    }
}

@MainActor
private final class HardwareHingeProbeView: UIView {
    var onUpdate: (@MainActor (Bool, DuoHingeStatus?, Double?) -> Void)?
    private var lastReportedDivision: Bool?
    private var postureProvider: DuoHardwarePostureProviding?

    override init(frame: CGRect) {
        self.postureProvider = DuoHardwarePostureRegistry.makeDefaultProvider?()
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        installPostureProviderIfAvailable()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func currentHasDivisionRegion() -> Bool {
        if let rect = postureProvider?.activeDivisionRect(in: self), !rect.isEmpty {
            return true
        }
        return false
    }

    private func installPostureProviderIfAvailable() {
        postureProvider?.attach(to: self) { [weak self] status, angleRadians, divisionRect in
            guard let self else { return }
            let hasDiv = (divisionRect != nil && !(divisionRect?.isEmpty ?? true)) || self.currentHasDivisionRegion()
            self.lastReportedDivision = hasDiv
            self.onUpdate?(hasDiv, status, angleRadians)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        reportDivisionIfChanged()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        reportDivisionIfChanged()
    }

    private func reportDivisionIfChanged() {
        let hasDiv = currentHasDivisionRegion()
        if lastReportedDivision != hasDiv {
            lastReportedDivision = hasDiv
            onUpdate?(hasDiv, nil, nil)
        }
    }
}

private struct GhostActivityShareSheet: UIViewControllerRepresentable {
    var activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Visual overlay matching `CyberBikeCockpitView`'s 2x4 weapon bay grid geometry so the armed slot renders
/// the tactical pickup icon, short code, and ammo count for all 20 pickup categories (`0..30`).
private struct TacticalArmedWeaponBayOverlay: View {
    var telemetry: XG2LiveTelemetry
    var pickup: TacticalPickupDescriptor
    var theme: XG2BikeTheme
    var onFire: () -> Void

    var body: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 4)
        let ammoCount: UInt8 = pickup.bayIndex < telemetry.weaponSlots.count
            ? max(1, telemetry.weaponSlots[pickup.bayIndex].ammo)
            : 1

        LazyVGrid(columns: columns, spacing: 6) {
            ForEach(0..<8, id: \.self) { idx in
                if idx == pickup.bayIndex {
                    Button(action: onFire) {
                        HStack(spacing: 3) {
                            Image(systemName: pickup.symbolName)
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(Color.black)
                            Spacer(minLength: 1)
                            Text("\(pickup.shortCode) \(ammoCount)")
                                .font(.system(size: 9.5, weight: .black, design: .monospaced))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                                .foregroundStyle(Color.black)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(theme.primaryColor)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(Color.white, lineWidth: 1.5)
                        )
                    }
                    .buttonStyle(.plain)
                } else {
                    Color.clear
                        .frame(height: 30)
                        .allowsHitTesting(false)
                }
            }
        }
    }
}

/// VoiceOver accessibility tree for `CyberBikeCockpitView` announcing the active 20-pickup tactical bay names.
private struct CockpitAuthenticAccessibilityChildren: View {
    var session: DuoGameSessionController
    var hasLiveRearMirror: Bool

    var body: some View {
        let t = session.telemetry
        let stock = session.armedTacticalPickup

        Group {
            Text("Race position \(max(1, t.racePosition))")
            Text("Lap \(max(1, t.currentLap)) of \(max(1, t.totalLaps))")
            Text(hasLiveRearMirror ? "Rear-view mirror, 3D rear threat corridor active" : "Rear-view mirror standby")
            Text("Track radar, \(t.radarBlips.filter(\.isAlive).count) active bikes")
            Text("Speed \(Int(t.speedMph.rounded())) miles per hour\(t.isSupersonic ? ", supersonic Mach 1" : "")")
            Text("Shield integrity \(Int((min(1, max(0, t.shieldNorm)) * 100).rounded())) percent")
            Text("Laser energy \(Int((min(1, max(0, t.weaponEnergyNorm)) * 100).rounded())) percent")

            Button("Super Nitro thruster") {
                session.triggerSuperNitro(player: 0)
            }
            .disabled(t.nitrosRemaining == 0)
            .accessibilityValue("\(t.nitrosRemaining) charges remaining")

            ForEach(0..<8, id: \.self) { idx in
                let isArmed = (stock?.bayIndex == idx)
                let slotName = isArmed ? (stock?.displayName ?? "Empty Slot") : "Empty Slot"
                let slotAmmo: UInt8 = (isArmed && idx < t.weaponSlots.count) ? max(1, t.weaponSlots[idx].ammo) : 0

                Button("Weapon slot \(idx + 1), \(slotName)") {
                    session.selectWeaponSlot(idx)
                }
                .accessibilityValue(isArmed ? "Armed, \(slotAmmo) rounds" : "Empty")
            }
        }
    }
}
