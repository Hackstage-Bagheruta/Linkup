import SwiftUI

// LOW-6 (1837bea6): Report picker, report detail (Yes/No, organizer Resolve) and the organizer list.

enum IssueReportStyle {
    static let orange = Color(red: 1.0, green: 0.52, blue: 0.0)
    static let confirmedRed = Color(red: 0.86, green: 0.15, blue: 0.15)

    static func ageText(createdAt: UInt32, now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince1970) - Int(createdAt)) / 60
        if minutes < 1 { return "Just now" }
        if minutes < 60 { return "\(minutes) min ago" }
        return "\(minutes / 60) h \(minutes % 60) min ago"
    }
}

/// Category icon in an orange (or red when Confirmed) circle.
struct IssueReportIcon: View {
    let category: IssueReportCategory
    var confirmed: Bool = false
    var size: CGFloat = 40

    var body: some View {
        Image(systemName: category.symbol)
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(confirmed ? IssueReportStyle.confirmedRed : IssueReportStyle.orange, in: Circle())
            .accessibilityHidden(true)
    }
}

// MARK: - Report picker (10 fixed categories, no free text)

struct IssueReportPickerSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var selected: IssueReportCategory?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(IssueReportCategory.all) { category in
                        Button {
                            selected = category
                        } label: {
                            HStack(spacing: 12) {
                                IssueReportIcon(category: category, size: 34)
                                Text(category.label)
                                    .foregroundStyle(Color(uiColor: .label))
                                Spacer()
                                if selected == category {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(IssueReportStyle.orange)
                                }
                            }
                        }
                        .accessibilityAddTraits(selected == category ? .isSelected : [])
                        .accessibilityIdentifier("report.category.\(category.id)")
                    }
                } footer: {
                    Text("Shares only this category and your current position with people nearby. No name, no message.")
                }
            }
            .navigationTitle("Report an issue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        guard let selected else { return }
                        if case .success = appState.sendIssueReport(category: selected) {
                            dismiss()
                        }
                    }
                    .disabled(selected == nil || appState.issueReportAvailability != .ready)
                    .accessibilityIdentifier("report.send")
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let message = appState.issueReportAvailability.message {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 8)
                }
            }
        }
    }
}

// MARK: - Report detail (tap on an orange dot)

struct IssueReportDetailSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let reportId: Data

    private var pin: IssueReportPin? {
        appState.issueReportPins.first { $0.id == reportId }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let pin {
                    content(pin)
                } else if appState.serverResolvedReportIds.contains(reportId) {
                    // ORG-IOS: the organizers resolved it (GET /device/v1/reports/active), even if the signed
                    // RESOLVE frame has not reached this phone over BLE yet.
                    Label("Resolved by the organizers.", systemImage: "checkmark.seal.fill")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text("This report has ended.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .padding()
            .navigationTitle("Report")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func content(_ pin: IssueReportPin) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                IssueReportIcon(category: pin.category, confirmed: pin.isConfirmed, size: 48)
                VStack(alignment: .leading, spacing: 4) {
                    Text(pin.category.label)
                        .font(.headline)
                    Text(IssueReportStyle.ageText(createdAt: pin.createdAt, now: Date()))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Label("\(pin.confirmationsText) confirmed", systemImage: "hand.thumbsup.fill")
                    .font(.subheadline.monospacedDigit())
                if pin.isConfirmed {
                    Text("Confirmed")
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(IssueReportStyle.confirmedRed.opacity(0.15), in: Capsule())
                        .foregroundStyle(IssueReportStyle.confirmedRed)
                }
            }
            .accessibilityElement(children: .combine)

            if pin.countsAreApproximate {
                Text("Counts are approximate: each phone sees only the answers that reached it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if pin.canVote {
                Text("Is this still valid?")
                    .font(.subheadline.weight(.semibold))
                HStack(spacing: 12) {
                    Button("Yes") { appState.voteOnIssueReport(id: pin.id, yes: true) }
                        .pillButton(primary: true)
                        .accessibilityIdentifier("report.vote.yes")
                    Button("No") { appState.voteOnIssueReport(id: pin.id, yes: false) }
                        .pillButton(primary: false)
                        .accessibilityIdentifier("report.vote.no")
                }
            } else if pin.isOwn {
                Text("You reported this.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if pin.hasVoted {
                Text("Thanks, you answered.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if appState.canResolveIssueReports {
                Button {
                    if appState.resolveIssueReport(id: pin.id) { dismiss() }
                } label: {
                    Label("Mark resolved", systemImage: "checkmark.seal.fill")
                        .frame(maxWidth: .infinity)
                }
                .pillButton(primary: true)
                .accessibilityIdentifier("report.resolve")
            }

            Spacer()
        }
    }
}

// MARK: - Organizer list (organizer key unlocked)

struct IssueReportOrganizerListSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if appState.issueReportPins.isEmpty {
                    Text("No active reports.")
                        .foregroundStyle(.secondary)
                }
                // ORG-IOS: what the *server* says has ended (resolved or expired), so the desk and the phone agree
                // even when this phone never received the signed RESOLVE over BLE.
                if !appState.serverEndedReports.isEmpty {
                    Section("Ended (from the organizers)") {
                        ForEach(appState.serverEndedReports) { pin in
                            HStack(spacing: 12) {
                                IssueReportIcon(category: pin.category, size: 30)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(pin.category.label)
                                        .font(.subheadline.weight(.semibold))
                                    Text("\(pin.status == .resolved ? "Resolved" : "Expired") · \(pin.yes) yes · \(pin.no) no")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .accessibilityIdentifier("report.ended.\(pin.id.hexString)")
                        }
                    }
                }
                ForEach(appState.issueReportPins) { pin in
                    HStack(spacing: 12) {
                        IssueReportIcon(category: pin.category, confirmed: pin.isConfirmed, size: 34)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(pin.category.label)
                                .font(.subheadline.weight(.semibold))
                            Text("\(pin.isConfirmed ? "Confirmed · " : "")\(pin.confirmationsText) · \(IssueReportStyle.ageText(createdAt: pin.createdAt, now: Date()))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(pin.isConfirmed ? IssueReportStyle.confirmedRed : .secondary)
                        }
                        Spacer()
                        Button("Resolved") { appState.resolveIssueReport(id: pin.id) }
                            .buttonStyle(.borderedProminent)
                            .tint(.green)
                            .accessibilityLabel("Mark \(pin.category.label) resolved")
                    }
                }
            }
            .navigationTitle("Reports")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - "Is this still valid?" prompt (root view, ≤ 50 m, once per report)

struct IssueReportPromptModifier: ViewModifier {
    @EnvironmentObject private var appState: AppState

    func body(content: Content) -> some View {
        content.alert(
            "Is this still valid?",
            isPresented: Binding(
                get: { appState.issueReportPrompt != nil },
                set: { presented in
                    if !presented, appState.issueReportPrompt != nil {
                        appState.answerIssueReportPrompt(yes: nil)
                    }
                }
            ),
            presenting: appState.issueReportPrompt
        ) { _ in
            Button("Yes") { appState.answerIssueReportPrompt(yes: true) }
            Button("No") { appState.answerIssueReportPrompt(yes: false) }
            Button("Not now", role: .cancel) { appState.answerIssueReportPrompt(yes: nil) }
        } message: { pin in
            Text("\(pin.category.label), reported near you \(IssueReportStyle.ageText(createdAt: pin.createdAt, now: Date()).lowercased()).")
        }
    }
}
