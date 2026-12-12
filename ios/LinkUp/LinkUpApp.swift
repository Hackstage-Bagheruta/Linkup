import SwiftUI

@main
struct LinkUpApp: App {
    @StateObject private var appState = AppState()
    @State private var selectedTab: LinkUpTab = .radar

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
                    TabView(selection: $selectedTab) {
                        RadarView()
                            .tabItem {
                                Label("Radar", systemImage: "dot.radiowaves.left.and.right")
                            }
                            .tag(LinkUpTab.radar)

                        MessagesView()
                            .tabItem {
                                Label("Conversations", systemImage: "message.fill")
                            }
                            .tag(LinkUpTab.conversations)

                        BroadcastsView()
                            .tabItem {
                                Label("Stages", systemImage: "megaphone.fill")
                            }
                            .tag(LinkUpTab.stages)
                    }
                    // REDESIGN-2: the active tab tint follows the tab (people = violet, live = green).
                    .tint(selectedTab.tint)
                    .onAppear {
                        appState.start()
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

/// Top-level tabs. REDESIGN-2 (tokens.md rule 2): each tab's tint matches its job.
enum LinkUpTab: Hashable {
    case radar
    case conversations
    case stages

    var tint: Color {
        switch self {
        case .conversations: return LUColor.violet
        case .radar, .stages: return LUColor.accent
        }
    }
}
