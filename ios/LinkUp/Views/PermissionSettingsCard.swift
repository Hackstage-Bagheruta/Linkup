import SwiftUI
import UIKit

/// The one permission card every screen uses once a permission is denied or restricted (audit be1b09e0 §3/§5):
/// QR scanner (camera), offline map (location), announcements (notifications), radar (Bluetooth).
///
/// Renders exactly three shapes:
///  · `.needsSettings` — the question + "Open Settings" (the only way back on iOS);
///  · `.blocked`       — the question + an explanation that Settings cannot help (Screen Time / MDM / hardware);
///  · `.ask`           — the pre-prompt copy + an optional "ask now" action the caller supplies.
/// The caller always places its own fallback (paste an invite link, the map without a dot, …) around it.
struct PermissionSettingsCard: View {
    let kind: PermissionKind
    let outcome: PermissionOutcome
    /// Ask state only: label of the button that triggers the system prompt (`nil` hides it).
    var askActionTitle: String? = nil
    var askAction: (() -> Void)? = nil
    var compact: Bool = false

    @Environment(\.openURL) private var openURL

    private var state: PermissionUIState { PermissionGuidance.uiState(for: outcome) }

    private var hint: PermissionCopy.Hint {
        switch state {
        case .needsSettings: return PermissionCopy.deniedHint(for: kind)
        case .blocked: return PermissionCopy.restrictedHint(for: kind)
        case .ask, .active: return PermissionCopy.rationale(for: kind)
        }
    }

    private var iconName: String {
        switch kind {
        case .bluetooth: return state == .active ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash"
        case .camera: return "camera.fill.badge.ellipsis"
        case .location: return "location.slash.fill"
        case .notifications: return "bell.slash.fill"
        }
    }

    var body: some View {
        if state == .active {
            EmptyView()
        } else {
            card
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: iconName)
                    .font(compact ? .caption.weight(.semibold) : .body.weight(.semibold))
                    .foregroundStyle(state == .blocked ? LUColor.textSecondary : LUColor.alert)
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                Text(hint.title)
                    .font(compact ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
                    .foregroundStyle(LUColor.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(hint.body)
                .font(compact ? .caption2 : .caption)
                .foregroundStyle(LUColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if state == .needsSettings {
                // Never shown for `.blocked`: Settings cannot lift Screen Time / MDM restrictions.
                Button {
                    openSettings()
                } label: {
                    Text(PermissionCopy.openSettings)
                        .font(compact ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
                        .foregroundStyle(LUColor.accent)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("permission.settings.\(kind.rawValue)")
            } else if state == .ask, let askActionTitle, let askAction {
                Button(action: askAction) {
                    Text(askActionTitle)
                        .font(compact ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
                        .foregroundStyle(LUColor.accent)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("permission.ask.\(kind.rawValue)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(compact ? 10 : 12)
        .background(LUColor.alertSoft, in: RoundedRectangle(cornerRadius: LURadius.inner, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: LURadius.inner, style: .continuous)
                .strokeBorder(LUColor.alert.opacity(0.35), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("permission.card.\(kind.rawValue)")
    }

    private func openSettings() {
        if let url = URL(string: PermissionSettingsLink.urlString(for: kind)) {
            openURL(url)
        }
    }
}

/// Label-only row used inside existing chips (Announcements "Alerts off") without a full card.
struct PermissionSettingsRow: View {
    let kind: PermissionKind
    var title: String? = nil
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            if let url = URL(string: PermissionSettingsLink.urlString(for: kind)) {
                openURL(url)
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "gearshape.fill")
                    .foregroundStyle(LUColor.alert)
                Text(title ?? PermissionCopy.deniedHint(for: kind).title)
                    .foregroundStyle(LUColor.textPrimary)
                Text("· \(PermissionCopy.openSettings)")
                    .foregroundStyle(LUColor.accent)
                Spacer(minLength: 0)
            }
            .font(.caption.weight(.semibold))
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("permission.row.\(kind.rawValue)")
    }
}
