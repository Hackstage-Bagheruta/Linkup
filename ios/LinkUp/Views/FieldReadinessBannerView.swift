import SwiftUI
import UIKit

// FIELD-AUDIT (feat/field-permission-audit) — the visible half.
//
// One compact banner, on Radar and on Find, naming the capability that is missing and the one thing to do about
// it. Three properties are non-negotiable, and each is a line of code below rather than a good intention:
//
//   1. NOT BLOCKING. It is an inline row inside the screen's existing scroll content. The map, the compass dial,
//      the friend list and the radar keep working underneath it: no overlay, no sheet, no `.disabled`.
//   2. NOT PERMANENTLY DISMISSABLE. There is no dismiss control at all. The only way to make it go away is for
//      the capability to appear — which is precisely the state the app must not let anyone forget. (A dismiss
//      button is how "Motion & Fitness is off" would become invisible for a whole field session, again.)
//   3. NEVER CACHED. It refreshes on appear and on every return to the foreground, so a grant made in Settings
//      shows up when the user comes back instead of on the next launch.

/// SF Symbols and tints for the banner and the panel. Presentation only; the model owns no view types.
enum FieldReadinessPresentation {
    static func symbolName(for capability: FieldCapability) -> String {
        switch capability {
        case .motionFitness: return "figure.walk"
        case .bluetooth: return "antenna.radiowaves.left.and.right.slash"
        case .location: return "location.slash.fill"
        case .camera: return "camera.fill"
        case .notifications: return "bell.slash.fill"
        }
    }

    /// Coral for both severities on purpose: tokens.md reserves `alert` for alerts, and a degraded capability IS
    /// an alert. What separates "less exact" from "does not work" is the copy and the icon, not the hue — a
    /// two-colour scheme here would tempt the next reader into treating `degraded` as ignorable.
    static func tint(for severity: FieldReadinessSeverity) -> Color {
        LUColor.alert
    }

    static func fill(for severity: FieldReadinessSeverity) -> Color {
        severity == .blocked ? LUColor.alertSoft : LUColor.glassFill
    }
}

/// Runs the model's one action. Shared by the banner and the panel so both always do the same thing.
@MainActor
enum FieldReadinessActionRouter {
    static func perform(
        _ action: FieldReadinessAction,
        appState: AppState,
        monitor: FieldReadinessMonitor,
        openURL: OpenURLAction
    ) {
        switch action {
        case .ask(let capability):
            appState.fieldReadinessAsk(capability) { monitor.refresh() }
        case .openSettings(let capability):
            if let url = URL(string: FieldSettingsRoute.urlString(for: capability)) {
                openURL(url)
            }
        case .none:
            // A device restriction, or a transient state: there is no honest action, so nothing renders a button.
            break
        }
    }
}

/// The banner as dropped into a screen: resolves `AppState` and hands the observable monitor to the body.
struct FieldReadinessBannerView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        FieldReadinessBannerBody(monitor: appState.fieldReadiness)
    }
}

private struct FieldReadinessBannerBody: View {
    @ObservedObject var monitor: FieldReadinessMonitor
    @EnvironmentObject private var appState: AppState
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if let banner = monitor.report.banner {
                row(banner)
            }
        }
        .onAppear { monitor.refresh() }
        .onChange(of: scenePhase) { phase in
            // Coming back from Settings is the single most likely fix; re-observe rather than trust the old answer.
            if phase == .active { monitor.refresh() }
        }
    }

    @ViewBuilder
    private func row(_ banner: FieldReadinessBanner) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: FieldReadinessPresentation.symbolName(for: banner.capability))
                .font(.caption.weight(.semibold))
                .foregroundStyle(FieldReadinessPresentation.tint(for: monitor.report.overall))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(banner.headline)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(LUColor.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if let otherSummary = banner.otherSummary {
                    Text(otherSummary)
                        .font(.caption2)
                        .foregroundStyle(LUColor.textSecondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 0)

            if let actionTitle = banner.actionTitle {
                Button {
                    FieldReadinessActionRouter.perform(
                        banner.action,
                        appState: appState,
                        monitor: monitor,
                        openURL: openURL
                    )
                } label: {
                    Text(actionTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(FieldReadinessPresentation.tint(for: banner.problem.severity))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.trailing)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            FieldReadinessPresentation.fill(for: banner.problem.severity),
            in: RoundedRectangle(cornerRadius: LURadius.inner, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: LURadius.inner, style: .continuous)
                .strokeBorder(
                    FieldReadinessPresentation.tint(for: banner.problem.severity).opacity(0.35),
                    lineWidth: 1
                )
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(banner.accessibilityLabel)
        .accessibilityIdentifier(FieldReadinessCopy.bannerIdentifier)
    }
}
