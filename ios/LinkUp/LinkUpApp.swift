import SwiftUI

@main
struct LinkUpApp: App {
    @StateObject private var appState = AppState()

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
