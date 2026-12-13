import SwiftUI
import UIKit

/// r6 (9ba33e47): sheet item for the friend card.
struct Radar6CardID: Identifiable, Equatable {
    let id: Data
}

/// Friend card: name, distance, "updated Xs ago", precision and a Find button.
struct Radar6FriendCard: View {
    @EnvironmentObject private var appState: AppState
    let friendId: Data
    let onFind: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let friend = appState.radar6Friends(now: context.date).first { $0.id == friendId }
            VStack(alignment: .leading, spacing: 10) {
                Text(friend?.name ?? "Friend")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(LUColor.textPrimary)
                    .accessibilityIdentifier("radar.card.name")
                if let friend {
                    Text(Radar6Wording.cardDistance(friend))
                        .font(.body.monospacedDigit())
                        .foregroundStyle(LUColor.textPrimary)
                        .accessibilityIdentifier("radar.card.distance")
                    Text(Radar6Wording.cardUpdated(friend))
                        .font(.caption)
                        .foregroundStyle(LUColor.textSecondary)
                    Text(Radar6Wording.cardPrecision(friend))
                        .font(.caption)
                        .foregroundStyle(LUColor.textSecondary)
                        .accessibilityIdentifier("radar.card.precision")
                    if !friend.sources.isEmpty {
                        // LOC-FUSE §4: which methods the fix came from, e.g. "GPS·NET·RSSI".
                        Text(Radar6Wording.cardSources(friend))
                            .font(.caption)
                            .foregroundStyle(LUColor.textSecondary)
                            .accessibilityIdentifier("radar.card.sources")
                    }
                    if friend.conflict {
                        // LOC-FUSE §3: the methods do not corroborate each other. The surviving fix is shown,
                        // honestly labelled as imprecise; the radar never shows two competing points.
                        Text(Radar6Wording.conflictHint)
                            .font(.caption)
                            .foregroundStyle(LUColor.textSecondary)
                            .accessibilityIdentifier("radar.card.conflict")
                    }
                } else {
                    Text(Radar6Wording.notNearby)
                        .font(.caption)
                        .foregroundStyle(LUColor.textSecondary)
                }
                Button(action: onFind) {
                    Label("Find", systemImage: "location.north.line.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .tint(LUColor.violet)
                .accessibilityIdentifier("radar.card.find")
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Full-screen Find mode: big arrow relative to the compass, distance, age, accuracy; when close, the warmth
/// LEVEL by distance (FIND-WARMTH d4b9c76f: Very hot ≤ 2 m … Cold > 50 m) with a small closer / farther arrow.
struct FindFriendView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            content(now: context.date)
        }
        .background(LUColor.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    @ViewBuilder
    private func content(now: Date) -> some View {
        let id = appState.findFriendId
        let friend = id.flatMap { fid in appState.radar6Friends(now: now).first { $0.id == fid } }
        VStack(spacing: 24) {
            HStack {
                Text(friend?.name ?? "Friend")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(LUColor.textPrimary)
                    .accessibilityIdentifier("find.name")
                Spacer()
                Button {
                    appState.stopFind()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title)
                        .foregroundStyle(LUColor.textSecondary)
                }
                .accessibilityLabel("Close Find")
                .accessibilityIdentifier("find.close")
            }
            Spacer()
            if let friend, let plot = friend.plot, plot.bearingKnown,
               !Radar6.usesWarmerColder(distanceM: plot.distanceM, haloM: plot.haloM) {
                // Arrow relative to the compass: smoothed GPS bearing (or UWB) minus my heading. Only when the
                // direction can be known (RADAR-PRECISION F2); otherwise warmth + "Turn 360°" below.
                Image(systemName: "location.north.fill")
                    .font(.system(size: 160, weight: .bold))
                    .foregroundStyle(LUColor.violet)
                    .rotationEffect(.degrees(RadarDirectionMath.relativeBearing(
                        targetBearingDegrees: plot.bearingDeg,
                        deviceHeadingDegrees: appState.headingDegrees
                    )))
                    .animation(.easeOut(duration: 0.3), value: plot.bearingDeg)
                    .accessibilityIdentifier("find.arrow")
                Text(plot.label)
                    .font(.system(size: 44, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(LUColor.textPrimary)
                    .accessibilityIdentifier("find.distance")
                if let level = appState.findWarmth?.level {
                    warmthTitle(level: level, trend: appState.findWarmth?.trend, size: 22)
                }
            } else if let friend {
                let level = appState.findWarmth?.level
                Image(systemName: Radar6Wording.levelSymbol(level))
                    .font(.system(size: 120, weight: .bold))
                    .foregroundStyle(Radar6Wording.levelColor(level))
                    .accessibilityIdentifier("find.level")
                warmthTitle(level: level, trend: appState.findWarmth?.trend, size: 36)
                Text(friend.plot?.label ?? Radar6.listLabel(rssiDistanceM: friend.rssiDistanceM))
                    .font(.title3.monospacedDigit())
                    .foregroundStyle(LUColor.textSecondary)
                    .accessibilityIdentifier("find.distance")
                if friend.plot?.bearingKnown == false {
                    Text(Radar6Wording.directionUnknownHint)
                        .font(.footnote)
                        .foregroundStyle(LUColor.textSecondary)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("find.directionUnknown")
                }
            } else {
                Text(Radar6Wording.notNearby)
                    .font(.title3)
                    .foregroundStyle(LUColor.textSecondary)
                    .accessibilityIdentifier("find.distance")
            }
            Spacer()
            // LOC-RSSI-EST C2: body attenuation into a direction — a bearing cone, never a lat/lon.
            findTurnSection(friend: friend)
            if let friend {
                VStack(spacing: 4) {
                    Text(Radar6Wording.cardUpdated(friend))
                    Text(Radar6Wording.cardPrecision(friend))
                    if !friend.sources.isEmpty {
                        Text(Radar6Wording.cardSources(friend))
                            .accessibilityIdentifier("find.sources")
                    }
                    // LOC-RSSI-EST C1: the passive walk aperture, shown when it is carrying the fix.
                    if let estimate = appState.findWalkEstimate {
                        Text(Radar6Wording.walkEstimate(estimate))
                            .accessibilityIdentifier("find.walk")
                    }
                }
                .font(.footnote)
                .foregroundStyle(LUColor.textSecondary)
            }
        }
        .padding(24)
        .onChange(of: appState.findWarmth?.level) { level in
            // One haptic per level change (never on the first level), stronger the hotter it gets.
            guard let level, appState.findWarmth?.changed == true else { return }
            UIImpactFeedbackGenerator(style: Radar6Wording.levelHaptic(level)).impactOccurred()
        }
    }

    /// Level title ("Hot") with the small secondary closer / farther arrow, which is never the main state.
    private func warmthTitle(level: FindWarmth.Level?, trend: FindWarmth.Trend?, size: CGFloat) -> some View {
        HStack(spacing: 10) {
            Text(Radar6Wording.levelTitle(level))
                .font(.system(size: size, weight: .bold, design: .rounded))
                .foregroundStyle(LUColor.textPrimary)
                .accessibilityIdentifier("find.levelTitle")
            if let trend {
                Image(systemName: Radar6Wording.trendArrow(trend))
                    .font(.system(size: size * 0.6, weight: .semibold))
                    .foregroundStyle(LUColor.textSecondary)
                    .accessibilityLabel(Radar6Wording.trendTitle(trend))
                    .accessibilityIdentifier("find.trend")
            }
        }
    }

    /// LOC-RSSI-EST C2 "Turn 360° to find the direction": start, progress, then the bearing cone.
    /// Pure finder-side (no data leaves the phone) and purely directional — the cone never becomes a position.
    @ViewBuilder
    private func findTurnSection(friend: Radar6Friend?) -> some View {
        VStack(spacing: 10) {
            if let bearing = appState.findTurnBearing {
                Text(Radar6Wording.turnBearingTitle(bearing))
                    .font(.caption)
                    .foregroundStyle(LUColor.textSecondary)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("find.turn.result")
                ZStack {
                    FindTurnConeShape(spreadDegrees: bearing.spreadDeg)
                        .fill(LUColor.violet.opacity(0.35))
                    FindTurnConeShape(spreadDegrees: bearing.spreadDeg)
                        .stroke(LUColor.violet.opacity(0.9), lineWidth: 1)
                }
                .frame(width: 160, height: 160)
                .rotationEffect(.degrees(RadarDirectionMath.relativeBearing(
                    targetBearingDegrees: bearing.bearingDeg,
                    deviceHeadingDegrees: appState.headingDegrees
                )))
                .accessibilityIdentifier("find.turn.cone")
                Button {
                    appState.cancelFindTurn()
                } label: {
                    Text(Radar6Wording.turnAgain)
                        .font(.caption.weight(.semibold))
                }
                .accessibilityIdentifier("find.turn.again")
            } else if appState.isFindingTurn {
                Text(Radar6Wording.turnProgress(appState.findTurnCoverageDeg))
                    .font(.caption)
                    .foregroundStyle(LUColor.textSecondary)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("find.turn.progress")
                ProgressView(value: min(1, appState.findTurnCoverageDeg / 330))
                    .tint(LUColor.violet)
                    .frame(maxWidth: 220)
                Button {
                    appState.cancelFindTurn()
                } label: {
                    Text("Cancel")
                        .font(.caption.weight(.semibold))
                }
                .accessibilityIdentifier("find.turn.cancel")
            } else if friend != nil {
                Button {
                    appState.startFindTurn()
                } label: {
                    Label(Radar6Wording.turnTitle, systemImage: "arrow.triangle.2.circlepath")
                        .font(.footnote.weight(.semibold))
                        .frame(maxWidth: 260)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.bordered)
                .tint(LUColor.violet)
                .accessibilityIdentifier("find.turn360")
            }
        }
    }
}

/// Half-disc pointing straight up (the cardioid peak of a body turn); the caller rotates it to the bearing.
private struct FindTurnConeShape: Shape {
    var spreadDegrees: Double

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        let halfSpread = max(10, min(170, spreadDegrees)) / 2
        var path = Path()
        path.move(to: center)
        path.addArc(
            center: center,
            radius: radius,
            startAngle: .degrees(-90 - halfSpread),
            endAngle: .degrees(-90 + halfSpread),
            clockwise: false
        )
        path.closeSubpath()
        return path
    }
}

/// RADAR-3 / r6 / LOC-FUSE user-facing text.
enum Radar6Wording {
    static let notNearby = "Not nearby right now"
    /// RADAR-PRECISION F2: no arrow when the direction cannot be known; the body turn is the indoor direction tool.
    static let directionUnknownHint = "Direction unknown here. Turn 360° to find it."

    static func cardDistance(_ f: Radar6Friend) -> String {
        if let p = f.plot { return p.label }
        return Radar6.listLabel(rssiDistanceM: f.rssiDistanceM)
    }

    static func cardUpdated(_ f: Radar6Friend) -> String {
        if f.uwb { return "Updated just now · Precise (UWB)" }
        guard let age = f.updatedAgeSec else { return "Bluetooth signal only" }
        let via = f.viaInternet ? " · via internet" : ""
        return "Updated \(age)s ago\(via)"
    }

    static func cardPrecision(_ f: Radar6Friend) -> String {
        guard let p = f.plot else { return "Precision: no direction (Bluetooth)" }
        if f.uwb { return "Precision: ±1 m" }
        return "Precision: ±\(Int(p.haloM.rounded())) m"
    }

    // MARK: FIND-WARMTH (d4b9c76f): level by distance, trend only as a secondary arrow

    static func levelTitle(_ level: FindWarmth.Level?) -> String {
        switch level {
        case .veryHot: return "Very hot"
        case .hot: return "Hot"
        case .warm: return "Warm"
        case .cool: return "Cool"
        case .cold: return "Cold"
        case nil: return "Searching…"
        }
    }

    static func levelSymbol(_ level: FindWarmth.Level?) -> String {
        switch level {
        case .veryHot: return "flame.fill"
        case .hot: return "flame"
        case .warm: return "sun.max.fill"
        case .cool: return "cloud.fill"
        case .cold: return "snowflake"
        case nil: return "dot.radiowaves.left.and.right"
        }
    }

    static func levelColor(_ level: FindWarmth.Level?) -> Color {
        switch level {
        case .veryHot: return .red
        case .hot: return .orange
        case .warm: return .yellow
        case .cool: return .teal
        case .cold: return .blue
        case nil: return LUColor.textSecondary
        }
    }

    static func levelHaptic(_ level: FindWarmth.Level) -> UIImpactFeedbackGenerator.FeedbackStyle {
        switch level {
        case .veryHot: return .heavy
        case .hot: return .medium
        case .warm: return .light
        case .cool, .cold: return .soft
        }
    }

    static func trendTitle(_ t: FindWarmth.Trend) -> String {
        t == .closer ? "Getting closer" : "Getting farther"
    }

    static func trendArrow(_ t: FindWarmth.Trend) -> String {
        t == .closer ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
    }

    // MARK: LOC-FUSE (docs/spec/LOC-FUSE.md) — which methods produced the fix

    /// Display name of one LOC-FUSE method: A `ble` = GPS, B `net` = NET, C `rssi` = RSSI; UWB is shown but
    /// never fused (it outranks the fusion at Find range).
    static func sourceName(_ source: String) -> String {
        if source == LocFuse.Method.ble { return "GPS" }
        if source == LocFuse.Method.net { return "NET" }
        if source == LocFuse.Method.rssi { return "RSSI" }
        if source == "uwb" { return "UWB" }
        return source.uppercased()
    }

    /// "Fix: GPS·NET·RSSI", in the reference's method order.
    static func cardSources(_ f: Radar6Friend) -> String {
        guard !f.sources.isEmpty else { return "" }
        return "Fix: " + f.sources.map(sourceName).joined(separator: "·")
    }

    /// LOC-FUSE §3: the methods do not corroborate each other — say so instead of pretending to be precise.
    static let conflictHint = "Imprecise location — the signals disagree"

    // MARK: LOC-RSSI-EST (docs/spec/LOC-RSSI-EST.md) — method C

    /// The passive walk aperture: finder-side RSSI + own track, never sent anywhere.
    static func walkEstimate(_ e: RssiEst.WalkEstimate) -> String {
        "RSSI estimate: ±\(Int(e.accuracyM.rounded())) m from a \(Int(e.apertureM.rounded())) m walk"
    }

    static let turnTitle = "Turn 360° to find the direction"
    static let turnAgain = "Turn again"

    static func turnProgress(_ coverageDeg: Double) -> String {
        let percent = Int(max(0, min(360, coverageDeg)) / 360 * 100)
        return "Keep turning with the phone at your chest — \(percent)% of the circle"
    }

    /// A cone, never a distance: the cardioid peak ± half the spread.
    static func turnBearingTitle(_ b: RssiEst.TurnBearing) -> String {
        "Direction ±\(Int((b.spreadDeg / 2).rounded()))° from the body turn"
    }
}
