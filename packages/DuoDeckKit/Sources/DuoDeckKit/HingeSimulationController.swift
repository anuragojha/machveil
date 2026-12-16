import CoreGraphics
import Foundation
import Observation
import SwiftUI

/// Observable posture simulation controller enabling deterministic foldable testing
/// on iPhone Duo Simulator, slab iPhones, and macOS via API, env/launch args, or debug pill.
///
/// Supported environment / launch argument specifications (`DUODECK_SIM_POSTURE`):
/// - `clamshell` or `clamshell@115` (degrees)
/// - `tent` or `tent@295` (degrees)
/// - `cover` / `closed`
/// - `full` / `canvas` / `open`
/// - `tabletop` / `2p` / `face-to-face`
/// - `off` / `none` / `hardware`
@Observable
@MainActor
public final class HingeSimulationController {
    public nonisolated static let environmentKey = "DUODECK_SIM_POSTURE"
    public nonisolated static let launchArgumentFlag = "--duodeck-sim-posture"

    /// Active simulated posture override, or `nil` when deferring to live hardware posture sensors.
    public var simulatedPosture: DuoPosture?
    /// Optional synthetic division rect height used when simulating foldable postures without hardware reserved regions.
    public var simulatedDivisionHeight: CGFloat
    /// Enables 2-player face-to-face tabletop mode when flat/open.
    public var prefersTwoPlayerTabletop: Bool
    /// Controls whether the compact floating simulation debug pill is shown.
    public var isDebugPillVisible: Bool

    public init(
        simulatedPosture: DuoPosture? = nil,
        simulatedDivisionHeight: CGFloat = DuoLayoutSolver.defaultSyntheticDivisionHeight,
        prefersTwoPlayerTabletop: Bool = false,
        isDebugPillVisible: Bool = false
    ) {
        self.simulatedPosture = simulatedPosture
        self.simulatedDivisionHeight = simulatedDivisionHeight
        self.prefersTwoPlayerTabletop = prefersTwoPlayerTabletop
        self.isDebugPillVisible = isDebugPillVisible
    }

    /// Creates a controller initialized from `ProcessInfo` environment and launch arguments.
    public convenience init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) {
        let parsed = Self.parseFromProcess(environment: environment, arguments: arguments)
        self.init(
            simulatedPosture: parsed,
            isDebugPillVisible: parsed != nil
        )
    }

    public func setSimulatedPosture(_ posture: DuoPosture?) {
        simulatedPosture = posture
    }

    public func clearOverride() {
        simulatedPosture = nil
    }

    /// Cycles through hardware -> clamshell 115° -> tent 295° -> tabletop 2P -> cover -> full.
    public func cycleNextPosture() {
        switch simulatedPosture {
        case nil:
            simulatedPosture = .clamshellCockpit(angleRadians: 115.0 * .pi / 180.0)
        case .clamshellCockpit:
            simulatedPosture = .tentArcade(angleRadians: 295.0 * .pi / 180.0)
        case .tentArcade:
            simulatedPosture = .tabletopTwoPlayerFaceToFace
        case .tabletopTwoPlayerFaceToFace:
            simulatedPosture = .coverCompact
        case .coverCompact:
            simulatedPosture = .fullCanvas
        case .fullCanvas:
            simulatedPosture = nil
        }
    }

    /// Computes a synthetic midline division rect in `bounds` when a simulated split posture is active.
    /// Uses a vertical crease in wide landscape orientations and a horizontal crease in portrait/square orientations.
    public func syntheticDivisionRect(in bounds: CGRect) -> CGRect? {
        guard let simulatedPosture else { return nil }
        switch simulatedPosture {
        case .clamshellCockpit, .tentArcade, .tabletopTwoPlayerFaceToFace:
            if bounds.width > bounds.height * 1.25 {
                let w = min(max(2.0, simulatedDivisionHeight), bounds.width * 0.15)
                return CGRect(
                    x: bounds.midX - w * 0.5,
                    y: bounds.minY,
                    width: w,
                    height: bounds.height
                )
            } else {
                let h = min(max(2.0, simulatedDivisionHeight), bounds.height * 0.15)
                return CGRect(
                    x: bounds.minX,
                    y: bounds.midY - h * 0.5,
                    width: bounds.width,
                    height: h
                )
            }
        case .coverCompact, .fullCanvas:
            return nil
        }
    }

    /// Parses a compact posture specification string such as `"clamshell@115"` or `"tent@295"`.
    public nonisolated static func parseSpecification(_ rawSpec: String) -> DuoPosture? {
        let trimmed = rawSpec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }

        let parts = trimmed.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: true)
        let mode = String(parts[0])
        let angleDegrees: Double? = parts.count > 1 ? Double(parts[1]) : nil

        switch mode {
        case "off", "none", "hardware", "native":
            return nil
        case "cover", "closed", "compact":
            return .coverCompact
        case "clamshell", "cockpit", "deck":
            let deg = angleDegrees ?? 115.0
            return .clamshellCockpit(angleRadians: deg * .pi / 180.0)
        case "tent", "arcade":
            let deg = angleDegrees ?? 295.0
            return .tentArcade(angleRadians: deg * .pi / 180.0)
        case "full", "canvas", "open", "flat":
            return .fullCanvas
        case "tabletop", "2p", "face-to-face", "facetoface":
            return .tabletopTwoPlayerFaceToFace
        default:
            return nil
        }
    }

    /// Extracts a `DuoPosture` override from environment variables or CLI launch arguments.
    public nonisolated static func parseFromProcess(
        environment: [String: String],
        arguments: [String]
    ) -> DuoPosture? {
        // Launch arguments take precedence over environment variables
        for (index, arg) in arguments.enumerated() {
            if arg == launchArgumentFlag, index + 1 < arguments.count {
                if let parsed = parseSpecification(arguments[index + 1]) {
                    return parsed
                }
            }
            let prefixEq = "\(environmentKey)="
            if arg.hasPrefix(prefixEq) {
                let value = String(arg.dropFirst(prefixEq.count))
                return parseSpecification(value)
            }
            let flagEq = "\(launchArgumentFlag)="
            if arg.hasPrefix(flagEq) {
                let value = String(arg.dropFirst(flagEq.count))
                return parseSpecification(value)
            }
        }

        if let envSpec = environment[environmentKey] {
            return parseSpecification(envSpec)
        }
        return nil
    }
}

/// Compact low-text debug pill for toggling foldable postures in Simulator.
public struct DuoSimulationDebugPill: View {
    @Bindable private var controller: HingeSimulationController

    public init(controller: HingeSimulationController) {
        self.controller = controller
    }

    public var body: some View {
        Button {
            controller.cycleNextPosture()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: iconName)
                    .imageScale(.small)
                Text(labelText)
                    .font(.system(.caption2, design: .monospaced, weight: .semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.cyan.opacity(0.55), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityHint("Cycles simulated iPhone Duo foldable posture")
    }

    private var labelText: String {
        controller.simulatedPosture?.shortLabel ?? "HW"
    }

    private var iconName: String {
        switch controller.simulatedPosture {
        case nil:
            return "iphone"
        case .coverCompact:
            return "rectangle.portrait"
        case .clamshellCockpit:
            return "laptopcomputer"
        case .tentArcade:
            return "triangle"
        case .fullCanvas:
            return "rectangle.split.1x2"
        case .tabletopTwoPlayerFaceToFace:
            return "person.2"
        }
    }

    private var accessibilityTitle: String {
        if let posture = controller.simulatedPosture {
            return "Simulated posture: \(posture.shortLabel)"
        }
        return "Hardware hinge posture"
    }
}
