import SwiftUI

/// Step 2 of the first run (task 11a6cd45, audit be1b09e0 §5): ONE Bluetooth explainer.
///
/// This screen exists for exactly one reason: the OS Bluetooth prompt must not fire on top of Step 1
/// (username). The primary action is the only thing that touches CoreBluetooth — it starts the manager, which
/// is what makes iOS ask. "Not now" never asks and drops the app into Limited Read-Only Mode, with the same
/// route back from the radar banner. Camera, location and notifications are NOT mentioned as askable here.
struct BluetoothOnboardingView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 20) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 56))
                    .foregroundStyle(LUColor.violet)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 24)

                LUHeading(lead: "Find friends", highlight: "without a signal")
                    .multilineTextAlignment(.leading)
                    .accessibilityIdentifier("perm.bluetooth.title")

                Text(PermissionCopy.bluetoothStepBody)
                    .font(.body)
                    .foregroundStyle(LUColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("perm.bluetooth.body")

                Label(PermissionCopy.bluetoothStepFootnote, systemImage: "info.circle")
                    .font(.footnote)
                    .foregroundStyle(LUColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer()

                Button {
                    appState.completeBluetoothStep(enable: true)
                } label: {
                    Text(PermissionCopy.bluetoothStepPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .pillButton(primary: true)
                .accessibilityIdentifier("perm.bluetooth.enable")

                Button {
                    appState.completeBluetoothStep(enable: false)
                } label: {
                    Text(PermissionCopy.bluetoothStepSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .pillButton(primary: false)
                .accessibilityIdentifier("perm.bluetooth.notNow")

                Text(PermissionCopy.limitedModeBody)
                    .font(.caption2)
                    .foregroundStyle(LUColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("perm.bluetooth.limited")
            }
            .padding()
            .background(LUColor.background.ignoresSafeArea())
            .luGlow()
            .tint(LUColor.accent)
            .navigationTitle("Step 2 of 2")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
