import SwiftUI

@main
struct LinkUpApp: App {
    @StateObject private var appState = AppState()

    init() {
        LUAppearance.configure()
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if appState.needsUsernameOnboarding {
                    // LOW-8: pick a username before BLE starts advertising IDENTITY.
                    UsernameOnboardingView()
                } else {
                    TabView {
                        RadarView()
                            .tabItem {
                                Label("Radar", systemImage: "dot.radiowaves.left.and.right")
                            }

                        MessagesView()
                            .tabItem {
                                Label("Conversations", systemImage: "message.fill")
                            }

                        BroadcastsView()
                            .tabItem {
                                Label("Stages", systemImage: "megaphone.fill")
                            }
                    }
                    .onAppear {
                        appState.start()
                        // BUG d8aae86b: one app-wide LOW-2 SAS presenter above every sheet and tab.
                        PairingOverlayController.shared.attach(appState)
                    }
                }
            }
            .tint(LUColor.accent)
            .preferredColorScheme(.dark)
            .background(LUColor.background.ignoresSafeArea())
            .environmentObject(appState)
            .onOpenURL { url in
                appState.handleIncomingURL(url)
            }
        }
    }
}
