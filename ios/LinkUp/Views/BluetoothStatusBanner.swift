import SwiftUI
import UIKit

/// Persistent, unobtrusive inline warning shown when Bluetooth is off or permission is denied.
/// Offers an "Open Settings" action without implying LinkUp can toggle iOS Bluetooth directly.
struct BluetoothStatusBanner: View {
    let availability: BluetoothAvailability
    var compact: Bool = false

    @Environment(\.openURL) private var openURL

    var body: some View {
        if availability.showsPersistentWarning, let message = availability.warningMessage {
            content(message: message)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(availability.accessibilityLabel)
                .accessibilityIdentifier("bluetooth.statusBanner")
        }
    }

    @ViewBuilder
    private func content(message: String) -> some View {
        let row = HStack(alignment: .top, spacing: 10) {
            Image(systemName: availability.iconSystemName)
                .font(compact ? .subheadline.weight(.semibold) : .body.weight(.semibold))
                .foregroundStyle(LUColor.alert)
                .padding(.top, 1)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Text(message)
                    .font(compact ? .caption : .subheadline)
                    .foregroundStyle(LUColor.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                if availability.showsSettingsAction {
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            openURL(url)
                        }
                    } label: {
                        Text(availability.settingsActionTitle)
                            .font(compact ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
                            .foregroundStyle(LUColor.accent)
                    }
                    .buttonStyle(.borderless)
                }
            }

            Spacer(minLength: 0)
        }

        if compact {
            row
                .padding(.vertical, 2)
        } else {
            row
                .padding(12)
                .background(
                    LUColor.alertSoft,
                    in: RoundedRectangle(cornerRadius: LURadius.inner, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: LURadius.inner, style: .continuous)
                        .strokeBorder(LUColor.alert.opacity(0.35), lineWidth: 1)
                )
        }
    }
}
