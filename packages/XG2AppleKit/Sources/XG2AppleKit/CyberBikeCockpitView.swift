import SwiftUI

/// Reusable supersonic cyber-bike lower-pane cockpit dashboard (compiles on iOS, macOS, and watchOS).
///
/// Designed with minimal on-screen text, crisp neon vector arcs themed by `XG2BikeTheme`,
/// and full VoiceOver accessible names/values:
/// - Live rear-view mirror slot (for secondary Metal texture or custom camera view)
/// - 2D vector track radar plotting `XG2RadarContact`s
/// - Mach-1 (`750 MPH`) speed & reactor energy arc
/// - Super Nitro segmented plasma thruster bar
/// - Direct-tap 8-slot tactical weapon bay
public struct CyberBikeCockpitView<RearMirrorContent: View>: View {
    public var telemetry: XG2LiveTelemetry
    public var onSelectWeaponSlot: (Int) -> Void
    public var onTriggerNitro: () -> Void
    private let rearMirrorContent: () -> RearMirrorContent

    public init(
        telemetry: XG2LiveTelemetry,
        onSelectWeaponSlot: @escaping (Int) -> Void = { _ in },
        onTriggerNitro: @escaping () -> Void = {},
        @ViewBuilder rearMirror: @escaping () -> RearMirrorContent
    ) {
        self.telemetry = telemetry
        self.onSelectWeaponSlot = onSelectWeaponSlot
        self.onTriggerNitro = onTriggerNitro
        self.rearMirrorContent = rearMirror
    }

    private var theme: XG2BikeTheme {
        telemetry.bikeTheme
    }

    public var body: some View {
        VStack(spacing: 10) {
            topMirrorAndRadarRow
            centerReactorAndNitroRow
            weaponBayGrid
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(theme.deckBackgroundColor)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [theme.primaryColor.opacity(0.75), theme.secondaryColor.opacity(0.45)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1.5
                        )
                )
        )
    }

    // MARK: - Top Row: Position/Lap Badge, Live Rear-View Mirror Slot, 2D Vector Radar

    private var topMirrorAndRadarRow: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("P\(max(1, telemetry.racePosition))")
                    .font(.system(.title3, design: .monospaced, weight: .black))
                    .foregroundStyle(theme.primaryColor)
                    .accessibilityLabel("Race position \(max(1, telemetry.racePosition))")

                Text("L\(max(1, telemetry.currentLap))/\(max(1, telemetry.totalLaps))")
                    .font(.system(.caption, design: .monospaced, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.75))
                    .accessibilityLabel("Lap \(max(1, telemetry.currentLap)) of \(max(1, telemetry.totalLaps))")
            }
            .frame(width: 56, alignment: .leading)

            ZStack {
                rearMirrorContent()
            }
            .frame(maxWidth: .infinity)
            .frame(height: 68)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(theme.primaryColor.opacity(0.65), lineWidth: 1.2)
            )
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Rear-view mirror")

            XG2VectorRadarView(blips: telemetry.radarBlips, theme: theme)
                .frame(width: 68, height: 68)
                .accessibilityLabel("Track radar, \(telemetry.radarBlips.filter(\.isAlive).count) active bikes")
        }
    }

    // MARK: - Center Row: Mach-1 Reactor Arc + Shield/Energy Bars + Super Nitro Thruster

    private var centerReactorAndNitroRow: some View {
        HStack(spacing: 12) {
            Mach1ReactorArcView(
                speedMph: telemetry.speedMph,
                isSupersonic: telemetry.isSupersonic,
                shieldNorm: telemetry.shieldNorm,
                energyNorm: telemetry.weaponEnergyNorm,
                theme: theme
            )
            .frame(width: 124, height: 92)

            VStack(spacing: 8) {
                vitalBar(
                    icon: "shield.lefthalf.filled",
                    value: Double(min(1, max(0, telemetry.shieldNorm))),
                    tint: telemetry.shieldNorm < 0.25 ? Color.red : theme.primaryColor,
                    accessibleName: "Shield integrity"
                )

                vitalBar(
                    icon: "bolt.fill",
                    value: Double(min(1, max(0, telemetry.weaponEnergyNorm))),
                    tint: theme.secondaryColor,
                    accessibleName: "Laser energy"
                )

                superNitroButton
            }
        }
    }

    private func vitalBar(icon: String, value: Double, tint: Color, accessibleName: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(tint)
                .frame(width: 14)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.12))
                    Capsule()
                        .fill(tint)
                        .frame(width: max(0, geo.size.width * value))
                }
            }
            .frame(height: 8)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibleName)
        .accessibilityValue("\(Int((value * 100).rounded())) percent")
    }

    private var superNitroButton: some View {
        let count = Int(telemetry.nitrosRemaining)
        let enabled = count > 0
        return Button(action: onTriggerNitro) {
            HStack(spacing: 6) {
                Image(systemName: "flame.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(enabled ? theme.secondaryColor : Color.white.opacity(0.3))

                HStack(spacing: 4) {
                    ForEach(0..<3, id: \.self) { idx in
                        Capsule()
                            .fill(idx < count ? theme.secondaryColor : Color.white.opacity(0.14))
                            .frame(height: 10)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(enabled ? theme.secondaryColor.opacity(0.16) : Color.white.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        enabled ? theme.secondaryColor.opacity(0.85) : Color.white.opacity(0.15),
                        lineWidth: 1.2
                    )
            )
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel("Super Nitro thruster")
        .accessibilityValue("\(count) charges remaining")
    }

    // MARK: - Bottom Grid: Direct-Tap 8-Slot Weapon Bay

    private var weaponBayGrid: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 4)
        return LazyVGrid(columns: columns, spacing: 6) {
            ForEach(telemetry.weaponSlots) { slot in
                let isArmed = Int(telemetry.activeWeaponSlot) == slot.slotIndex
                let hasOrdinance = slot.weapon != .empty && slot.ammo > 0

                Button {
                    onSelectWeaponSlot(slot.slotIndex)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: slot.weapon.symbolName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(
                                isArmed
                                    ? Color.black
                                    : (hasOrdinance ? theme.primaryColor : Color.white.opacity(0.28))
                            )

                        Spacer(minLength: 2)

                        Text(hasOrdinance ? "\(slot.ammo)" : slot.weapon.shortCode)
                            .font(.system(.caption2, design: .monospaced, weight: .bold))
                            .foregroundStyle(
                                isArmed
                                    ? Color.black
                                    : (hasOrdinance ? Color.white : Color.white.opacity(0.28))
                            )
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(
                                isArmed
                                    ? theme.primaryColor
                                    : (hasOrdinance ? theme.primaryColor.opacity(0.12) : Color.white.opacity(0.04))
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(
                                isArmed
                                    ? Color.white
                                    : (hasOrdinance ? theme.primaryColor.opacity(0.55) : Color.white.opacity(0.10)),
                                lineWidth: isArmed ? 1.5 : 1.0
                            )
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Weapon slot \(slot.slotIndex + 1), \(slot.weapon.displayName)")
                .accessibilityValue(
                    hasOrdinance
                        ? "\(slot.ammo) ammo\(isArmed ? ", armed" : "")"
                        : "Empty"
                )
            }
        }
    }
}

extension CyberBikeCockpitView where RearMirrorContent == XG2DefaultRearMirrorPlaceholder {
    /// Convenience initializer using a clean vector cyber-reticle placeholder when no live Metal mirror texture is attached.
    public init(
        telemetry: XG2LiveTelemetry,
        onSelectWeaponSlot: @escaping (Int) -> Void = { _ in },
        onTriggerNitro: @escaping () -> Void = {}
    ) {
        self.init(
            telemetry: telemetry,
            onSelectWeaponSlot: onSelectWeaponSlot,
            onTriggerNitro: onTriggerNitro
        ) {
            XG2DefaultRearMirrorPlaceholder(theme: telemetry.bikeTheme)
        }
    }
}

/// Vector cyber-reticle placeholder for the rear-view mirror viewport slot.
public struct XG2DefaultRearMirrorPlaceholder: View {
    public var theme: XG2BikeTheme

    public init(theme: XG2BikeTheme) {
        self.theme = theme
    }

    public var body: some View {
        Canvas { context, size in
            let rect = CGRect(origin: .zero, size: size)
            context.fill(Path(rect), with: .color(Color.black.opacity(0.82)))

            let horizonY = size.height * 0.52
            var horizon = Path()
            horizon.move(to: CGPoint(x: 0, y: horizonY))
            horizon.addLine(to: CGPoint(x: size.width, y: horizonY))
            context.stroke(horizon, with: .color(theme.primaryColor.opacity(0.35)), lineWidth: 1)

            // Perspective grid lines converging at center horizon
            let center = CGPoint(x: size.width * 0.5, y: horizonY)
            for frac in stride(from: -0.8, through: 0.8, by: 0.4) {
                var ray = Path()
                ray.move(to: center)
                ray.addLine(to: CGPoint(x: size.width * (0.5 + frac), y: size.height))
                context.stroke(ray, with: .color(theme.primaryColor.opacity(0.22)), lineWidth: 0.8)
            }
        }
    }
}

/// Vector Mach-1 speed & reactor arc highlighting the 750 MPH sonic barrier.
private struct Mach1ReactorArcView: View {
    var speedMph: Float
    var isSupersonic: Bool
    var shieldNorm: Float
    var energyNorm: Float
    var theme: XG2BikeTheme

    private let maxDisplaySpeed: Double = 1000.0
    private let mach1Fraction: Double = 750.0 / 1000.0

    var body: some View {
        ZStack {
            Canvas { context, size in
                let center = CGPoint(x: size.width * 0.5, y: size.height * 0.60)
                let radius = min(size.width, size.height) * 0.44
                let startDeg = 150.0
                let sweepDeg = 240.0

                var trackArc = Path()
                trackArc.addArc(
                    center: center,
                    radius: radius,
                    startAngle: .degrees(startDeg),
                    endAngle: .degrees(startDeg + sweepDeg),
                    clockwise: false
                )
                context.stroke(
                    trackArc,
                    with: .color(Color.white.opacity(0.14)),
                    style: StrokeStyle(lineWidth: 7, lineCap: .round)
                )

                let fraction = min(1.0, max(0.0, Double(speedMph) / maxDisplaySpeed))
                var activeArc = Path()
                activeArc.addArc(
                    center: center,
                    radius: radius,
                    startAngle: .degrees(startDeg),
                    endAngle: .degrees(startDeg + sweepDeg * fraction),
                    clockwise: false
                )
                context.stroke(
                    activeArc,
                    with: .color(isSupersonic ? Color.white : theme.primaryColor),
                    style: StrokeStyle(lineWidth: 7, lineCap: .round)
                )

                // Mach-1 (750 MPH) threshold notch
                let machRad = (startDeg + sweepDeg * mach1Fraction) * .pi / 180.0
                let innerPt = CGPoint(
                    x: center.x + CGFloat(cos(machRad)) * (radius - 7),
                    y: center.y + CGFloat(sin(machRad)) * (radius - 7)
                )
                let outerPt = CGPoint(
                    x: center.x + CGFloat(cos(machRad)) * (radius + 7),
                    y: center.y + CGFloat(sin(machRad)) * (radius + 7)
                )
                var notch = Path()
                notch.move(to: innerPt)
                notch.addLine(to: outerPt)
                context.stroke(notch, with: .color(theme.secondaryColor), lineWidth: 2)
            }

            VStack(spacing: 1) {
                Text("\(Int(max(0, speedMph).rounded()))")
                    .font(.system(.title2, design: .monospaced, weight: .black))
                    .foregroundStyle(isSupersonic ? Color.white : theme.primaryColor)
                Text(isSupersonic ? "MACH 1" : "MPH")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(isSupersonic ? theme.secondaryColor : Color.white.opacity(0.6))
            }
            .offset(y: 6)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Speedometer")
        .accessibilityValue("\(Int(max(0, speedMph).rounded())) miles per hour\(isSupersonic ? ", supersonic Mach 1" : "")")
    }
}

/// 2D neon vector track radar plotting normalized `XG2RadarContact` blips (`[-1, +1]`).
private struct XG2VectorRadarView: View {
    var blips: [XG2RadarContact]
    var theme: XG2BikeTheme

    var body: some View {
        Canvas { context, size in
            let rect = CGRect(origin: .zero, size: size)
            let ringRect = rect.insetBy(dx: 2, dy: 2)
            context.fill(Path(ellipseIn: ringRect), with: .color(Color.black.opacity(0.75)))
            context.stroke(
                Path(ellipseIn: ringRect),
                with: .color(theme.primaryColor.opacity(0.55)),
                lineWidth: 1.2
            )

            // Crosshair
            var cross = Path()
            cross.move(to: CGPoint(x: size.width * 0.5, y: 4))
            cross.addLine(to: CGPoint(x: size.width * 0.5, y: size.height - 4))
            cross.move(to: CGPoint(x: 4, y: size.height * 0.5))
            cross.addLine(to: CGPoint(x: size.width - 4, y: size.height * 0.5))
            context.stroke(cross, with: .color(theme.primaryColor.opacity(0.18)), lineWidth: 0.8)

            let halfW = (size.width - 12) * 0.5
            let halfH = (size.height - 12) * 0.5
            let cx = size.width * 0.5
            let cy = size.height * 0.5

            for blip in blips where blip.isAlive {
                let nx = CGFloat(min(1.0, max(-1.0, blip.normX)))
                let ny = CGFloat(min(1.0, max(-1.0, blip.normY)))
                let px = cx + nx * halfW
                let py = cy - ny * halfH
                let r: CGFloat = blip.isPlayer ? 3.4 : 2.3
                let dotRect = CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2)
                let color = blip.isPlayer ? Color.white : theme.secondaryColor
                context.fill(Path(ellipseIn: dotRect), with: .color(color))
            }
        }
    }
}
