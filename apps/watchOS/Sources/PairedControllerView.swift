import SwiftUI
import WatchKit

/// Mode 1: Paired 100 Hz WristStick Motion + Recoil-Jerk Missile Controller for Mac / iPhone Duo.
struct PairedControllerView: View {
    @ObservedObject var controller: WatchMotionController
    let onSwitchToSolo: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var showingHostSheet = false

    private var neonAccent: Color {
        if controller.recoilFlashActive {
            return Color(red: 1.0, green: 0.32, blue: 0.18)
        }
        if controller.isSupersonic {
            return Color(red: 1.0, green: 0.22, blue: 0.78)
        }
        return Color(red: 0.12, green: 0.94, blue: 0.88)
    }

    var body: some View {
        VStack(spacing: 4) {
            topStatusBar

            telemetryRingGauge

            steeringBar

            bottomActionRow
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.black)
        .sheet(isPresented: $showingHostSheet) {
            hostConnectionSheet
        }
        .onAppear {
            if scenePhase == .active {
                controller.activatePairedController()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                controller.activatePairedController()
            } else if phase == .background {
                controller.deactivatePairedController()
            }
        }
        .onDisappear {
            controller.deactivatePairedController()
        }
    }

    // MARK: - Subviews

    private var topStatusBar: some View {
        HStack(spacing: 6) {
            Button {
                showingHostSheet = true
            } label: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 6, height: 6)
                    Text(statusShortText)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Color.white.opacity(0.10), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Host link")
            .accessibilityValue(statusAccessibilityValue)

            Spacer(minLength: 2)

            Text("L\(controller.lap)/\(controller.totalLaps) · P\(controller.position)")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.88))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .accessibilityLabel("Race lap and position")
                .accessibilityValue("Lap \(controller.lap) of \(controller.totalLaps), position \(controller.position)")

            Spacer(minLength: 2)

            Button {
                onSwitchToSolo()
            } label: {
                Text("SOLO")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color(red: 0.98, green: 0.84, blue: 0.18))
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.10), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Switch to standalone Watch game")
        }
    }

    private var telemetryRingGauge: some View {
        ZStack {
            Circle()
                .trim(from: 0.12, to: 0.88)
                .stroke(Color.white.opacity(0.12), style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .rotationEffect(.degrees(90))

            Circle()
                .trim(from: 0.12, to: 0.12 + 0.76 * CGFloat(controller.shieldNorm))
                .stroke(neonAccent, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .rotationEffect(.degrees(90))

            Circle()
                .trim(from: 0.16, to: 0.16 + 0.68 * CGFloat(controller.energyNorm))
                .stroke(Color(red: 0.30, green: 0.66, blue: 1.0).opacity(0.85),
                        style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(90))
                .padding(7)

            primaryFireButton
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var primaryFireButton: some View {
        let speedValue = controller.displaySpeedMph
        let shieldPct = Int((Double(controller.shieldNorm) * 100.0).rounded())
        let energyPct = Int((Double(controller.energyNorm) * 100.0).rounded())
        let btn = Button {
            controller.triggerPrimaryLaserBurst()
            WKInterfaceDevice.current().play(.click)
        } label: {
            VStack(spacing: 0) {
                Text("\(speedValue)")
                    .font(.system(size: 28, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(controller.isSupersonic ? "MACH 1" : "FIRE")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(neonAccent)
                    .lineLimit(1)
            }
            .frame(width: 76, height: 64)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Fire twin lasers")
        .accessibilityValue("\(speedValue) miles per hour, shield \(shieldPct) percent, energy \(energyPct) percent")

        if #available(watchOS 11.0, *) {
            btn.handGestureShortcut(.primaryAction)
        } else {
            btn
        }
    }

    private var steeringBar: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let center = w * 0.5
            let offset = CGFloat(controller.normalizedSteer) * (w * 0.44)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.12))
                Rectangle()
                    .fill(Color.white.opacity(0.28))
                    .frame(width: 1.5, height: 8)
                    .position(x: center, y: geo.size.height * 0.5)
                Capsule()
                    .fill(controller.isSteerLocked ? Color.orange : neonAccent)
                    .frame(width: 18, height: 6)
                    .position(x: min(w - 9, max(9, center + offset)), y: geo.size.height * 0.5)
            }
        }
        .frame(height: 8)
        .accessibilityLabel("Wrist tilt steering")
        .accessibilityValue("Stick \(controller.stickX)\(controller.isSteerLocked ? ", recoil locked" : "")")
    }

    private var bottomActionRow: some View {
        HStack(spacing: 5) {
            Button {
                controller.autoThrottleEnabled.toggle()
                WKInterfaceDevice.current().play(.click)
            } label: {
                Text("AUTO")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(controller.autoThrottleEnabled ? .black : .white)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background(
                        controller.autoThrottleEnabled ? neonAccent : Color.white.opacity(0.14),
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Auto throttle")
            .accessibilityValue(controller.autoThrottleEnabled ? "On" : "Off")

            Button {
                controller.triggerMissileManual()
            } label: {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background(Color(red: 0.92, green: 0.26, blue: 0.18), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Fire heavy missile")

            Button {
                controller.recalibrateNeutralPose()
            } label: {
                Text("ZERO")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Recalibrate neutral wrist angle")
        }
    }

    private var hostConnectionSheet: some View {
        ScrollView {
            VStack(spacing: 6) {
                Button {
                    controller.restartBonjourScan()
                    showingHostSheet = false
                } label: {
                    Text("Find Host")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity)
                }
                .accessibilityLabel("Discover nearby host automatically")

                TextField("IP", text: $controller.hostAddress)
                    .font(.system(size: 12, design: .monospaced))
                    .accessibilityLabel("Host IP address")

                TextField("Port", text: $controller.hostPortText)
                    .font(.system(size: 12, design: .monospaced))
                    .accessibilityLabel("Host UDP port")

                Button {
                    controller.connectDirectHost()
                    showingHostSheet = false
                } label: {
                    Text("LINK")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .frame(maxWidth: .infinity)
                }
                .accessibilityLabel("Connect directly to host and port")
            }
            .padding(.horizontal, 4)
        }
    }

    // MARK: - Status Helpers

    private var statusDotColor: Color {
        switch controller.connectionStatus {
        case .connected:
            return Color.green
        case .scanning:
            return Color.yellow
        case .error:
            return Color.red
        }
    }

    private var statusShortText: String {
        switch controller.connectionStatus {
        case .connected:
            return "LINK"
        case .scanning:
            return controller.discoveredCount > 0 ? "HOST" : "SCAN"
        case .error:
            return "RETRY"
        }
    }

    private var statusAccessibilityValue: String {
        switch controller.connectionStatus {
        case .connected(let endpoint):
            return "Connected to \(endpoint)"
        case .scanning:
            return "Scanning for host"
        case .error(let msg):
            return "Connection error: \(msg)"
        }
    }
}
