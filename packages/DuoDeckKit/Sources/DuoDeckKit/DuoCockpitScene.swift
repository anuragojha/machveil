import CoreGraphics
import SwiftUI

#if canImport(UIKit) && !os(watchOS)
import UIKit

/// Vendor-neutral hardware posture sensor adapter protocol so foldable or dual-screen hardware
/// integrations can be injected at runtime without coupling `DuoDeckKit` to pre-release SDK headers.
@MainActor
public protocol DuoHardwarePostureProviding: AnyObject {
    func attach(
        to view: UIView,
        onUpdate: @escaping @MainActor (_ status: DuoHingeStatus, _ angleRadians: Double?, _ divisionRect: CGRect?) -> Void
    )
    func activeDivisionRect(in view: UIView) -> CGRect?
}

/// Process-wide optional factory for registering a custom hardware posture provider on supported devices.
@MainActor
public enum DuoHardwarePostureRegistry {
    public static var makeDefaultProvider: (@MainActor () -> DuoHardwarePostureProviding?)?
}

/// Native UIKit host container integrating optional `DuoHardwarePostureProviding` sensors
/// with deterministic posture simulation and single-pane slab fallback.
@MainActor
public final class DuoCockpitContainerView: UIView {
    public let primaryViewportView: UIView
    public let secondaryViewportView: UIView
    public let cockpitDeckView: UIView

    public var simulationController: HingeSimulationController? {
        didSet { setNeedsLayout() }
    }

    public var prefersTwoPlayerTabletop: Bool = false {
        didSet {
            if oldValue != prefersTwoPlayerTabletop {
                setNeedsLayout()
            }
        }
    }

    public var onLayoutMetricsChanged: ((DuoLayoutMetrics) -> Void)?

    public private(set) var currentMetrics: DuoLayoutMetrics?
    private var hardwarePostureProvider: DuoHardwarePostureProviding?
    private var hardwareHingeStatus: DuoHingeStatus = .unknown
    private var hardwareHingeAngleRadians: Double?
    private var hardwareReportedDivisionRect: CGRect?

    public init(
        primaryViewportView: UIView? = nil,
        secondaryViewportView: UIView? = nil,
        cockpitDeckView: UIView? = nil,
        simulationController: HingeSimulationController? = nil,
        hardwarePostureProvider: DuoHardwarePostureProviding? = nil
    ) {
        self.primaryViewportView = primaryViewportView ?? UIView()
        self.secondaryViewportView = secondaryViewportView ?? UIView()
        self.cockpitDeckView = cockpitDeckView ?? UIView()
        self.simulationController = simulationController
        self.hardwarePostureProvider = hardwarePostureProvider ?? DuoHardwarePostureRegistry.makeDefaultProvider?()
        super.init(frame: .zero)
        configureHierarchy()
        installHardwarePostureProviderIfAvailable()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureHierarchy() {
        backgroundColor = .black
        addSubview(primaryViewportView)
        addSubview(secondaryViewportView)
        addSubview(cockpitDeckView)
        secondaryViewportView.isHidden = true
        cockpitDeckView.isHidden = true
    }

    private func installHardwarePostureProviderIfAvailable() {
        hardwarePostureProvider?.attach(to: self) { [weak self] status, angleRadians, divisionRect in
            guard let self else { return }
            self.hardwareHingeStatus = status
            self.hardwareHingeAngleRadians = angleRadians
            self.hardwareReportedDivisionRect = divisionRect
            self.setNeedsLayout()
        }
    }

    public override func layoutSubviews() {
        super.layoutSubviews()

        let uiSafe = safeAreaInsets
        let safeEdges = EdgeInsets(
            top: uiSafe.top,
            leading: uiSafe.left,
            bottom: uiSafe.bottom,
            trailing: uiSafe.right
        )

        var divisionRect: CGRect? = hardwarePostureProvider?.activeDivisionRect(in: self) ?? hardwareReportedDivisionRect

        if divisionRect == nil, let simDivision = simulationController?.syntheticDivisionRect(in: bounds) {
            divisionRect = simDivision
        }

        let effectiveTwoPlayer = prefersTwoPlayerTabletop || (simulationController?.prefersTwoPlayerTabletop ?? false)

        let metrics = DuoLayoutSolver.solve(
            containerBounds: bounds,
            safeArea: safeEdges,
            hingeStatus: hardwareHingeStatus,
            hingeAngleRadians: hardwareHingeAngleRadians,
            divisionRect: divisionRect,
            postureOverride: simulationController?.simulatedPosture,
            prefersTwoPlayerTabletop: effectiveTwoPlayer
        )

        primaryViewportView.frame = metrics.primaryViewportFrame

        if let secondaryFrame = metrics.secondaryViewportFrame, !secondaryFrame.isEmpty {
            secondaryViewportView.isHidden = false
            secondaryViewportView.transform = .identity
            secondaryViewportView.frame = secondaryFrame
            secondaryViewportView.transform = metrics.secondaryViewportTransform
        } else {
            secondaryViewportView.isHidden = true
            secondaryViewportView.transform = .identity
            secondaryViewportView.frame = .zero
        }

        if let deckFrame = metrics.cockpitDeckFrame, !deckFrame.isEmpty {
            cockpitDeckView.isHidden = false
            cockpitDeckView.frame = deckFrame
        } else {
            cockpitDeckView.isHidden = true
            cockpitDeckView.frame = .zero
        }

        if currentMetrics != metrics {
            currentMetrics = metrics
            onLayoutMetricsChanged?(metrics)
        }
    }
}

internal struct DuoCockpitUIKitRepresentable<
    PrimaryViewport: View,
    CockpitDeck: View,
    SecondaryViewport: View
>: UIViewRepresentable {
    var simulationController: HingeSimulationController
    var prefersTwoPlayerTabletop: Bool
    var onMetricsChanged: ((DuoLayoutMetrics) -> Void)?
    var primaryViewport: (DuoLayoutMetrics) -> PrimaryViewport
    var cockpitDeck: (DuoLayoutMetrics) -> CockpitDeck
    var secondaryViewport: (DuoLayoutMetrics) -> SecondaryViewport

    @MainActor
    final class Coordinator {
        let primaryHost: UIHostingController<AnyView>
        let deckHost: UIHostingController<AnyView>
        let secondaryHost: UIHostingController<AnyView>
        var latestMetrics: DuoLayoutMetrics

        var onMetricsChanged: ((DuoLayoutMetrics) -> Void)?
        var primaryViewport: (DuoLayoutMetrics) -> PrimaryViewport
        var cockpitDeck: (DuoLayoutMetrics) -> CockpitDeck
        var secondaryViewport: (DuoLayoutMetrics) -> SecondaryViewport

        init(
            initialMetrics: DuoLayoutMetrics,
            onMetricsChanged: ((DuoLayoutMetrics) -> Void)?,
            primaryViewport: @escaping (DuoLayoutMetrics) -> PrimaryViewport,
            cockpitDeck: @escaping (DuoLayoutMetrics) -> CockpitDeck,
            secondaryViewport: @escaping (DuoLayoutMetrics) -> SecondaryViewport
        ) {
            self.latestMetrics = initialMetrics
            self.onMetricsChanged = onMetricsChanged
            self.primaryViewport = primaryViewport
            self.cockpitDeck = cockpitDeck
            self.secondaryViewport = secondaryViewport
            self.primaryHost = UIHostingController(rootView: AnyView(EmptyView()))
            self.deckHost = UIHostingController(rootView: AnyView(EmptyView()))
            self.secondaryHost = UIHostingController(rootView: AnyView(EmptyView()))
            self.primaryHost.view.backgroundColor = .clear
            self.deckHost.view.backgroundColor = .clear
            self.secondaryHost.view.backgroundColor = .clear
        }

        func applyMetrics(_ metrics: DuoLayoutMetrics, notifyObserver: Bool) {
            latestMetrics = metrics
            primaryHost.rootView = AnyView(primaryViewport(metrics))
            deckHost.rootView = AnyView(cockpitDeck(metrics))
            secondaryHost.rootView = AnyView(secondaryViewport(metrics))
            if notifyObserver {
                onMetricsChanged?(metrics)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        let initial = DuoLayoutMetrics(
            posture: .fullCanvas,
            primaryViewportFrame: .zero,
            secondaryViewportFrame: nil,
            secondaryViewportTransform: .identity,
            cockpitDeckFrame: nil,
            creaseExclusionFrame: nil,
            suppressInGameHUD: false
        )
        return Coordinator(
            initialMetrics: initial,
            onMetricsChanged: onMetricsChanged,
            primaryViewport: primaryViewport,
            cockpitDeck: cockpitDeck,
            secondaryViewport: secondaryViewport
        )
    }

    func makeUIView(context: Context) -> DuoCockpitContainerView {
        let coordinator = context.coordinator
        let container = DuoCockpitContainerView(
            primaryViewportView: coordinator.primaryHost.view,
            secondaryViewportView: coordinator.secondaryHost.view,
            cockpitDeckView: coordinator.deckHost.view,
            simulationController: simulationController
        )
        container.prefersTwoPlayerTabletop = prefersTwoPlayerTabletop
        container.onLayoutMetricsChanged = { [weak coordinator] metrics in
            coordinator?.applyMetrics(metrics, notifyObserver: true)
        }
        return container
    }

    func updateUIView(_ uiView: DuoCockpitContainerView, context: Context) {
        // Keep the coordinator's closures synchronized with the latest SwiftUI render pass
        // so future hardware posture / layoutSubviews events always invoke fresh builders and observers.
        context.coordinator.onMetricsChanged = onMetricsChanged
        context.coordinator.primaryViewport = primaryViewport
        context.coordinator.cockpitDeck = cockpitDeck
        context.coordinator.secondaryViewport = secondaryViewport

        _ = simulationController.simulatedPosture
        _ = simulationController.prefersTwoPlayerTabletop
        uiView.simulationController = simulationController
        uiView.prefersTwoPlayerTabletop = prefersTwoPlayerTabletop

        let metrics = uiView.currentMetrics ?? context.coordinator.latestMetrics
        context.coordinator.applyMetrics(metrics, notifyObserver: false)
        uiView.setNeedsLayout()
    }
}
#endif

/// Cross-platform SwiftUI foldable cockpit container scene.
/// Uses `DuoCockpitContainerView` on iOS (with pluggable `DuoHardwarePostureProviding` sensor support),
/// and `DuoLayoutSolver` + `HingeSimulationController` directly on macOS and watchOS.
public struct DuoCockpitScene<
    PrimaryViewport: View,
    CockpitDeck: View,
    SecondaryViewport: View
>: View {
    private var simulationController: HingeSimulationController
    private var prefersTwoPlayerTabletop: Bool
    private var onMetricsChanged: ((DuoLayoutMetrics) -> Void)?
    private var primaryViewport: (DuoLayoutMetrics) -> PrimaryViewport
    private var cockpitDeck: (DuoLayoutMetrics) -> CockpitDeck
    private var secondaryViewport: (DuoLayoutMetrics) -> SecondaryViewport

    public init(
        simulationController: HingeSimulationController,
        prefersTwoPlayerTabletop: Bool = false,
        onMetricsChanged: ((DuoLayoutMetrics) -> Void)? = nil,
        @ViewBuilder primaryViewport: @escaping (DuoLayoutMetrics) -> PrimaryViewport,
        @ViewBuilder cockpitDeck: @escaping (DuoLayoutMetrics) -> CockpitDeck,
        @ViewBuilder secondaryViewport: @escaping (DuoLayoutMetrics) -> SecondaryViewport
    ) {
        self.simulationController = simulationController
        self.prefersTwoPlayerTabletop = prefersTwoPlayerTabletop
        self.onMetricsChanged = onMetricsChanged
        self.primaryViewport = primaryViewport
        self.cockpitDeck = cockpitDeck
        self.secondaryViewport = secondaryViewport
    }

    public var body: some View {
        ZStack(alignment: .topTrailing) {
            platformContent
            if simulationController.isDebugPillVisible {
                DuoSimulationDebugPill(controller: simulationController)
                    .padding(12)
            }
        }
    }

    @ViewBuilder
    private var platformContent: some View {
        #if canImport(UIKit) && !os(watchOS)
        DuoCockpitUIKitRepresentable(
            simulationController: simulationController,
            prefersTwoPlayerTabletop: prefersTwoPlayerTabletop,
            onMetricsChanged: onMetricsChanged,
            primaryViewport: primaryViewport,
            cockpitDeck: cockpitDeck,
            secondaryViewport: secondaryViewport
        )
        .ignoresSafeArea()
        #else
        GeometryReader { proxy in
            let containerBounds = CGRect(origin: .zero, size: proxy.size)
            let metrics = DuoLayoutSolver.solve(
                containerBounds: containerBounds,
                safeArea: proxy.safeAreaInsets,
                hingeStatus: .unknown,
                hingeAngleRadians: nil,
                divisionRect: simulationController.syntheticDivisionRect(in: containerBounds),
                postureOverride: simulationController.simulatedPosture,
                prefersTwoPlayerTabletop: prefersTwoPlayerTabletop || simulationController.prefersTwoPlayerTabletop
            )
            ZStack(alignment: .topLeading) {
                Color.black
                primaryViewport(metrics)
                    .frame(
                        width: metrics.primaryViewportFrame.width,
                        height: metrics.primaryViewportFrame.height
                    )
                    .position(
                        x: metrics.primaryViewportFrame.midX,
                        y: metrics.primaryViewportFrame.midY
                    )

                if let secondaryFrame = metrics.secondaryViewportFrame, !secondaryFrame.isEmpty {
                    secondaryViewport(metrics)
                        .frame(width: secondaryFrame.width, height: secondaryFrame.height)
                        .rotationEffect(.radians(.pi))
                        .position(x: secondaryFrame.midX, y: secondaryFrame.midY)
                }

                if let deckFrame = metrics.cockpitDeckFrame, !deckFrame.isEmpty {
                    cockpitDeck(metrics)
                        .frame(width: deckFrame.width, height: deckFrame.height)
                        .position(x: deckFrame.midX, y: deckFrame.midY)
                }
            }
            .onChange(of: metrics, initial: true) { _, updated in
                onMetricsChanged?(updated)
            }
        }
        #endif
    }
}
