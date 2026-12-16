import SwiftUI

@main
struct MachVeilDuoApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var session = DuoGameSessionController()

    var body: some Scene {
        WindowGroup {
            Group {
                if session.isROMInstalled {
                    DuoCockpitRootView(session: session)
                } else {
                    ROMSetupView(session: session)
                }
            }
            .preferredColorScheme(.dark)
            .statusBarHidden(true)
            .onOpenURL { incomingURL in
                session.handleIncomingURL(incomingURL)
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            session.handleScenePhaseChange(newPhase)
        }
    }
}
