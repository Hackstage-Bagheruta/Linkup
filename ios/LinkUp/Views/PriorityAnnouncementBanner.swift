import SwiftUI

/// ORG-IOS (task f0ff4363): the in-app banner for a **priority 2** official announcement.
///
/// The announcement itself arrives through the ordinary verified path (BLE BCAST or a frame fetched from
/// `GET /device/v1/announcements` and replayed through the same decode step), so by the time this view shows it the
/// Ed25519 signature has already been checked against `org_keys.json`. The banner only adds placement: it sits above
/// Messages and the Announcements feed until the user dismisses it, and the text stays in the feed afterwards.
struct PriorityAnnouncementBanner: View {
    let alert: OrganizerBroadcast
    let onDismiss: () -> Void
    let onOpen: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: LUSpacing.s) {
            HStack(spacing: 8) {
                Label("Priority announcement", systemImage: "exclamationmark.triangle.fill")
                    .luChip(tint: LUColor.alert, fill: LUColor.alertSoft)
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(LUColor.textSecondary)
                .accessibilityLabel("Dismiss priority announcement")
            }

            Text(alert.text)
                .font(LUFont.body)
                .foregroundStyle(LUColor.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("announcement.priorityBanner")

            HStack(spacing: 10) {
                Text(alert.createdAt, style: .relative)
                    .font(LUFont.chip)
                    .foregroundStyle(LUColor.textSecondary)
                Spacer()
                Button("Read", action: onOpen)
                    .pillButton(primary: false, compact: true)
            }
        }
        .glassCard(padding: 14)
        .overlay(
            RoundedRectangle(cornerRadius: LURadius.card, style: .continuous)
                .stroke(LUColor.alert.opacity(0.5), lineWidth: 1)
        )
    }
}
