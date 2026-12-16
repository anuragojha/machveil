import CoreGraphics
import Foundation
import SwiftUI

/// Platform-neutral foldable hinge open-state classification.
public enum DuoHingeStatus: Int, Sendable, Equatable, CaseIterable {
    case unknown = 0
    case closed = 1
    case partiallyOpen = 2
    case fullyOpen = 3
}

/// Foldable physical or simulated device posture for iPhone Duo.
public enum DuoPosture: Sendable, Equatable {
    /// Folded external/compact single-screen mode.
    case coverCompact
    /// Partially folded laptop / handheld cockpit mode (`~70°..165°`), splitting 3D windshield and interactive deck.
    case clamshellCockpit(angleRadians: Double)
    /// Reflex / tent stand mode (`>180°` reflex fold), presenting a clean front arcade viewport.
    case tentArcade(angleRadians: Double)
    /// Fully open flat dual-panel canvas (or standard slab iPhone fallback).
    case fullCanvas
    /// Flat tabletop split-screen with Player 1 on one pane and 180°-rotated Player 2 on the opposite pane.
    case tabletopTwoPlayerFaceToFace

    public var hingeAngleRadians: Double? {
        switch self {
        case .clamshellCockpit(let rad), .tentArcade(let rad):
            return rad
        case .coverCompact:
            return 0
        case .fullCanvas, .tabletopTwoPlayerFaceToFace:
            return .pi
        }
    }

    public var shortLabel: String {
        switch self {
        case .coverCompact:
            return "Cover"
        case .clamshellCockpit(let rad):
            let deg = Int((rad * 180.0 / .pi).rounded())
            return "Deck \(deg)°"
        case .tentArcade(let rad):
            let deg = Int((rad * 180.0 / .pi).rounded())
            return "Tent \(deg)°"
        case .fullCanvas:
            return "Full"
        case .tabletopTwoPlayerFaceToFace:
            return "2P"
        }
    }
}

/// Computed dual-pane cockpit geometry and HUD policy for a single layout pass.
public struct DuoLayoutMetrics: Sendable, Equatable {
    public var posture: DuoPosture
    /// Primary 3D Metal viewport frame (top/leading windshield in clamshell/tent, full screen in cover/fullCanvas, bottom/trailing half in 2P tabletop).
    public var primaryViewportFrame: CGRect
    /// Optional Player 2 viewport frame in `.tabletopTwoPlayerFaceToFace` (rotated 180°).
    public var secondaryViewportFrame: CGRect?
    /// Affine transform applied to `secondaryViewportFrame` (180° rotation in `.tabletopTwoPlayerFaceToFace`).
    public var secondaryViewportTransform: CGAffineTransform
    /// Interactive cockpit dashboard opposite the primary windshield in `.clamshellCockpit`, intersected with the full safe area.
    public var cockpitDeckFrame: CGRect?
    /// Crease / division exclusion zone avoided by viewports and interactive controls.
    public var creaseExclusionFrame: CGRect?
    /// True whenever `cockpitDeckFrame` is visible so the 3D windshield stays 100% HUD-free.
    public var suppressInGameHUD: Bool

    public init(
        posture: DuoPosture,
        primaryViewportFrame: CGRect,
        secondaryViewportFrame: CGRect?,
        secondaryViewportTransform: CGAffineTransform,
        cockpitDeckFrame: CGRect?,
        creaseExclusionFrame: CGRect?,
        suppressInGameHUD: Bool
    ) {
        self.posture = posture
        self.primaryViewportFrame = primaryViewportFrame
        self.secondaryViewportFrame = secondaryViewportFrame
        self.secondaryViewportTransform = secondaryViewportTransform
        self.cockpitDeckFrame = cockpitDeckFrame
        self.creaseExclusionFrame = creaseExclusionFrame
        self.suppressInGameHUD = suppressInGameHUD
    }
}

/// Pure deterministic layout solver for iPhone Duo postures and horizontal/vertical crease avoidance.
public enum DuoLayoutSolver {
    /// Default synthetic hinge crease thickness in points when simulating dual-pane postures without a hardware `divisionRect`.
    public static let defaultSyntheticDivisionHeight: CGFloat = 24.0
    /// Extra safety clearance around the division region for interactive controls.
    public static let defaultInteractiveCreaseClearance: CGFloat = 4.0

    /// Solves viewport and cockpit deck frames from container bounds, safe area, hinge sensor state, and division rect.
    /// Supports both horizontal creases (`width >= height`) and vertical book-fold creases (`height > width`),
    /// and always intersects `cockpitDeckFrame` with the full 4-edge safe area (`top`, `leading`, `bottom`, `trailing`).
    public static func solve(
        containerBounds: CGRect,
        safeArea: EdgeInsets = EdgeInsets(),
        hingeStatus: DuoHingeStatus,
        hingeAngleRadians: Double?,
        divisionRect: CGRect?,
        divisionMargins: EdgeInsets = EdgeInsets(),
        postureOverride: DuoPosture? = nil,
        prefersTwoPlayerTabletop: Bool = false,
        interactiveCreaseClearance: CGFloat = defaultInteractiveCreaseClearance
    ) -> DuoLayoutMetrics {
        let posture = postureOverride ?? inferPosture(
            hingeStatus: hingeStatus,
            hingeAngleRadians: hingeAngleRadians,
            divisionRect: divisionRect,
            prefersTwoPlayerTabletop: prefersTwoPlayerTabletop
        )

        guard containerBounds.width > 0, containerBounds.height > 0 else {
            return DuoLayoutMetrics(
                posture: posture,
                primaryViewportFrame: .zero,
                secondaryViewportFrame: nil,
                secondaryViewportTransform: .identity,
                cockpitDeckFrame: nil,
                creaseExclusionFrame: nil,
                suppressInGameHUD: false
            )
        }

        let safeAreaBounds = safeBounds(in: containerBounds, safeArea: safeArea)

        switch posture {
        case .coverCompact, .fullCanvas:
            return DuoLayoutMetrics(
                posture: posture,
                primaryViewportFrame: containerBounds,
                secondaryViewportFrame: nil,
                secondaryViewportTransform: .identity,
                cockpitDeckFrame: nil,
                creaseExclusionFrame: nil,
                suppressInGameHUD: false
            )

        case .clamshellCockpit:
            let crease = resolvedCreaseRect(
                in: containerBounds,
                divisionRect: divisionRect,
                divisionMargins: divisionMargins
            )
            let isVertical = crease.height > crease.width

            let primaryFrame: CGRect
            let rawDeckFrame: CGRect

            if isVertical {
                let leadingWidth = max(0, crease.minX - containerBounds.minX)
                primaryFrame = CGRect(
                    x: containerBounds.minX,
                    y: containerBounds.minY,
                    width: leadingWidth,
                    height: containerBounds.height
                )

                let deckMinX = min(containerBounds.maxX, crease.maxX + max(0, interactiveCreaseClearance))
                rawDeckFrame = CGRect(
                    x: deckMinX,
                    y: containerBounds.minY,
                    width: max(0, containerBounds.maxX - deckMinX),
                    height: containerBounds.height
                )
            } else {
                let topHeight = max(0, crease.minY - containerBounds.minY)
                primaryFrame = CGRect(
                    x: containerBounds.minX,
                    y: containerBounds.minY,
                    width: containerBounds.width,
                    height: topHeight
                )

                let deckMinY = min(containerBounds.maxY, crease.maxY + max(0, interactiveCreaseClearance))
                rawDeckFrame = CGRect(
                    x: containerBounds.minX,
                    y: deckMinY,
                    width: containerBounds.width,
                    height: max(0, containerBounds.maxY - deckMinY)
                )
            }

            let intersectedDeck = rawDeckFrame.intersection(safeAreaBounds)
            let validDeck: CGRect? = (!intersectedDeck.isNull && intersectedDeck.width > 0 && intersectedDeck.height > 0)
                ? intersectedDeck
                : nil

            return DuoLayoutMetrics(
                posture: posture,
                primaryViewportFrame: primaryFrame,
                secondaryViewportFrame: nil,
                secondaryViewportTransform: .identity,
                cockpitDeckFrame: validDeck,
                creaseExclusionFrame: crease,
                suppressInGameHUD: validDeck != nil
            )

        case .tentArcade:
            let crease = resolvedCreaseRect(
                in: containerBounds,
                divisionRect: divisionRect,
                divisionMargins: divisionMargins
            )
            let isVertical = crease.height > crease.width
            let primaryFrame: CGRect
            if isVertical {
                let leadingWidth = max(0, crease.minX - containerBounds.minX)
                primaryFrame = CGRect(
                    x: containerBounds.minX,
                    y: containerBounds.minY,
                    width: leadingWidth,
                    height: containerBounds.height
                )
            } else {
                let topHeight = max(0, crease.minY - containerBounds.minY)
                primaryFrame = CGRect(
                    x: containerBounds.minX,
                    y: containerBounds.minY,
                    width: containerBounds.width,
                    height: topHeight
                )
            }
            return DuoLayoutMetrics(
                posture: posture,
                primaryViewportFrame: primaryFrame,
                secondaryViewportFrame: nil,
                secondaryViewportTransform: .identity,
                cockpitDeckFrame: nil,
                creaseExclusionFrame: crease,
                suppressInGameHUD: false
            )

        case .tabletopTwoPlayerFaceToFace:
            let crease = resolvedCreaseRect(
                in: containerBounds,
                divisionRect: divisionRect,
                divisionMargins: divisionMargins
            )
            let isVertical = crease.height > crease.width
            let p1Frame: CGRect
            let p2Frame: CGRect

            if isVertical {
                let leadingWidth = max(0, crease.minX - containerBounds.minX)
                p2Frame = CGRect(
                    x: containerBounds.minX,
                    y: containerBounds.minY,
                    width: leadingWidth,
                    height: containerBounds.height
                )
                let trailingX = min(containerBounds.maxX, crease.maxX)
                p1Frame = CGRect(
                    x: trailingX,
                    y: containerBounds.minY,
                    width: max(0, containerBounds.maxX - trailingX),
                    height: containerBounds.height
                )
            } else {
                let topHeight = max(0, crease.minY - containerBounds.minY)
                p2Frame = CGRect(
                    x: containerBounds.minX,
                    y: containerBounds.minY,
                    width: containerBounds.width,
                    height: topHeight
                )
                let bottomY = min(containerBounds.maxY, crease.maxY)
                p1Frame = CGRect(
                    x: containerBounds.minX,
                    y: bottomY,
                    width: containerBounds.width,
                    height: max(0, containerBounds.maxY - bottomY)
                )
            }

            return DuoLayoutMetrics(
                posture: posture,
                primaryViewportFrame: p1Frame,
                secondaryViewportFrame: p2Frame,
                secondaryViewportTransform: CGAffineTransform(rotationAngle: .pi),
                cockpitDeckFrame: nil,
                creaseExclusionFrame: crease,
                suppressInGameHUD: false
            )
        }
    }

    /// Infers `DuoPosture` from raw hinge sensor state and optional division geometry.
    public static func inferPosture(
        hingeStatus: DuoHingeStatus,
        hingeAngleRadians: Double?,
        divisionRect: CGRect?,
        prefersTwoPlayerTabletop: Bool = false
    ) -> DuoPosture {
        switch hingeStatus {
        case .closed:
            return .coverCompact

        case .partiallyOpen:
            let angle = hingeAngleRadians ?? (115.0 * .pi / 180.0)
            if angle > (195.0 * .pi / 180.0) {
                return .tentArcade(angleRadians: angle)
            }
            if prefersTwoPlayerTabletop && angle >= (170.0 * .pi / 180.0) {
                return .tabletopTwoPlayerFaceToFace
            }
            return .clamshellCockpit(angleRadians: angle)

        case .fullyOpen:
            if prefersTwoPlayerTabletop {
                return .tabletopTwoPlayerFaceToFace
            }
            return .fullCanvas

        case .unknown:
            if prefersTwoPlayerTabletop, divisionRect != nil {
                return .tabletopTwoPlayerFaceToFace
            }
            return .fullCanvas
        }
    }

    private static func safeBounds(in bounds: CGRect, safeArea: EdgeInsets) -> CGRect {
        let minX = min(bounds.maxX, bounds.minX + max(0, safeArea.leading))
        let maxX = max(minX, bounds.maxX - max(0, safeArea.trailing))
        let minY = min(bounds.maxY, bounds.minY + max(0, safeArea.top))
        let maxY = max(minY, bounds.maxY - max(0, safeArea.bottom))
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func resolvedCreaseRect(
        in bounds: CGRect,
        divisionRect: CGRect?,
        divisionMargins: EdgeInsets
    ) -> CGRect {
        if let divisionRect, !divisionRect.isEmpty, divisionRect.intersects(bounds) {
            let minX = max(bounds.minX, divisionRect.minX - divisionMargins.leading)
            let maxX = min(bounds.maxX, divisionRect.maxX + divisionMargins.trailing)
            let minY = max(bounds.minY, divisionRect.minY - divisionMargins.top)
            let maxY = min(bounds.maxY, divisionRect.maxY + divisionMargins.bottom)
            return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
        }
        // Synthesize horizontal crease in portrait/square bounds and vertical crease in wide landscape bounds.
        if bounds.width > bounds.height * 1.25 {
            let w = min(defaultSyntheticDivisionHeight, bounds.width * 0.1)
            return CGRect(
                x: bounds.midX - w * 0.5,
                y: bounds.minY,
                width: w,
                height: bounds.height
            )
        } else {
            let h = min(defaultSyntheticDivisionHeight, bounds.height * 0.1)
            return CGRect(
                x: bounds.minX,
                y: bounds.midY - h * 0.5,
                width: bounds.width,
                height: h
            )
        }
    }
}
