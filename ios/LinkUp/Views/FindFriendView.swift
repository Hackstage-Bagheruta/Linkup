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
    @State private var pinRequestedAt: Date? = nil

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            content(now: context.date)
        }
        .background(LUColor.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onChange(of: appState.findFriendId) { _ in
            pinRequestedAt = nil
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            // FIND-COMPASS-TAB-STARTFIND (bus 10124): the Find surface itself asks for the session too — this is the
            // surface a user returns to from the Compass dial, and the one a refused-or-dead NI session would leave
            // with a distance, a guidance line and no radio. `ensureFindRanging` is rate-bounded, so this cannot
            // hammer the gate on every appearance.
            appState.ensureFindRanging()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    @ViewBuilder
    private func content(now: Date) -> some View {
        let id = appState.findFriendId
        let friend = id.flatMap { fid in appState.radar6Friends(now: now).first { $0.id == fid } }
        let pairedFriend = id.flatMap { fid in appState.pairedFriends.first { $0.id == fid } }
        // Direct GPS-to-Pin compass arrow; close-range Bluetooth activates ONLY once within 15 m.
        let pinFind = appState.findDirectPinNav(now: now, liveFriendVisible: friend != nil)
        let name = friend?.name
            ?? pairedFriend.map { $0.displayName.isEmpty ? "Friend" : $0.displayName }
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
                            // FIND-X-BUTTON-HANG (task aeb2124f): the glyph is 28 pt, so a bare symbol Button is
                            // tappable only across those 28 pt. 44 pt frame + explicit hit shape = the platform
                            // minimum, in a corner of a fullScreenCover where a miss reads as a dead button.
                            .frame(minWidth: FindChromeMetrics.minTapTarget,
                                   minHeight: FindChromeMetrics.minTapTarget)
                            .contentShape(Rectangle())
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
                        // FIND-X-BUTTON-HANG (task aeb2124f): same rule as the chevron. This is the reported
                        // "does nothing" control: at 28 pt the target was below the 44 pt minimum, so a tap that
                        // visibly landed on the glyph could miss it entirely, intermittently.
                        .frame(minWidth: FindChromeMetrics.minTapTarget,
                               minHeight: FindChromeMetrics.minTapTarget)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Close Find")
                .accessibilityIdentifier("find.close")
            }
            // FIELD-AUDIT (feat/field-permission-audit): the same compact row as Radar. Find is where a missing
            // Motion & Fitness grant turns into a useless arrow, so the row that names it belongs here too —
            // inline in the stack, so the arrow and the distance keep rendering.
            FieldReadinessBannerView()
            Spacer()
            if let pinFind {
                pinSection(pinFind, friend: friend, pairedFriend: pairedFriend, now: now)
            } else if liveArrowShown(friend: friend) {
                // #9044 / rares REQ: no pin, but the live GPS bearing is known (F2 + wedge <= 25°) — show the same
                // arrow + ±sigma wedge the Compass dial shows, so dial and Find never disagree.
                compassSection(friend: friend)
                if let pairedFriend {
                    requestPinButton(for: pairedFriend, label: PinWording.requestLocation, now: now)
                }
            } else {
                noPinSection(name: name, friend: friend, pairedFriend: pairedFriend, now: now)
            }
            // UWB-GUIDED-TURN (defects 2 + 3): one line, driven by the turn the phone OBSERVED, and gone the moment
            // a bearing is on screen. This replaces the one-shot "turn a corner (about 90 degrees) and stop" sentence.
            if pinFind == nil, let guidance = appState.findGuidedPrompt(friend: friend, now: now) {
                Label(guidance, systemImage: "arrow.turn.up.right")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(LUColor.textPrimary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                    .accessibilityIdentifier("find.guidedPrompt")
            }
            Spacer()
            if let pinFind, pinFind.nav.bleCloseRange, let friend {
                // Close-range Bluetooth handoff (<= 15 m): show BLE turn helper + live BLE telemetry ONLY when close.
                findTurnSection(friend: friend)
                VStack(spacing: 4) {
                    Text(Radar6Wording.cardUpdated(friend))
                    if !friend.sources.isEmpty {
                        Text(Radar6Wording.cardSources(friend))
                            .accessibilityIdentifier("find.sources")
                    }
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

    /// Direct GPS-to-Pin compass arrow: points from own `(lat, lon)` to friend's static `(lat, lon)`.
    /// Bluetooth proximity detection activates ONLY once within `DirectPinNav.closeBleRadiusM` (15 m).
    @ViewBuilder
    private func pinSection(
        _ pinFind: (pin: PinLink.Pin, nav: DirectPinNav),
        friend: Radar6Friend?,
        pairedFriend: PairedFriend?,
        now: Date
    ) -> some View {
        switch pinFind.nav.screen {
        case .arrow(let angle, let label):
            Image(systemName: "location.north.fill")
                .font(.system(size: 160, weight: .bold))
                .foregroundStyle(LUColor.violet)
                // FIND-COMPASS-WRAP-UI (cf58ecdf): shortest arc, so a bearing crossing north moves 2 degrees
                // instead of spinning 358. Never `.rotationEffect(.degrees(angle))` on a wrapped angle.
                .shortestArcRotation(angle, animation: .easeOut(duration: 0.25))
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
                .foregroundStyle(LUColor.accent)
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

        if pinFind.nav.bleCloseRange {
            bleCloseRangeBadge(friend: friend)
        }

        VStack(spacing: 4) {
            Text("Pin · \(pinFind.pin.lat), \(pinFind.pin.lon)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(LUColor.textSecondary)
                .accessibilityIdentifier("find.pin.coords")
            Text(PinWording.cardDetail(pin: pinFind.pin, now: now.timeIntervalSince1970))
                .font(.footnote.monospacedDigit())
                .foregroundStyle(LUColor.textSecondary)
                .accessibilityIdentifier("find.pin.detail")
        }

        if let pairedFriend {
            requestPinButton(for: pairedFriend, label: "Request updated location", now: now)
                .controlSize(.small)
        }
    }

    @ViewBuilder
    private func bleCloseRangeBadge(friend: Radar6Friend?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .foregroundStyle(friend != nil ? LUColor.accent : LUColor.violet)
            if let friend {
                Text("Bluetooth signal · \(Radar6Wording.cardDistance(friend))")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(LUColor.accent)
            } else {
                Text("Close by — scanning Bluetooth nearby…")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(LUColor.textPrimary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(
            (friend != nil ? LUColor.accent : LUColor.violet).opacity(0.14),
            in: Capsule()
        )
        .accessibilityIdentifier(friend != nil ? "find.ble.closeRange" : "find.ble.scanning")
    }

    /// Friend has not shared a static pin yet: let the user request coordinates in one tap,
    /// while showing close-range Bluetooth presence if already detected nearby.
    @ViewBuilder
    private func noPinSection(name: String, friend: Radar6Friend?, pairedFriend: PairedFriend?, now: Date) -> some View {
        Image(systemName: friend != nil ? "dot.radiowaves.left.and.right" : "location.magnifyingglass")
            .font(.system(size: 84, weight: .semibold))
            .foregroundStyle(friend != nil ? LUColor.accent : LUColor.violet)
            .accessibilityHidden(true)

        if let friend {
            Text("Bluetooth nearby")
                .font(.system(size: 32, weight: .bold, design: .rounded))
                .foregroundStyle(LUColor.textPrimary)
                .accessibilityIdentifier("find.ble.nearby")
            // FIND-DISTANCE-TRUTH: the measured number first when a UWB fix exists, then the #9044 band copy
            // ("nearby" / "distance uncertain"), never "close by" for a GPS error bar.
            if let uwb = appState.findUWBDistanceText {
                distanceText(uwb)
            } else {
                measuredDistanceText(appState.findCompass?.measuredText)
                distanceText(appState.findCompass?.distanceText ?? Radar6Wording.findDistance(friend)
                    ?? Radar6Wording.cardDistance(friend))
            }
            #if DEBUG
            measuredDebugLine(appState.findCompass)
            #endif
            Text("Request \(name)'s location pin to get a compass arrow.")
                .font(.footnote)
                .foregroundStyle(LUColor.textSecondary)
                .multilineTextAlignment(.center)
        } else {
            Text("No location pin yet")
                .font(.system(size: 28, weight: .bold, design: .rounded))
                .foregroundStyle(LUColor.textPrimary)
                .accessibilityIdentifier("find.noPin")
            Text("Ask \(name) to share their coordinates to point your compass toward them.")
                .font(.footnote)
                .foregroundStyle(LUColor.textSecondary)
                .multilineTextAlignment(.center)
        }

        if let pairedFriend {
            requestPinButton(for: pairedFriend, label: PinWording.requestLocation, now: now)
                .controlSize(.large)
        }
    }

    @ViewBuilder
    private func requestPinButton(for friend: PairedFriend, label: String, now: Date) -> some View {
        // FIND-X-BUTTON-HANG (task aeb2124f): this used to be `.disabled(true)` for 10 s with a label that only
        // changed on the same 0.5 s tick the whole screen redraws on — the second half of "some buttons do not work
        // sometimes". The countdown now comes from the pure `FindPinCooldown`, so a disabled button always says how
        // long it is disabled for, and `isEnabled` is the same arithmetic the label uses.
        let remaining = FindPinCooldown.remaining(lastRequestedAt: pinRequestedAt, now: now)
        let recentlyRequested = !FindPinCooldown.isEnabled(lastRequestedAt: pinRequestedAt, now: now)
        Button {
            if appState.sendPinRequest(to: friend) {
                pinRequestedAt = now
            }
        } label: {
            Label(
                recentlyRequested ? FindPinCooldown.label(remaining: remaining, readyLabel: label) : label,
                systemImage: recentlyRequested ? "checkmark.circle.fill" : "location.magnifyingglass"
            )
            .font(.subheadline.weight(.semibold))
        }
        .buttonStyle(.borderedProminent)
        .tint(recentlyRequested ? LUColor.accent : LUColor.violet)
        .disabled(recentlyRequested)
        .accessibilityIdentifier("find.requestLocation")
    }

    /// True when the live FIND-COMPASS tick would draw an arrow right now (same rule as the Compass dial).
    private func liveArrowShown(friend: Radar6Friend?) -> Bool {
        guard friend != nil else { return false }
        if case .arrow = FindCompass.screen(appState.findCompass, hasFriend: true, headingDeg: appState.headingDegrees,
                                            headingAccuracyDeg: appState.findCompassHeadingAccuracyDeg) {
            return true
        }
        return false
    }

    /// FIND-COMPASS (a72003be, docs/spec/FIND-COMPASS.md) for a friend without a pin: shown only while the live
    /// bearing is known (`liveArrowShown`); otherwise `noPinSection`.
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
            ZStack {
                // #9044: the ±sigma wedge behind the needle — the direction is somewhere inside it, not a line.
                if let w = compass?.wedgeDeg, w > 0 {
                    FindWedge(halfAngleDeg: w)
                        .fill(LUColor.violet.opacity(0.18))
                        .frame(width: 240, height: 240)
                        // FIND-COMPASS-WRAP-UI (cf58ecdf): the wedge turns with the needle, and the needle's
                        // relative bearing is wrapped into [0,360), so both must take the shorter arc.
                        .shortestArcRotation(angle)
                        .accessibilityHidden(true)
                }
                Image(systemName: "location.north.fill")
                    .font(.system(size: 160, weight: .bold))
                    .foregroundStyle(LUColor.violet)
                    .shortestArcRotation(angle)
                    .accessibilityLabel(Radar6Wording.arrowAccessibility(angle))
                    .accessibilityIdentifier("find.arrow")
            }
            // FIND-UWB-DISTANCE: a live UWB range is the one number shown; the bands only without one.
            if let uwb = appState.findUWBDistanceText {
                distanceText(uwb)
            } else {
                measuredDistanceText(compass?.measuredText)
                distanceText(compass?.distanceText ?? distance ?? compass?.label)
            }
            #if DEBUG
            measuredDebugLine(compass)
            #endif
        case .lookAround:
            // No arrow, no flame: the honest "no direction" text and the approximate distance.
            Text(Radar6Wording.findDirectionUnknown)
                .font(.system(size: 30, weight: .bold, design: .rounded))
                .foregroundStyle(LUColor.textPrimary)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("find.lookAround")
            // FIND-UWB-DISTANCE: a live UWB range is the one number shown; the bands only without one.
            if let uwb = appState.findUWBDistanceText {
                distanceText(uwb)
            } else {
                measuredDistanceText(compass?.measuredText)
                distanceText(compass?.distanceText ?? distance ?? compass?.label)
            }
            #if DEBUG
            measuredDebugLine(compass)
            #endif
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

    /// FIND-DISTANCE-TRUTH (task 727cf0a4): the **measured** UWB distance as the lead ruled it — metres, one
    /// decimal, no sigma (`UWBFindDistance.copy`): `~2.3 m`, or `~2.3 m · 6 s old` when the last NI sample is stale.
    ///
    /// The band wording (`distanceText`) is shown as well; this is the number next to it, which is what Find never
    /// had: before this a perfectly good 2.34 m range was rendered as the word "nearby".
    @ViewBuilder
    private func measuredDistanceText(_ text: String?) -> some View {
        if let text {
            Text(text)
                .font(.system(size: 34, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(LUColor.textPrimary)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("find.measuredDistance")
        }
    }

    #if DEBUG
    /// DEBUG-only diagnostics for the same fix: the numbers that belong in a bug report and must never be user copy
    /// (the halo, the wedge half-angle and the raw measured copy including its age). No coordinates, no token.
    ///
    /// The sigma stays here, per the human lead: users do not care about it, the wedge math that decides whether an
    /// arrow may be drawn does.
    ///
    /// FIND-DIRECTION-UI-TRUTH (task b38e79f6) adds ONE thing, and it is the question the 15 Pro field report could
    /// not answer from the screen: *which* arrow this is — `measured` (Nearby Interaction's own direction, and this
    /// phone reports `direction=false`, so it never is) or `solved` (our own range-rate solver, held by
    /// `BearingLatch`) — and **how old the angle is**. A frozen arrow and a live one look identical without it.
    @ViewBuilder
    private func measuredDebugLine(_ compass: FindCompass.Output?) -> some View {
        if let compass, compass.measuredText != nil {
            let halo = compass.precisionM.map { String(format: "%.2f m", $0) } ?? "nil"
            let wedge = compass.wedgeDeg.map { String(format: "%.1f°", $0) } ?? "nil"
            let arrow = FindArrowTruth.arrowText(held: compass.mode == .arrow,
                                                 origin: appState.debugFindArrowOrigin,
                                                 ageSeconds: appState.debugFindArrowAgeSec)
            Text("uwb measured \(compass.measuredText ?? "nil") · halo \(halo) · wedge \(wedge) · angle \(arrow)")
                .font(.caption2.monospaced())
                .foregroundStyle(LUColor.textTertiary)
                .accessibilityIdentifier("find.measuredDebug")
        }
    }
    #endif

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
                // FIND-COMPASS-WRAP-UI (cf58ecdf): same rule for the turn cone — relativeBearing is wrapped into
                // [0,360), so the cone must not swing the long way when the heading crosses north.
                .shortestArcRotation(RadarDirectionMath.relativeBearing(
                    targetBearingDegrees: bearing.bearingDeg,
                    deviceHeadingDegrees: appState.headingDegrees
                ))
                .accessibilityIdentifier("find.turn.cone")
                Button {
                    appState.cancelFindTurn()
                } label: {
                    Text(Radar6Wording.turnAgain)
                        .font(.caption.weight(.semibold))
                        // FIND-X-BUTTON-HANG (task aeb2124f): a `.caption` text button is ~22 pt tall, i.e. half the
                        // minimum target. Same defect class as the X: the control is visible, the tap region is not.
                        .padding(.vertical, 11)
                        .padding(.horizontal, 8)
                        .frame(minHeight: FindChromeMetrics.minTapTarget)
                        .contentShape(Rectangle())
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
                        // FIND-X-BUTTON-HANG (task aeb2124f): identical to "Turn again" above — this is the button
                        // that reads as "cancel did nothing" when the tap misses, because the turn-start prompt it
                        // falls back to is already on screen.
                        .padding(.vertical, 11)
                        .padding(.horizontal, 8)
                        .frame(minHeight: FindChromeMetrics.minTapTarget)
                        .contentShape(Rectangle())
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

/// #9044 ±sigma wedge: a pie sector centred on "up", `halfAngleDeg` each side (rotated with the needle).
struct FindWedge: Shape {
    var halfAngleDeg: Double
    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let r = min(rect.width, rect.height) / 2
        var p = Path()
        p.move(to: c)
        p.addArc(center: c, radius: r, startAngle: .degrees(-90 - halfAngleDeg), endAngle: .degrees(-90 + halfAngleDeg),
                 clockwise: false)
        p.closeSubpath()
        return p
    }
}
