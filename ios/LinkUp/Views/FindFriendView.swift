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

/// Full-screen Find mode for ONE friend (FIND-COMPASS a72003be): a big arrow relative to the phone heading only
/// when the bearing is known; otherwise "Direction unknown here"; nothing to point at → an honest empty state.
/// COMPASS tab (human lead 2026-12-13, "arrow + approximate remaining distance"): both the arrow and the
/// look_around states show the approximate distance ("~N m"); the FIND-WARMTH flame / "Very hot" level is no
/// longer drawn (FindWarmth still runs: its level-change haptic is kept).
struct FindFriendView: View {
    @EnvironmentObject private var appState: AppState
    /// Hides the screen while Find keeps running (back to the Compass dial, which reopens it). nil → no button.
    var onMinimize: (() -> Void)? = nil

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
        // PIN-1: a friend with a fresh pin is found by `pinGuidance` (static pin, live me); otherwise unchanged.
        let pinFind = appState.findPinGuidance(now: now, liveFriendVisible: friend != nil)
        let name = friend?.name
            ?? id.flatMap { fid in appState.pairedFriends.first { $0.id == fid } }
                .map { $0.displayName.isEmpty ? "Friend" : $0.displayName }
            ?? "Friend"
        VStack(spacing: 24) {
            HStack {
                if let onMinimize {
                    Button {
                        onMinimize()
                    } label: {
                        Image(systemName: "chevron.down.circle.fill")
                            .font(.title)
                            .foregroundStyle(LUColor.textSecondary)
                    }
                    .accessibilityLabel("Back to Compass")
                    .accessibilityIdentifier("find.minimize")
                }
                Text(name)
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
            if let pinFind {
                pinSection(pinFind, now: now)
            } else {
                compassSection(friend: friend)
            }
            Spacer()
            if pinFind == nil {
                // LOC-RSSI-EST C2: body attenuation into a direction — a bearing cone, never a lat/lon.
                findTurnSection(friend: friend)
            }
            if let friend {
                VStack(spacing: 4) {
                    Text(Radar6Wording.cardUpdated(friend))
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

    /// PIN-1 §5: arrow → `bearingDeg − true heading` + "<dist> away"; arrived → "You're there (~N m)", no arrow;
    /// expired / no own fix → their label, no arrow. The pin's age and venue stay visible underneath.
    @ViewBuilder
    private func pinSection(_ pinFind: (pin: PinLink.Pin, guidance: PinLink.Guidance), now: Date) -> some View {
        let screen = PinFindScreen.make(pinFind.guidance, headingDeg: appState.headingDegrees,
                                        headingAccuracyDeg: appState.findCompassHeadingAccuracyDeg)
        switch screen {
        case .arrow(let angle, let label):
            Image(systemName: "location.north.fill")
                .font(.system(size: 160, weight: .bold))
                .foregroundStyle(LUColor.violet)
                .rotationEffect(.degrees(angle))
                .animation(.easeOut(duration: 0.3), value: angle)
                .accessibilityLabel(Radar6Wording.arrowAccessibility(angle))
                .accessibilityIdentifier("find.arrow")
            distanceText(label)
        case .noDirection(let label):
            Text(Radar6Wording.findDirectionUnknown)
                .font(.system(size: 30, weight: .bold, design: .rounded))
                .foregroundStyle(LUColor.textPrimary)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("find.lookAround")
            distanceText(label)
        case .arrived(let label):
            Image(systemName: "mappin.circle.fill")
                .font(.system(size: 120, weight: .semibold))
                .foregroundStyle(LUColor.violet)
                .accessibilityHidden(true)
            Text(label)
                .font(.system(size: 34, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(LUColor.textPrimary)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("find.pin.arrived")
        case .unavailable(let label):
            Image(systemName: "mappin.slash")
                .font(.system(size: 90, weight: .semibold))
                .foregroundStyle(LUColor.textTertiary)
                .accessibilityHidden(true)
            Text(label)
                .font(.title3)
                .foregroundStyle(LUColor.textSecondary)
                .accessibilityIdentifier("find.pin.unavailable")
        }
        Text("Pin · " + PinWording.cardDetail(pin: pinFind.pin, now: now.timeIntervalSince1970))
            .font(.footnote.monospacedDigit())
            .foregroundStyle(LUColor.textSecondary)
            .accessibilityIdentifier("find.pin.detail")
    }

    /// FIND-COMPASS (a72003be, docs/spec/FIND-COMPASS.md) for a friend without a pin: unchanged behaviour.
    @ViewBuilder
    private func compassSection(friend: Radar6Friend?) -> some View {
        // The mode comes from `FindCompass.step`, stepped once per radar tick. Arrow only when the bearing is
        // known; otherwise "Direction unknown here".
        let compass = appState.findCompass
        let distance = Radar6Wording.findDistance(friend)
        // The arrow needs mode == .arrow AND a usable live heading; otherwise the look_around branch (REQ-1).
        switch FindCompass.screen(compass, hasFriend: friend != nil, headingDeg: appState.headingDegrees,
                                  headingAccuracyDeg: appState.findCompassHeadingAccuracyDeg) {
        case .arrow(let angle):
            // Clockwise from the top = the phone's facing direction (0 = the friend is straight ahead).
            Image(systemName: "location.north.fill")
                .font(.system(size: 160, weight: .bold))
                .foregroundStyle(LUColor.violet)
                .rotationEffect(.degrees(angle))
                .animation(.easeOut(duration: 0.3), value: angle)
                .accessibilityLabel(Radar6Wording.arrowAccessibility(angle))
                .accessibilityIdentifier("find.arrow")
            distanceText(distance ?? compass?.label)
            precisionText(compass?.precisionM, uwb: friend?.uwb == true)
        case .lookAround:
            // No arrow, no flame: the honest "no direction" text and the approximate distance.
            Text(Radar6Wording.findDirectionUnknown)
                .font(.system(size: 30, weight: .bold, design: .rounded))
                .foregroundStyle(LUColor.textPrimary)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("find.lookAround")
            distanceText(distance ?? compass?.label)
            precisionText(compass?.precisionM, uwb: friend?.uwb == true)
        case .noData:
            Image(systemName: "location.slash")
                .font(.system(size: 90, weight: .semibold))
                .foregroundStyle(LUColor.textTertiary)
                .accessibilityHidden(true)
            Text(compass?.label ?? Radar6Wording.notNearby)
                .font(.title3)
                .foregroundStyle(LUColor.textSecondary)
                .accessibilityIdentifier("find.distance")
            Text(Radar6Wording.noDataHint)
                .font(.footnote)
                .foregroundStyle(LUColor.textSecondary)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("find.noData")
        }
    }

    /// The approximate remaining distance, big ("~18 m" / "close by").
    @ViewBuilder
    private func distanceText(_ text: String?) -> some View {
        if let text, !text.isEmpty {
            Text(text)
                .font(.system(size: 44, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(LUColor.textPrimary)
                .accessibilityIdentifier("find.distance")
        }
    }

    /// FIND-COMPASS `precisionM` (the halo u the label refuses to print as a distance, F3); nothing for a list row.
    @ViewBuilder
    private func precisionText(_ precisionM: Double?, uwb: Bool) -> some View {
        if let text = Radar6Wording.findPrecision(precisionM, uwb: uwb) {
            Text(text)
                .font(.footnote.monospacedDigit())
                .foregroundStyle(LUColor.textSecondary)
                .accessibilityIdentifier("find.precision")
        }
    }

    /// Level title ("Hot") with the small secondary closer / farther arrow, which is never the main state.
    /// Not drawn since the COMPASS tab decision (2026-12-13); kept for FIND-WARMTH.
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

    // MARK: FIND-COMPASS (a72003be)

    /// The honest "no direction" state: the arrow is never invented (docs/spec/FIND-COMPASS.md §1).
    static let lookAround = "Look around"
    /// COMPASS tab (2026-12-13): the look_around title on the Find screen and the Compass dial.
    static let findDirectionUnknown = "Direction unknown here"

    /// COMPASS tab "approximate remaining distance": the r6 plot label with "~" on a plain number ("18 m" →
    /// "~18 m"; "~18 m" and "close by" unchanged, F3: the halo is never printed as a distance); a Bluetooth-only
    /// row gives its RSSI estimate ("~8 m" / "close by"); nil when nothing is known.
    static func findDistance(_ f: Radar6Friend?) -> String? {
        guard let f else { return nil }
        if let p = f.plot {
            return p.precision == .precise && !p.label.hasPrefix("~") ? "~" + p.label : p.label
        }
        guard let d = f.rssiDistanceM, d.isFinite else { return nil }
        return Radar6.rssiLabel(max(0, d)).label
    }
    static let noDataHint = "No distance or direction yet. Keep LinkUp open — Find updates as soon as your friend is in range."

    /// `precisionM` → "Precision: ±8 m"; nil (list row / no plot) → no line. UWB has no halo: ±1 m as on the card.
    static func findPrecision(_ precisionM: Double?, uwb: Bool) -> String? {
        guard let p = precisionM, p.isFinite else { return nil }
        if uwb { return "Precision: ±1 m" }
        return "Precision: ±\(Int(p.rounded())) m"
    }

    /// VoiceOver for the arrow: clock-face style ("ahead", "to your right", …).
    static func arrowAccessibility(_ deg: Double) -> String {
        let d = RadarDirectionMath.normalizeDegrees(deg)
        switch d {
        case ..<22.5, 337.5...: return "Straight ahead"
        case ..<67.5: return "Ahead, to your right"
        case ..<112.5: return "To your right"
        case ..<157.5: return "Behind you, to your right"
        case ..<202.5: return "Behind you"
        case ..<247.5: return "Behind you, to your left"
        case ..<292.5: return "To your left"
        default: return "Ahead, to your left"
        }
    }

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
