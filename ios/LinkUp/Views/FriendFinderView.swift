import SwiftUI

/// Find-My style encrypted direction-arrow screen for locating a paired friend (`LOW-1`, SPEC v1.3 §7.3).
/// Purely presentation + consent controls: receives live coordinates, heading, peer fix, and sharing state
/// from `AppState` via `RadarView` / `MessagesView`.
struct FriendFinderView: View {
    let friend: PairedFriend
    let hasAuthenticatedKey: Bool
    let ownCoordinate: (lat: Double, lon: Double, accuracy: Double)?
    let compassHeadingDegrees: Double?
    let peerFix: (lat: Double, lon: Double, accuracy: Double, ageSeconds: Int)?
    let rssiProximityLabel: String?
    let isSharingWithFriend: Bool
    let sharingSecondsRemaining: Int?
    let isReducedAccuracy: Bool
    let onToggleSharing: (Bool) -> Void
    let onOpenSettings: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulseExpanded: Bool = false

    private enum DisplayState {
        case unauthenticatedKey
        case reducedAccuracy
        case veryClose(distanceMeters: Double, ageSeconds: Int)
        case directionArrow(distanceMeters: Double, arrowDegrees: Double, ageSeconds: Int)
        case awaitingCompass(distanceMeters: Double, ageSeconds: Int)
        case locationUnknown(detail: String)
    }

    private var displayState: DisplayState {
        guard hasAuthenticatedKey else {
            return .unauthenticatedKey
        }
        guard !isReducedAccuracy else {
            return .reducedAccuracy
        }
        guard let own = ownCoordinate, own.accuracy <= 25.0 else {
            return .locationUnknown(detail: "Waiting for a precise GPS fix on this phone.")
        }
        guard let peer = peerFix else {
            return .locationUnknown(detail: "Waiting for \(friend.displayName) to share their location.")
        }
        guard peer.ageSeconds <= 60 else {
            return .locationUnknown(detail: "Last location update expired.")
        }
        guard peer.accuracy <= 25.0 else {
            return .locationUnknown(detail: "\(friend.displayName)'s GPS accuracy is too low for direction.")
        }

        let distance = FriendDirectionMath.haversineDistanceMeters(
            fromLat: own.lat,
            fromLon: own.lon,
            toLat: peer.lat,
            toLon: peer.lon
        )
        if distance < 8.0 {
            return .veryClose(distanceMeters: distance, ageSeconds: peer.ageSeconds)
        }
        guard let heading = compassHeadingDegrees else {
            return .awaitingCompass(distanceMeters: distance, ageSeconds: peer.ageSeconds)
        }
        let bearing = FriendDirectionMath.greatCircleBearingDegrees(
            fromLat: own.lat,
            fromLon: own.lon,
            toLat: peer.lat,
            toLon: peer.lon
        )
        let arrow = FriendDirectionMath.relativeArrowDegrees(
            bearingDegrees: bearing,
            compassHeadingDegrees: heading
        )
        return .directionArrow(distanceMeters: distance, arrowDegrees: arrow, ageSeconds: peer.ageSeconds)
    }

    private var minutesRemaining: Int {
        let secs = max(0, sharingSecondsRemaining ?? 900)
        return max(1, Int(ceil(Double(secs) / 60.0)))
    }

    var body: some View {
        ScrollView {
            VStack(spacing: LUSpacing.l) {
                headerSection
                finderStageCard
                consentCard
            }
            .padding(LUSpacing.m)
        }
        .luScreenBackground()
        .luGlow(LUColor.accent)
        .navigationTitle(friend.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: scenePhase) { newPhase in
            // Foreground-only safety: stop sharing immediately when leaving active foreground.
            if newPhase != .active && isSharingWithFriend {
                onToggleSharing(false)
            }
        }
        .onAppear {
            if !reduceMotion {
                withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true)) {
                    pulseExpanded = true
                }
            }
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(alignment: .center, spacing: LUSpacing.s) {
            LUHeading(
                lead: "Find",
                highlight: friend.displayName,
                highlightColor: LUColor.violet
            )
            Spacer()
            if let rssiProximityLabel, !rssiProximityLabel.isEmpty {
                Label("Signal: \(rssiProximityLabel)", systemImage: "dot.radiowaves.left.and.right")
                    .luChip(tint: LUColor.violet, fill: LUColor.violetSoft)
            }
        }
    }

    // MARK: - Main Direction / Fallback Stage

    private var finderStageCard: some View {
        VStack(spacing: LUSpacing.m) {
            switch displayState {
            case let .directionArrow(distance, arrowDegrees, ageSeconds):
                let roundedMeters = Int(distance.rounded())
                let isStale = ageSeconds > 15

                freshnessBadge(ageSeconds: ageSeconds)

                ZStack {
                    Circle()
                        .strokeBorder(LUColor.glassStroke, lineWidth: 1)
                        .frame(width: 210, height: 210)
                    Circle()
                        .fill(LUColor.accentSoft.opacity(isStale ? 0.35 : 0.7))
                        .frame(width: 156, height: 156)

                    Image(systemName: "location.north.fill")
                        .font(.system(size: 96, weight: .bold))
                        .foregroundStyle(LUColor.accent)
                        .opacity(isStale ? 0.45 : 1.0)
                        .rotationEffect(Angle(degrees: arrowDegrees))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: arrowDegrees)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    "Direction to \(friend.displayName): \(accessibleDirectionPhrase(for: arrowDegrees)), about \(roundedMeters) meters away, \(isStale ? "last seen \(ageSeconds) seconds ago" : "live")"
                )

                Text("About \(roundedMeters) m")
                    .font(LUFont.display)
                    .textCase(.uppercase)
                    .foregroundStyle(LUColor.textPrimary)

                Text(accessibleDirectionPhrase(for: arrowDegrees).capitalized)
                    .font(LUFont.secondary)
                    .foregroundStyle(LUColor.textSecondary)

            case let .veryClose(distance, ageSeconds):
                freshnessBadge(ageSeconds: ageSeconds)

                ZStack {
                    Circle()
                        .strokeBorder(LUColor.accent.opacity(0.35), lineWidth: 2)
                        .frame(width: 190, height: 190)
                        .scaleEffect(reduceMotion ? 1.0 : (pulseExpanded ? 1.08 : 0.94))
                    Circle()
                        .fill(LUColor.accentSoft)
                        .frame(width: 132, height: 132)
                    Image(systemName: "scope")
                        .font(.system(size: 64, weight: .bold))
                        .foregroundStyle(LUColor.accent)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    "\(friend.displayName) is very close, about \(Int(distance.rounded())) meters away. Look around."
                )

                Text("Very close — look around")
                    .font(LUFont.heading)
                    .textCase(.uppercase)
                    .foregroundStyle(LUColor.accent)
                    .multilineTextAlignment(.center)

                Text("Within \(max(1, Int(distance.rounded()))) m")
                    .font(LUFont.secondary)
                    .foregroundStyle(LUColor.textSecondary)

            case let .awaitingCompass(distance, ageSeconds):
                freshnessBadge(ageSeconds: ageSeconds)

                Image(systemName: "safari")
                    .font(.system(size: 64, weight: .semibold))
                    .foregroundStyle(LUColor.textSecondary)
                    .padding(.vertical, LUSpacing.m)

                Text("About \(Int(distance.rounded())) m")
                    .font(LUFont.display)
                    .textCase(.uppercase)
                    .foregroundStyle(LUColor.textPrimary)

                Text("Move your phone in a figure-8 to calibrate the compass.")
                    .font(LUFont.secondary)
                    .foregroundStyle(LUColor.textSecondary)
                    .multilineTextAlignment(.center)

            case .unauthenticatedKey:
                Image(systemName: "qrcode.viewfinder")
                    .font(.system(size: 56, weight: .semibold))
                    .foregroundStyle(LUColor.violet)
                    .padding(.top, LUSpacing.s)

                Text("Re-pair via QR to enable direction")
                    .font(LUFont.cardTitle)
                    .textCase(.uppercase)
                    .foregroundStyle(LUColor.textPrimary)
                    .multilineTextAlignment(.center)

                Text("Encrypted direction sharing requires a verified v2 QR pairing with \(friend.displayName).")
                    .font(LUFont.secondary)
                    .foregroundStyle(LUColor.textSecondary)
                    .multilineTextAlignment(.center)

                rssiFallbackRow

            case .reducedAccuracy:
                Image(systemName: "location.slash.fill")
                    .font(.system(size: 56, weight: .semibold))
                    .foregroundStyle(LUColor.alert)
                    .padding(.top, LUSpacing.s)

                Text("Precise Location is off")
                    .font(LUFont.cardTitle)
                    .textCase(.uppercase)
                    .foregroundStyle(LUColor.textPrimary)
                    .multilineTextAlignment(.center)

                Text("Turn on Precise Location in Settings to get a directional arrow to \(friend.displayName).")
                    .font(LUFont.secondary)
                    .foregroundStyle(LUColor.textSecondary)
                    .multilineTextAlignment(.center)

                Button {
                    onOpenSettings()
                } label: {
                    Label("Open Settings", systemImage: "gear")
                }
                .pillButton(primary: false)

                rssiFallbackRow

            case let .locationUnknown(detail):
                Image(systemName: "location.magnifyingglass")
                    .font(.system(size: 56, weight: .semibold))
                    .foregroundStyle(LUColor.textSecondary)
                    .padding(.top, LUSpacing.s)

                Text("Location unknown")
                    .font(LUFont.cardTitle)
                    .textCase(.uppercase)
                    .foregroundStyle(LUColor.textPrimary)

                Text(detail)
                    .font(LUFont.secondary)
                    .foregroundStyle(LUColor.textSecondary)
                    .multilineTextAlignment(.center)

                rssiFallbackRow
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, LUSpacing.m)
        .glassCard(padding: LUSpacing.l)
    }

    @ViewBuilder
    private var rssiFallbackRow: some View {
        if let rssiProximityLabel, !rssiProximityLabel.isEmpty {
            HStack(spacing: LUSpacing.s) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .foregroundStyle(LUColor.accent)
                Text("Signal: \(rssiProximityLabel)")
                    .font(LUFont.label)
                    .textCase(.uppercase)
                    .foregroundStyle(LUColor.textPrimary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(LUColor.accentSoft, in: Capsule())
        }
    }

    private func freshnessBadge(ageSeconds: Int) -> some View {
        let isLive = ageSeconds <= 15
        return Label(
            isLive ? "Live" : "Last seen \(ageSeconds)s ago",
            systemImage: isLive ? "circle.fill" : "clock"
        )
        .luChip(
            tint: isLive ? LUColor.accent : LUColor.textSecondary,
            fill: isLive ? LUColor.accentSoft : LUColor.glassFill
        )
    }

    // MARK: - Explicit Opt-In Location Sharing Card (OFF by default)

    private var consentCard: some View {
        VStack(alignment: .leading, spacing: LUSpacing.s) {
            if isSharingWithFriend {
                HStack(spacing: LUSpacing.s) {
                    Circle()
                        .fill(LUColor.accent)
                        .frame(width: 10, height: 10)
                    Text("Sharing location • \(minutesRemaining)m left")
                        .font(LUFont.label)
                        .textCase(.uppercase)
                        .foregroundStyle(LUColor.textPrimary)
                    Spacer()
                    Button("Stop") {
                        onToggleSharing(false)
                    }
                    .buttonStyle(LUPillButtonStyle(primary: true, compact: true, fill: LUColor.alert))
                }

                Text("Only \(friend.displayName) can decrypt your location (AES-256-GCM). Stops automatically when you leave LinkUp.")
                    .font(LUFont.caption)
                    .foregroundStyle(LUColor.textSecondary)
            } else {
                Button {
                    onToggleSharing(true)
                } label: {
                    Label(
                        "Share my location with \(friend.displayName) (15 min)",
                        systemImage: "location.fill"
                    )
                    .frame(maxWidth: .infinity)
                }
                .pillButton(primary: true)
                .disabled(!hasAuthenticatedKey)

                Text(
                    hasAuthenticatedKey
                        ? "Off by default. End-to-end encrypted to \(friend.displayName) only; stops automatically after 15 min or on background."
                        : "Pair via v2 QR first so location updates can be encrypted."
                )
                .font(LUFont.caption)
                .foregroundStyle(LUColor.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard()
    }

    // MARK: - Accessibility Helper

    private func accessibleDirectionPhrase(for relativeDegrees: Double) -> String {
        let normalized = ((relativeDegrees.truncatingRemainder(dividingBy: 360.0)) + 360.0)
            .truncatingRemainder(dividingBy: 360.0)
        switch normalized {
        case 337.5...360.0, 0.0..<22.5:
            return "straight ahead"
        case 22.5..<67.5:
            return "ahead to your right"
        case 67.5..<112.5:
            return "to your right"
        case 112.5..<157.5:
            return "behind to your right"
        case 157.5..<202.5:
            return "behind you"
        case 202.5..<247.5:
            return "behind to your left"
        case 247.5..<292.5:
            return "to your left"
        default:
            return "ahead to your left"
        }
    }
}
