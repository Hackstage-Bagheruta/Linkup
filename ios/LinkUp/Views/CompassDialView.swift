import SwiftUI

/// COMPASS tab (human lead 2026-12-13): what the dial at the top of the tab shows. Pure, so the gating is tested.
///
/// Idle (no Find): north only, no friend arrow, "Tap Find on a friend". While a Find is active the dial follows the
/// SAME gating as the Find screen (`FindCompass.screen`): only `.arrow` draws a friend arrow; `.lookAround` and
/// `.noData` never do, and the caption carries the Find screen's own text instead (never a fabricated arrow).
struct CompassDialModel: Equatable {
    /// Clockwise from the top of the phone; non-nil only for `FindCompass.Screen.arrow`.
    var arrowDeg: Double?
    /// The friend being found; nil when idle.
    var friendName: String?
    var caption: String

    var findActive: Bool { friendName != nil }

    static let idleCaption = "Tap Find on a friend"

    static func make(findFriendName: String?, screen: FindCompass.Screen, distance: String?) -> CompassDialModel {
        guard let name = findFriendName else {
            return CompassDialModel(arrowDeg: nil, friendName: nil, caption: idleCaption)
        }
        switch screen {
        case .arrow(let deg):
            return CompassDialModel(arrowDeg: deg, friendName: name, caption: distance ?? "")
        case .lookAround:
            let caption = [Radar6Wording.findDirectionUnknown, distance].compactMap { $0 }.joined(separator: " · ")
            return CompassDialModel(arrowDeg: nil, friendName: name, caption: caption)
        case .noData:
            // As the Find screen's no_data state: the plot's own label, else "Not nearby right now".
            return CompassDialModel(arrowDeg: nil, friendName: name, caption: distance ?? Radar6Wording.notNearby)
        }
    }
}

/// The round dial: N/E/S/W rotate with the phone's true heading (`AppState.headingDegrees`, the heading the Find
/// compass uses); the friend arrow (if any) points relative to the top of the phone, like the Find arrow.
struct CompassDialView: View {
    @EnvironmentObject private var appState: AppState
    /// Reopens the Find screen; only called while a Find is active.
    let onOpenFind: () -> Void

    private let size: CGFloat = 220

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let model = makeModel(now: context.date)
            let label = Self.accessibilityLabel(model, heading: appState.headingDegrees)
            Group {
                if model.findActive {
                    Button(action: onOpenFind) {
                        dialBody(model)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(label)
                    .accessibilityHint("Open Find")
                } else {
                    dialBody(model)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(label)
                }
            }
            .accessibilityIdentifier("compass.dial")
            .frame(maxWidth: .infinity)
        }
    }

    private func makeModel(now: Date) -> CompassDialModel {
        guard let id = appState.findFriendId else {
            return CompassDialModel.make(findFriendName: nil, screen: .noData, distance: nil)
        }
        let friend = appState.radar6Friends(now: now).first { $0.id == id }
        let name = friend?.name
            ?? appState.pairedFriends.first { $0.id == id }.map { $0.displayName.isEmpty ? "Friend" : $0.displayName }
            ?? "Friend"
        // PIN-1: a friend with a fresh pin drives the dial through `pinGuidance` (same gating as the Find screen).
        if let pinFind = appState.findPinGuidance(now: now, liveFriendVisible: friend != nil) {
            let pinScreen = PinFindScreen.make(pinFind.guidance, headingDeg: appState.headingDegrees,
                                               headingAccuracyDeg: appState.findCompassHeadingAccuracyDeg)
            return CompassDialModel.make(findFriendName: name, pinScreen: pinScreen)
        }
        let screen = FindCompass.screen(appState.findCompass, hasFriend: friend != nil,
                                        headingDeg: appState.headingDegrees,
                                        headingAccuracyDeg: appState.findCompassHeadingAccuracyDeg)
        let distance = Radar6Wording.findDistance(friend) ?? appState.findCompass?.label
        return CompassDialModel.make(findFriendName: name, screen: screen, distance: distance)
    }

    private func dialBody(_ model: CompassDialModel) -> some View {
        let heading = appState.headingDegrees
        return VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(LUColor.glassFill)
                Circle()
                    .strokeBorder(LUColor.glassStroke, lineWidth: 1)
                // Ticks every 30°, turning with the heading.
                ForEach(0..<12, id: \.self) { i in
                    Capsule()
                        .fill(i % 3 == 0 ? LUColor.textSecondary : LUColor.textTertiary)
                        .frame(width: 2, height: i % 3 == 0 ? 12 : 7)
                        .offset(y: -(size / 2 - 10))
                        .rotationEffect(.degrees(Double(i) * 30 - heading))
                }
                // Cardinals stay upright; only their position turns.
                ForEach(Self.cardinals, id: \.label) { c in
                    Text(c.label)
                        .font(.system(size: c.label == "N" ? 20 : 16, weight: .bold, design: .rounded))
                        .foregroundStyle(c.label == "N" ? Color.red : LUColor.textSecondary)
                        .offset(Self.offset(bearing: c.bearing - heading, radius: size / 2 - 34))
                }
                // Lubber mark: the top of the phone.
                Image(systemName: "arrowtriangle.down.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(LUColor.accent)
                    .offset(y: -(size / 2) - 2)
                if let deg = model.arrowDeg {
                    Image(systemName: "location.north.fill")
                        .font(.system(size: 64, weight: .bold))
                        .foregroundStyle(LUColor.violet)
                        .rotationEffect(.degrees(deg))
                        .accessibilityIdentifier("compass.arrow")
                } else {
                    Circle()
                        .fill(LUColor.textTertiary)
                        .frame(width: 8, height: 8)
                }
            }
            .frame(width: size, height: size)

            if let name = model.friendName {
                Text(name)
                    .font(.headline)
                    .foregroundStyle(LUColor.textPrimary)
                    .accessibilityIdentifier("compass.friend")
            }
            Text(model.caption)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(LUColor.textSecondary)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("compass.caption")
        }
        .contentShape(Rectangle())
    }

    private static let cardinals: [(label: String, bearing: Double)] = [("N", 0), ("E", 90), ("S", 180), ("W", 270)]

    /// Screen offset of a point at `bearing` degrees clockwise from the top.
    private static func offset(bearing: Double, radius: CGFloat) -> CGSize {
        let r = bearing * .pi / 180
        return CGSize(width: radius * CGFloat(sin(r)), height: -radius * CGFloat(cos(r)))
    }

    static func accessibilityLabel(_ model: CompassDialModel, heading: Double) -> String {
        guard let name = model.friendName else {
            return "Compass, heading \(Int(RadarDirectionMath.normalizeDegrees(heading).rounded())) degrees. "
                + model.caption
        }
        var parts = ["Finding \(name)"]
        if let deg = model.arrowDeg { parts.append(Radar6Wording.arrowAccessibility(deg)) }
        if !model.caption.isEmpty { parts.append(model.caption) }
        return parts.joined(separator: ", ")
    }
}
