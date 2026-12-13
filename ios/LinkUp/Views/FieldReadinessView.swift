#if DEBUG
import SwiftUI
import UIKit

// FIELD-AUDIT (feat/field-permission-audit): the "Field readiness" panel for testers, next to the Developer screen.
//
// This screen exists for one field question, in this order:
//
//   1. Is anything required missing, and WHICH?        → the capability rows, live status + the same copy the
//                                                        banner uses (one model, so the two can never disagree).
//   2. Are the two UWB flags actually ON, and from where? → effective value AND provenance ("DEBUG default (key
//                                                        unset)" vs "set by hand").
//   3. Is own velocity real or a constant zero?        → the live line: current m/s AND whether motion samples
//                                                        are arriving. This single line would have ended this
//                                                        week's guessing in five seconds.
//
// Everything is DEBUG-only, like `DeveloperView`, so Release has neither the screen nor a route to it. It never
// changes a permission: the only actions are the same prompt/Settings route the banner offers.
struct FieldReadinessView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var monitor: FieldReadinessMonitor

    init(monitor: FieldReadinessMonitor) {
        self.monitor = monitor
    }

    var body: some View {
        Form {
            overallSection
            ownVelocitySection
            capabilitiesSection
            flagsSection
            refreshSection
        }
        .scrollContentBackground(.hidden)
        .background(LUColor.background.ignoresSafeArea())
        .navigationTitle(FieldReadinessCopy.panelTitle)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { monitor.refresh() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { monitor.refresh() }
        }
    }

    // MARK: Overall

    private var overallSection: some View {
        Section {
            HStack(spacing: 8) {
                Image(systemName: monitor.report.isReady ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(monitor.report.isReady ? LUColor.accent : LUColor.alert)
                Text(monitor.report.overallLabel)
                    .font(.headline)
                    .foregroundStyle(LUColor.textPrimary)
                Spacer()
                Text("\(monitor.observationCount) reads")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(LUColor.textSecondary)
            }
            Text(monitor.report.overallDetail)
                .font(.caption)
                .foregroundStyle(LUColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            Text("Overall")
        } footer: {
            Text(FieldReadinessCopy.panelFooter)
        }
        .accessibilityIdentifier("field.readinessOverall")
    }

    // MARK: Own velocity — the line that would have ended the guessing

    private var ownVelocitySection: some View {
        Section {
            // Stepped twice a second like Find itself, so "no samples" cannot be a stale screenshot: the m/s and
            // the arrival age both move while you watch. The motion answer comes from the last observation.
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                let readiness = OwnVelocityReadiness.evaluate(
                    motion: monitor.report.observation.motion,
                    input: appState.ownVelocityProbeInput
                )
                VStack(alignment: .leading, spacing: 4) {
                    Text(readiness.line)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(readiness.samplesArriving ? LUColor.textPrimary : LUColor.alert)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("field.ownVelocityLine")
                    HStack(spacing: 6) {
                        Label(
                            readiness.samplesArriving ? "samples arriving" : "NO samples",
                            systemImage: readiness.samplesArriving ? "waveform" : "waveform.slash"
                        )
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(readiness.samplesArriving ? LUColor.accent : LUColor.alert)
                        Text("·")
                            .foregroundStyle(LUColor.textSecondary)
                        Text(readiness.source?.rawValue.uppercased() ?? "no estimate")
                            .font(.caption2.monospaced())
                            .foregroundStyle(LUColor.textSecondary)
                        Spacer(minLength: 0)
                    }
                    Text(String(format: "%.2f m/s to the solver", readiness.speedMps))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(LUColor.textSecondary)
                }
            }
        } header: {
            Text("Own velocity (UWB direction input)")
        } footer: {
            Text("Without Motion & Fitness this reads 0.00 m/s with no samples: the estimator has no input and the range-rate solver has nothing to solve with. Standing still also reads 0.00 m/s, but samples keep arriving.")
        }
    }

    // MARK: Capabilities

    private var capabilitiesSection: some View {
        Section {
            ForEach(FieldCapability.allCases, id: \.self) { capability in
                capabilityRow(capability)
            }
        } header: {
            Text("Capabilities")
        } footer: {
            Text("\"Not asked\" can still show the system prompt. \"Denied\" can only be changed in Settings.")
        }
    }

    @ViewBuilder
    private func capabilityRow(_ capability: FieldCapability) -> some View {
        let observation = monitor.report.observation
        let problem = monitor.report.problem(for: capability)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: FieldReadinessPresentation.symbolName(for: capability))
                    .font(.caption)
                    .foregroundStyle(problem == nil ? LUColor.accent : LUColor.alert)
                    .accessibilityHidden(true)
                Text(capability.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(LUColor.textPrimary)
                Spacer(minLength: 0)
                Text(FieldReadinessCopy.statusLabel(for: capability, observation: observation))
                    .font(.caption.monospaced())
                    .foregroundStyle(problem == nil ? LUColor.accent : LUColor.alert)
                    .accessibilityIdentifier("field.status.\(capability.rawValue)")
            }
            if let problem {
                Text(problem.detail)
                    .font(.caption2)
                    .foregroundStyle(LUColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let actionTitle = problem.actionTitle {
                    Button {
                        FieldReadinessActionRouter.perform(
                            problem.action,
                            appState: appState,
                            monitor: monitor,
                            openURL: openURL
                        )
                    } label: {
                        Text(actionTitle)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(LUColor.accent)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("field.action.\(capability.rawValue)")
                }
                if let path = FieldSettingsRoute.manualPath(for: problem.capability) {
                    Text(path)
                        .font(.caption2.monospaced())
                        .foregroundStyle(LUColor.textSecondary)
                        .accessibilityIdentifier("field.path.\(capability.rawValue)")
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("field.row.\(capability.rawValue)")
    }

    // MARK: UWB flags

    private var flagsSection: some View {
        Section {
            ForEach(UWBFieldFlags.audits(isDebugBuild: UWBFieldFlags.isDebugBuild), id: \.key) { flag in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(flag.title)
                            .font(.subheadline)
                            .foregroundStyle(LUColor.textPrimary)
                        Spacer(minLength: 0)
                        Text(flag.summary)
                            .font(.caption.monospaced())
                            .foregroundStyle(flag.isEnabled ? LUColor.accent : LUColor.textSecondary)
                    }
                    Text(flag.key)
                        .font(.caption2.monospaced())
                        .foregroundStyle(LUColor.textSecondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("field.flag.\(flag.key)")
            }
        } header: {
            Text("UWB flags (effective)")
        } footer: {
            Text("The effective value is what the code uses now. \"DEBUG default (key unset)\" means no launch argument was passed and a field-test default supplied the value — Release does not have that default.")
        }
    }

    // MARK: Refresh

    private var refreshSection: some View {
        Section {
            Button {
                monitor.refresh()
            } label: {
                Label(FieldReadinessCopy.refreshTitle, systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity)
            }
            .accessibilityIdentifier(FieldReadinessCopy.refreshIdentifier)
        } footer: {
            Text("Re-observes every capability. Nothing is cached, so a permission granted in Settings shows up here immediately.")
        }
    }
}
#endif
