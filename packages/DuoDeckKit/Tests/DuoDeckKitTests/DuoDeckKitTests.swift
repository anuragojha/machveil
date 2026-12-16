import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import DuoDeckKit

@Suite("DuoDeckKit Foldable Layout & Simulation Tests")
struct DuoDeckKitTests {
    private let duoBounds = CGRect(x: 0, y: 0, width: 430, height: 932)
    private let creaseRect = CGRect(x: 0, y: 454, width: 430, height: 24)
    private let safeArea = EdgeInsets(top: 54, leading: 0, bottom: 34, trailing: 0)

    @Test("Clamshell cockpit separates top HUD-free windshield from lower deck and avoids division crease")
    func clamshellCockpitGeometryAndHUDSuppression() {
        let angle = 115.0 * .pi / 180.0
        let metrics = DuoLayoutSolver.solve(
            containerBounds: duoBounds,
            safeArea: safeArea,
            hingeStatus: .partiallyOpen,
            hingeAngleRadians: angle,
            divisionRect: creaseRect,
            divisionMargins: EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0)
        )

        #expect(metrics.posture == .clamshellCockpit(angleRadians: angle))
        #expect(metrics.suppressInGameHUD == true)
        #expect(metrics.secondaryViewportFrame == nil)

        #expect(metrics.primaryViewportFrame == CGRect(x: 0, y: 0, width: 430, height: 452))
        #expect(!metrics.primaryViewportFrame.intersects(creaseRect))

        let deck = try! #require(metrics.cockpitDeckFrame)
        #expect(deck == CGRect(x: 0, y: 484, width: 430, height: 414))
        #expect(!deck.intersects(creaseRect))
    }

    @Test("Vertical full-height division crease splits leading/trailing panes and intersects cockpit deck with all 4 safeArea edges")
    func verticalDivisionCreaseAndFullSafeAreaIntersection() {
        let bookBounds = CGRect(x: 0, y: 0, width: 932, height: 860)
        let verticalCrease = CGRect(x: 454, y: 0, width: 24, height: 860)
        let bookSafe = EdgeInsets(top: 60, leading: 16, bottom: 34, trailing: 20)
        let angle = 120.0 * .pi / 180.0

        // 1. Clamshell with vertical crease -> leading full-bleed windshield, trailing safe-area-clamped deck
        let clamshell = DuoLayoutSolver.solve(
            containerBounds: bookBounds,
            safeArea: bookSafe,
            hingeStatus: .partiallyOpen,
            hingeAngleRadians: angle,
            divisionRect: verticalCrease
        )
        #expect(clamshell.primaryViewportFrame == CGRect(x: 0, y: 0, width: 454, height: 860))
        let verticalDeck = try! #require(clamshell.cockpitDeckFrame)
        // Starts at 478 + 4 = 482, ends at 932 - 20 = 912 (width 430); Y clamped to [60, 826] (height 766)
        #expect(verticalDeck == CGRect(x: 482, y: 60, width: 430, height: 766))
        #expect(!clamshell.primaryViewportFrame.intersects(verticalCrease))
        #expect(!verticalDeck.intersects(verticalCrease))
        #expect(clamshell.suppressInGameHUD == true)

        // 2. Tent arcade with vertical crease -> leading active pane, no deck
        let tent = DuoLayoutSolver.solve(
            containerBounds: bookBounds,
            safeArea: bookSafe,
            hingeStatus: .partiallyOpen,
            hingeAngleRadians: 295.0 * .pi / 180.0,
            divisionRect: verticalCrease
        )
        #expect(tent.primaryViewportFrame == CGRect(x: 0, y: 0, width: 454, height: 860))
        #expect(tent.cockpitDeckFrame == nil)
        #expect(tent.suppressInGameHUD == false)

        // 3. Tabletop 2P with vertical crease -> P1 trailing half, P2 leading half rotated 180°
        let tabletop = DuoLayoutSolver.solve(
            containerBounds: bookBounds,
            safeArea: bookSafe,
            hingeStatus: .fullyOpen,
            hingeAngleRadians: .pi,
            divisionRect: verticalCrease,
            prefersTwoPlayerTabletop: true
        )
        #expect(tabletop.primaryViewportFrame == CGRect(x: 478, y: 0, width: 454, height: 860))
        #expect(tabletop.secondaryViewportFrame == CGRect(x: 0, y: 0, width: 454, height: 860))

        // 4. Horizontal crease above safeArea.top (e.g. y: 31..55 with safeArea.top = 60):
        // deck must respect safeArea.top (starting at y = 60, never y = 59!)
        let highCrease = CGRect(x: 0, y: 31, width: 430, height: 24)
        let highCreaseClamshell = DuoLayoutSolver.solve(
            containerBounds: duoBounds,
            safeArea: EdgeInsets(top: 60, leading: 10, bottom: 34, trailing: 10),
            hingeStatus: .partiallyOpen,
            hingeAngleRadians: angle,
            divisionRect: highCrease
        )
        let clampedTopDeck = try! #require(highCreaseClamshell.cockpitDeckFrame)
        #expect(clampedTopDeck.minY == 60)
        #expect(clampedTopDeck.minX == 10 && clampedTopDeck.maxX == 420)
        #expect(clampedTopDeck.maxY == 898)
    }

    @Test("Tent arcade, cover compact, and slab fallback suppress HUD only when cockpit deck is visible")
    func tentCoverAndSlabFallbackRules() {
        let tentAngle = 295.0 * .pi / 180.0
        let tent = DuoLayoutSolver.solve(
            containerBounds: duoBounds,
            safeArea: safeArea,
            hingeStatus: .partiallyOpen,
            hingeAngleRadians: tentAngle,
            divisionRect: creaseRect
        )
        #expect(tent.posture == .tentArcade(angleRadians: tentAngle))
        #expect(tent.primaryViewportFrame == CGRect(x: 0, y: 0, width: 430, height: 454))
        #expect(tent.cockpitDeckFrame == nil)
        #expect(tent.suppressInGameHUD == false)

        let cover = DuoLayoutSolver.solve(
            containerBounds: duoBounds,
            safeArea: safeArea,
            hingeStatus: .closed,
            hingeAngleRadians: 0,
            divisionRect: nil
        )
        #expect(cover.posture == .coverCompact)
        #expect(cover.primaryViewportFrame == duoBounds)
        #expect(cover.cockpitDeckFrame == nil)
        #expect(cover.suppressInGameHUD == false)

        let slab = DuoLayoutSolver.solve(
            containerBounds: duoBounds,
            safeArea: safeArea,
            hingeStatus: .unknown,
            hingeAngleRadians: nil,
            divisionRect: nil
        )
        #expect(slab.posture == .fullCanvas)
        #expect(slab.primaryViewportFrame == duoBounds)
        #expect(slab.cockpitDeckFrame == nil)
        #expect(slab.suppressInGameHUD == false)
    }

    @Test("Tabletop 2-player face-to-face places Player 1 below crease and 180°-rotated Player 2 above crease")
    func tabletopTwoPlayerFaceToFaceGeometryAndRotation() {
        let metrics = DuoLayoutSolver.solve(
            containerBounds: duoBounds,
            safeArea: safeArea,
            hingeStatus: .fullyOpen,
            hingeAngleRadians: .pi,
            divisionRect: creaseRect,
            prefersTwoPlayerTabletop: true
        )

        #expect(metrics.posture == .tabletopTwoPlayerFaceToFace)
        #expect(metrics.cockpitDeckFrame == nil)
        #expect(metrics.suppressInGameHUD == false)

        #expect(metrics.primaryViewportFrame == CGRect(x: 0, y: 478, width: 430, height: 454))
        let p2Frame = try! #require(metrics.secondaryViewportFrame)
        #expect(p2Frame == CGRect(x: 0, y: 0, width: 430, height: 454))
        #expect(!metrics.primaryViewportFrame.intersects(creaseRect))
        #expect(!p2Frame.intersects(creaseRect))

        let unitPoint = CGPoint(x: 1, y: 1).applying(metrics.secondaryViewportTransform)
        #expect(abs(unitPoint.x - (-1.0)) < 1e-9)
        #expect(abs(unitPoint.y - (-1.0)) < 1e-9)
    }

    @Test("HingeSimulationController parses env vars, launch args, and cycles postures")
    @MainActor
    func hingeSimulationControllerParsingAndCycling() {
        let clamshell = HingeSimulationController.parseFromProcess(
            environment: ["DUODECK_SIM_POSTURE": "clamshell@115"],
            arguments: ["AppBinary"]
        )
        #expect(clamshell == .clamshellCockpit(angleRadians: 115.0 * .pi / 180.0))

        let tentFromArg = HingeSimulationController.parseFromProcess(
            environment: ["DUODECK_SIM_POSTURE": "cover"],
            arguments: ["AppBinary", "DUODECK_SIM_POSTURE=tent@300"]
        )
        #expect(tentFromArg == .tentArcade(angleRadians: 300.0 * .pi / 180.0))

        let tabletopFromFlag = HingeSimulationController.parseFromProcess(
            environment: [:],
            arguments: ["AppBinary", "--duodeck-sim-posture", "tabletop"]
        )
        #expect(tabletopFromFlag == .tabletopTwoPlayerFaceToFace)

        let controller = HingeSimulationController(
            environment: ["DUODECK_SIM_POSTURE": "clamshell@110"],
            arguments: []
        )
        #expect(controller.simulatedPosture == .clamshellCockpit(angleRadians: 110.0 * .pi / 180.0))
        #expect(controller.syntheticDivisionRect(in: duoBounds) != nil)
        // Landscape bounds synthesize a vertical division rect
        let landscapeDiv = try! #require(controller.syntheticDivisionRect(in: CGRect(x: 0, y: 0, width: 932, height: 430)))
        #expect(landscapeDiv.height > landscapeDiv.width)

        controller.cycleNextPosture()
        if case .tentArcade = controller.simulatedPosture {} else {
            Issue.record("Expected tentArcade after clamshellCockpit")
        }
        controller.clearOverride()
        #expect(controller.simulatedPosture == nil)
    }

    #if canImport(UIKit) && !os(watchOS)
    @Test("UIKit Coordinator refreshes view builders and onMetricsChanged observer before subsequent hinge layouts")
    @MainActor
    func uikitCoordinatorRefreshesClosuresAcrossUpdates() {
        let controller = HingeSimulationController(simulatedPosture: .clamshellCockpit(angleRadians: 2.0))
        var firstObserverCount = 0
        var secondObserverCount = 0

        let initialRep = DuoCockpitUIKitRepresentable(
            simulationController: controller,
            prefersTwoPlayerTabletop: false,
            onMetricsChanged: { _ in firstObserverCount += 1 },
            primaryViewport: { _ in Text("V1") },
            cockpitDeck: { _ in Text("D1") },
            secondaryViewport: { _ in EmptyView() }
        )

        let coordinator = initialRep.makeCoordinator()
        let container = DuoCockpitContainerView(
            primaryViewportView: coordinator.primaryHost.view,
            secondaryViewportView: coordinator.secondaryHost.view,
            cockpitDeckView: coordinator.deckHost.view,
            simulationController: controller
        )
        container.onLayoutMetricsChanged = { [weak coordinator] metrics in
            coordinator?.applyMetrics(metrics, notifyObserver: true)
        }

        container.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
        container.layoutIfNeeded()
        #expect(firstObserverCount == 1)
        #expect(secondObserverCount == 0)

        // Simulate SwiftUI updateUIView replacing closures with fresh observer & builders
        coordinator.onMetricsChanged = { _ in secondObserverCount += 1 }
        coordinator.primaryViewport = { _ in Text("V2") }
        coordinator.cockpitDeck = { _ in Text("D2") }

        // Next hinge-driven layout must notify the updated second observer, NOT the original first observer!
        controller.setSimulatedPosture(.tentArcade(angleRadians: 5.1))
        container.setNeedsLayout()
        container.layoutIfNeeded()
        #expect(firstObserverCount == 1)
        #expect(secondObserverCount == 1)
    }
    #endif
}
