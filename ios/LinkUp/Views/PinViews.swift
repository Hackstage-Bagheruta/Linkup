import SwiftUI

/// PIN-1 user-facing text (docs/spec/PIN-1.md). English, like the rest of the release wording.
enum PinWording {
    static let sendLocation = "Send location"
    static let requestLocation = "Request location"
    static let pinTitle = "Location pin"
    static let requestTitle = "Location request"
    static let declinedTitle = "Declined"
    static let accept = "Accept"
    static let decline = "Decline"
    static let find = "Find"
    static let expired = PinLink.Labels.expired
    static let waitingForLocation = PinLink.Labels.noFix
    static let ownRequest = "You asked for their location"

    /// Why "Send location" / Accept is disabled (§2.2 refusal → a hint, never a placeholder pin).
    static func blockerHint(_ reason: PinLink.FormatError) -> String {
        switch reason {
        case .outOfBounds: return "Location pins work only inside a festival venue"
        case .accuracyTooPoor: return "Your location is too imprecise to share"
        case .invalidCoordinate, .invalidAccuracy, .invalidTime, .staleFix, .futureFix: return waitingForLocation
        }
    }

    /// Friend list line on the Compass tab: "Pin · 240 m away · 2 min ago" (no distance without my own fix).
    static func friendListLine(guidance: PinLink.Guidance, pin: PinLink.Pin, now: Double) -> String {
        var parts = ["Pin"]
        if guidance.state == .arrow || guidance.state == .arrived { parts.append(guidance.label) }
        parts.append(PinLink.ageText(t: pin.t, now: now))
        return parts.joined(separator: " · ")
    }

    /// "Nibiru · 2 min ago" under the pin card title.
    static func cardDetail(pin: PinLink.Pin, now: Double) -> String {
        let venue = pin.venueId.flatMap { VenueBounds.box(for: $0, in: PinLink.venueBoxes)?.name }
        return [venue, PinLink.ageText(t: pin.t, now: now)].compactMap { $0 }.joined(separator: " · ")
    }
}

/// What the Find screen and the Compass dial draw for a friend WITH a pin: `pinGuidance` plus the live heading.
/// The arrow is `bearingDeg − true heading`, and only with a usable compass (FIND-COMPASS F2 rule): never invented.
enum PinFindScreen: Equatable {
    /// Clockwise from the top of the phone, [0, 360); `label` = "240 m away".
    case arrow(deg: Double, label: String)
    /// Bearing known but the compass is unusable right now: distance only.
    case noDirection(label: String)
    /// "You're there (~8 m)", no arrow.
    case arrived(label: String)
    /// expired / not valid yet / no own fix: the guidance label, no arrow.
    case unavailable(label: String)

    static func make(_ g: PinLink.Guidance, headingDeg: Double?, headingAccuracyDeg: Double?) -> PinFindScreen {
        switch g.state {
        case .arrow:
            guard let bearing = g.bearingDeg, let heading = headingDeg,
                  FindCompass.headingUsable(heading, headingAccuracyDeg) else {
                return .noDirection(label: g.label)
            }
            return .arrow(deg: RadarDirectionMath.normalizeDegrees(bearing - heading), label: g.label)
        case .arrived:
            return .arrived(label: g.label)
        case .expired, .noFix:
            return .unavailable(label: g.label)
        }
    }
}

/// Direct GPS-to-Pin compass navigation (human-lead 2026-12-13):
/// Computes bearing & approximate distance directly from own `(ownLat, ownLon)` to the friend's static
/// `(pin.latitude, pin.longitude)` without hiding the arrow on indoor GPS accuracy or F2 gates.
/// Close-range Bluetooth proximity (`bleCloseRange`) activates ONLY once within `closeBleRadiusM` (15 m).
struct DirectPinNav: Equatable {
    static let closeBleRadiusM: Double = PinLink.bleHandoffM
    static let arrivedRadiusM: Double = PinLink.arrivedM

    let screen: PinFindScreen
    let distanceM: Double?
    /// True ONLY when within `closeBleRadiusM` of the friend's static pin.
    let bleCloseRange: Bool

    static func make(
        ownLat: Double?,
        ownLon: Double?,
        pin: PinLink.Pin?,
        headingDeg: Double?,
        now: Double
    ) -> DirectPinNav {
        let st: PinLink.Status = pin.map { PinLink.status(t: $0.t, now: now) } ?? .expired
        guard let pin, st == .fresh, now.isFinite else {
            let label = st == .future ? PinLink.Labels.future : PinLink.Labels.expired
            return DirectPinNav(screen: .unavailable(label: label), distanceM: nil, bleCloseRange: false)
        }
        guard let lat = ownLat, let lon = ownLon, lat.isFinite, lon.isFinite else {
            return DirectPinNav(screen: .unavailable(label: PinLink.Labels.noFix), distanceM: nil, bleCloseRange: false)
        }
        let d = RadarDirectionMath.haversineDistanceMeters(
            lat1: lat, lon1: lon, lat2: pin.latitude, lon2: pin.longitude
        )
        let rounded = PinLink.roundDistanceM(d)
        let close = d <= closeBleRadiusM
        if d <= arrivedRadiusM {
            return DirectPinNav(
                screen: .arrived(label: "You're right here (~\(PinLink.formatDistance(rounded)))"),
                distanceM: rounded,
                bleCloseRange: true
            )
        }
        let bearing = RadarDirectionMath.initialBearingDegrees(
            lat1: lat, lon1: lon, lat2: pin.latitude, lon2: pin.longitude
        )
        let distLabel = "~\(PinLink.formatDistance(rounded)) away"
        guard let heading = headingDeg, heading.isFinite else {
            return DirectPinNav(screen: .noDirection(label: distLabel), distanceM: rounded, bleCloseRange: close)
        }
        let angle = RadarDirectionMath.normalizeDegrees(bearing - heading)
        return DirectPinNav(screen: .arrow(deg: angle, label: distLabel), distanceM: rounded, bleCloseRange: close)
    }
}

extension CompassDialModel {
    /// The dial while Finding a friend who has a pin: same gating as the Find screen's pin branch.
    static func make(findFriendName name: String, pinScreen: PinFindScreen) -> CompassDialModel {
        switch pinScreen {
        case .arrow(let deg, let label):
            return CompassDialModel(arrowDeg: deg, friendName: name, caption: label)
        case .noDirection(let label):
            return CompassDialModel(arrowDeg: nil, friendName: name,
                                    caption: "\(Radar6Wording.findDirectionUnknown) · \(label)")
        case .arrived(let label), .unavailable(let label):
            return CompassDialModel(arrowDeg: nil, friendName: name, caption: label)
        }
    }

    /// Direct GPS-to-Pin dial model, appending Bluetooth proximity only once within close range.
    static func make(findFriendName name: String, directPin nav: DirectPinNav, bleNearby: Bool) -> CompassDialModel {
        var model = make(findFriendName: name, pinScreen: nav.screen)
        if nav.bleCloseRange && bleNearby {
            model.caption = model.caption.isEmpty ? "Bluetooth nearby" : "\(model.caption) · Bluetooth nearby"
        }
        return model
    }
}

/// A PIN-1 message in the chat: pin card, request card (Accept / Decline) or decline card. The sentence is shown
/// as plain verbatim text (never linkified), so a link typed into it can never become a second card.
/// Never auto-replies: Accept and Decline are user taps.
struct PinMessageCard: View {
    @EnvironmentObject private var appState: AppState
    let message: ChatMessage
    let parsed: PinLink.Parsed
    let friend: PairedFriend

    var body: some View {
        // Re-evaluated as time passes: a fresh card turns expired without a new message.
        TimelineView(.periodic(from: .now, by: 5)) { context in
            content(now: context.date)
        }
    }

    @ViewBuilder
    private func content(now: Date) -> some View {
        let t = now.timeIntervalSince1970
        switch parsed.kind {
        case .pin:
            if let pin = parsed.pin, PinLink.status(t: pin.t, now: t) != .future {
                pinCard(pin, expired: PinLink.status(t: pin.t, now: t) == .expired, now: t)
            } else {
                // A pin from beyond the clock skew is shown as the plain text (§4.3), no Find.
                Text(verbatim: message.text).font(.body)
            }
        case .request:
            requestCard(now: now)
        case .decline:
            VStack(alignment: .leading, spacing: 6) {
                header(icon: "location.slash", title: PinWording.declinedTitle, detail: nil)
                sentenceText
            }
            .accessibilityIdentifier("pin.decline")
        }
    }

    private func pinCard(_ pin: PinLink.Pin, expired: Bool, now: Double) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            header(icon: expired ? "mappin.slash" : "mappin.and.ellipse", title: PinWording.pinTitle,
                   detail: PinWording.cardDetail(pin: pin, now: now))
            sentenceText
            if expired {
                Text(PinWording.expired)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(LUColor.textSecondary)
                    .accessibilityIdentifier("pin.expired")
            } else if !message.isOutgoing {
                Button {
                    appState.findFromPin(friend.id)
                } label: {
                    Label(PinWording.find, systemImage: "location.north.line.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(LUColor.violet)
                .accessibilityLabel("Find \(friend.displayName)")
                .accessibilityIdentifier("pin.find")
            }
        }
        .accessibilityIdentifier("pin.card")
    }

    @ViewBuilder
    private func requestCard(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            header(icon: "location.magnifyingglass", title: PinWording.requestTitle, detail: nil)
            sentenceText
            if message.isOutgoing {
                Text(PinWording.ownRequest)
                    .font(.caption)
                    .foregroundStyle(LUColor.textSecondary)
            } else {
                let blocker = appState.pinSendBlocker(now: now)
                if let blocker {
                    // §2.3: no usable own fix → Accept is not offered (never a placeholder pin).
                    Text(PinWording.blockerHint(blocker))
                        .font(.caption)
                        .foregroundStyle(LUColor.textSecondary)
                        .accessibilityIdentifier("pin.request.waiting")
                }
                HStack(spacing: 8) {
                    if blocker == nil {
                        Button(PinWording.accept) {
                            appState.sendPin(to: friend)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(LUColor.violet)
                        .accessibilityHint("Sends your current location to \(friend.displayName)")
                        .accessibilityIdentifier("pin.request.accept")
                    }
                    Button(PinWording.decline) {
                        appState.sendPinDecline(to: friend)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("pin.request.decline")
                }
                .font(.caption.weight(.semibold))
                .controlSize(.small)
            }
        }
        .accessibilityIdentifier("pin.request")
    }

    @ViewBuilder
    private var sentenceText: some View {
        if !parsed.sentence.isEmpty {
            Text(verbatim: parsed.sentence)
                .font(.body)
        }
    }

    private func header(icon: String, title: String, detail: String?) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .foregroundStyle(LUColor.violet)
            Text(title)
                .font(.caption.weight(.semibold))
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(LUColor.textSecondary)
            }
        }
    }
}
