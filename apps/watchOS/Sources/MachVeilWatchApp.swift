import SwiftUI

/// Native watchOS entry point supporting Mode 1 (Paired 100 Hz WristStick Motion & Recoil Controller)
/// and Mode 2 (Standalone 240p ARM NEON Software-Rasterized Watch Engine).
@main
struct MachVeilWatchApp: App {
    enum WatchAppMode: String {
        case pairedController
        case standaloneEngine
    }

    @StateObject private var motionController = WatchMotionController()
    @StateObject private var romReceiver = WatchRomReceiver()
    @State private var activeMode: WatchAppMode = .pairedController

    var body: some Scene {
        WindowGroup {
            Group {
                switch activeMode {
                case .pairedController:
                    PairedControllerView(
                        controller: motionController,
                        onSwitchToSolo: { activeMode = .standaloneEngine }
                    )
                case .standaloneEngine:
                    StandaloneWatchGameView(
                        romReceiver: romReceiver,
                        motionController: motionController,
                        onSwitchToPaired: { activeMode = .pairedController }
                    )
                }
            }
            .preferredColorScheme(.dark)
        }
    }
}
