import SwiftUI

@main
struct LinkUpApp: App {
    @StateObject private var appState = AppState()

    init() {
        LUAppearance.configure()
    }

    var body: some Scene {
        WindowGroup {
            TabView {
                RadarView()
                    .tabItem {
                        Label("Radar", systemImage: "dot.radiowaves.left.and.right")
                    }

                MessagesView()
                    .tabItem {
                        Label("Messages", systemImage: "message.fill")
                    }

                BroadcastsView()
                    .tabItem {
                        Label("Stages", systemImage: "megaphone.fill")
                    }
            }
            .tint(LUColor.accent)
            .preferredColorScheme(.dark)
            .background(LUColor.background.ignoresSafeArea())
            .environmentObject(appState)
            .onAppear {
                appState.start()
            }
            .onOpenURL { url in
                appState.handleIncomingURL(url)
            }
        }
    }
}
