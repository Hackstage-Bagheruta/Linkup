import SwiftUI

@main
struct LinkUpApp: App {
    @StateObject private var appState: AppState
    @Environment(\.scenePhase) private var scenePhase

    init() {
        LUAppearance.configure()
        // LOW-9: create AppState (and start BLE if onboarding is done) at launch, not when the first view is
        // built, so a background relaunch by CoreBluetooth state restoration also restores the managers.
        let state = AppState()
        _appState = StateObject(wrappedValue: state)
    }

    var body: some Scene {
        WindowGroup {
            Group {
                // P1 permission onboarding (11a6cd45, audit be1b09e0 §5.1): two steps only.
                // Step 1 (LOW-8 username) asks nothing; step 2 is the single Bluetooth explainer, whose
                // "Enable Bluetooth" is the only thing in the first run that can raise an OS prompt.
                // Camera, location and notifications are asked just-in-time by the screens that need them.
                switch appState.firstRunStep {
                case .username:
                    // LOW-8: pick a username before BLE starts advertising IDENTITY.
                    UsernameOnboardingView()
                case .bluetooth:
                    BluetoothOnboardingView()
                case .done:
                    TabView(selection: $appState.selectedTab) {
                        RadarView()
                            .tabItem {
                                Label("Radar", systemImage: "dot.radiowaves.left.and.right")
                            }
                            .tag(AppTab.radar)

                        MessagesView()
                            .tabItem {
                                Label("Conversations", systemImage: "message.fill")
                            }
                            .tag(AppTab.conversations)

                        BroadcastsView()
                            .tabItem {
                                Label("Stages", systemImage: "megaphone.fill")
                            }
                            .tag(AppTab.stages)
                    }
                    .onAppear {
                        appState.start()
                        // BUG d8aae86b: one app-wide LOW-2 SAS presenter above every sheet and tab.
                        PairingOverlayController.shared.attach(appState)
                    }
                    // LOW-6: "Is this still valid?" within 50 m of a report, on any tab.
                    .modifier(IssueReportPromptModifier())
                }
            }
            .tint(LUColor.accent)
            .preferredColorScheme(.dark)
            .background(LUColor.background.ignoresSafeArea())
            .environmentObject(appState)
            .onOpenURL { url in
                appState.handleIncomingURL(url)
            }
            .onChange(of: scenePhase) { phase in
                appState.setAppActive(phase == .active)
            }
        }
    }
}
