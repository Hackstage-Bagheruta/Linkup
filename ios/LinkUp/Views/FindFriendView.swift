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

/// Full-screen Find mode: big arrow relative to the compass, distance, age, accuracy; warmer / colder when close.
struct FindFriendView: View {
    @EnvironmentObject private var appState: AppState
    @State private var hapticAnchorM: Double?
    private let haptic = UIImpactFeedbackGenerator(style: .medium)

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            content(now: context.date)
        }
        .background(LUColor.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            haptic.prepare()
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
            if let friend, let plot = friend.plot, !Radar6.usesWarmerColder(distanceM: plot.distanceM, haloM: plot.haloM) {
                // Arrow relative to the compass: smoothed GPS bearing (or UWB) minus my heading.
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
            } else if let friend {
                let trend = appState.findTrend
                Image(systemName: Radar6Wording.trendSymbol(trend))
                    .font(.system(size: 120, weight: .bold))
                    .foregroundStyle(trend == .colder ? LUColor.textSecondary : LUColor.violet)
                    .accessibilityIdentifier("find.trend")
                Text(Radar6Wording.trendTitle(trend))
                    .font(.system(size: 36, weight: .bold, design: .rounded))
                    .foregroundStyle(LUColor.textPrimary)
                Text(friend.plot?.label ?? Radar6.listLabel(rssiDistanceM: friend.rssiDistanceM))
                    .font(.title3.monospacedDigit())
                    .foregroundStyle(LUColor.textSecondary)
                    .accessibilityIdentifier("find.distance")
            } else {
                Text(Radar6Wording.notNearby)
                    .font(.title3)
                    .foregroundStyle(LUColor.textSecondary)
                    .accessibilityIdentifier("find.distance")
            }
            Spacer()
            if let friend {
                VStack(spacing: 4) {
                    Text(Radar6Wording.cardUpdated(friend))
                    Text(Radar6Wording.cardPrecision(friend))
                }
                .font(.footnote)
                .foregroundStyle(LUColor.textSecondary)
            }
        }
        .padding(24)
        .onChange(of: Int(((friend?.plot?.distanceM ?? friend?.rssiDistanceM) ?? -1).rounded())) { _ in
            let d = (friend?.plot?.distanceM ?? friend?.rssiDistanceM) ?? .nan
            let step = Radar6.approachHaptic(distanceM: d, anchorM: hapticAnchorM)
            hapticAnchorM = step.anchorM
            // Haptic every 2 m of approach, only in the close (warmer / colder) zone.
            let close = friend?.plot.map { Radar6.usesWarmerColder(distanceM: $0.distanceM, haloM: $0.haloM) } ?? true
            if step.fire, close { haptic.impactOccurred() }
        }
    }
}

enum Radar6Wording {
    static let notNearby = "Not nearby right now"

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

    static func trendTitle(_ t: Radar6.Trend) -> String {
        switch t {
        case .warmer: return "Warmer"
        case .colder: return "Colder"
        case .steady: return "Close by"
        }
    }

    static func trendSymbol(_ t: Radar6.Trend) -> String {
        switch t {
        case .warmer: return "flame.fill"
        case .colder: return "snowflake"
        case .steady: return "dot.radiowaves.left.and.right"
        }
    }
}
