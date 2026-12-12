import CoreGraphics
import Foundation

// MARK: - RADAR-1 Heading Cone & Honest Direction Math

/// Orientation mode for the friend radar scope.
public enum RadarOrientationMode: String, CaseIterable, Equatable, Sendable {
    /// Radar rotates with the phone so straight ahead is always at the top.
    case headingUp
    /// North stays fixed at the top and the user's heading cone rotates.
    case northUp
}

/// Smoothed compass heading sample with derived Find-My-style cone spread.
public struct HeadingSample: Equatable, Sendable {
    public let degrees: Double
    public let accuracyDegrees: Double
    public let coneSpreadDegrees: Double
    public let isReliable: Bool

    public init(
        degrees: Double,
        accuracyDegrees: Double,
        coneSpreadDegrees: Double,
        isReliable: Bool
    ) {
        self.degrees = degrees
        self.accuracyDegrees = accuracyDegrees
        self.coneSpreadDegrees = coneSpreadDegrees
        self.isReliable = isReliable
    }
}

/// Circular exponential moving average (sin/cos) for compass headings so 359° ↔ 0° wraps seamlessly.
public struct HeadingSmoother: Equatable, Sendable {
    public let alpha: Double
    public private(set) var currentDegrees: Double?
    public private(set) var lastAccuracyDegrees: Double = -1

    public init(alpha: Double = 0.28) {
        if alpha.isFinite {
            self.alpha = min(1.0, max(0.01, alpha))
        } else {
            self.alpha = 0.28
        }
    }

    @discardableResult
    public mutating func update(rawHeadingDegrees: Double, accuracyDegrees: Double) -> HeadingSample {
        let smoothed: Double
        if rawHeadingDegrees.isFinite {
            let normalized = RadarDirectionMath.normalizeDegrees(rawHeadingDegrees)
            if let previous = currentDegrees {
                let prevRad = previous * .pi / 180.0
                let newRad = normalized * .pi / 180.0
                let sinMix = (1.0 - alpha) * sin(prevRad) + alpha * sin(newRad)
                let cosMix = (1.0 - alpha) * cos(prevRad) + alpha * cos(newRad)
                if abs(sinMix) < 1e-12 && abs(cosMix) < 1e-12 {
                    let delta = RadarDirectionMath.shortestAngleDelta(from: previous, to: normalized)
                    smoothed = RadarDirectionMath.normalizeDegrees(previous + alpha * delta)
                } else {
                    smoothed = RadarDirectionMath.normalizeDegrees(atan2(sinMix, cosMix) * 180.0 / .pi)
                }
            } else {
                smoothed = normalized
            }
            currentDegrees = smoothed
        } else {
            smoothed = currentDegrees ?? 0.0
        }

        lastAccuracyDegrees = accuracyDegrees
        let spread = Self.coneSpreadDegrees(forAccuracy: accuracyDegrees)
        let isReliable = accuracyDegrees.isFinite && accuracyDegrees >= 0 && accuracyDegrees <= 45.0

        return HeadingSample(
            degrees: smoothed,
            accuracyDegrees: accuracyDegrees,
            coneSpreadDegrees: spread,
            isReliable: isReliable
        )
    }

    /// Maps `CLHeading.headingAccuracy` (degrees) to a visual cone spread in `[26°, 110°]`.
    /// Negative or non-finite accuracy (uncalibrated compass) returns the widest cone (`110°`).
    public static func coneSpreadDegrees(forAccuracy accuracyDegrees: Double) -> Double {
        guard accuracyDegrees.isFinite, accuracyDegrees >= 0 else {
            return 110.0
        }
        return max(26.0, min(110.0, accuracyDegrees * 2.0 + 16.0))
    }
}

/// Source kind backing a reliable directional bearing on the radar.
public enum ReliableDirectionSourceKind: Equatable, Sendable {
    case uwb
    case gps
}

/// Input measurement used to decide whether a friend has an honest bearing or only a distance ring.
public enum RadarDirectionSource: Equatable, Sendable {
    case uwb(bearingDegrees: Double, distanceMeters: Double)
    case gps(
        selfLat: Double,
        selfLon: Double,
        selfAccuracyMeters: Double,
        peerLat: Double,
        peerLon: Double,
        peerAccuracyMeters: Double
    )
    case rssiOnly(distanceMeters: Double)
}

/// Evaluated radar representation for a single peer.
public enum RadarFriendPlot: Equatable, Sendable {
    case reliableBearing(
        absoluteBearingDegrees: Double,
        relativeBearingDegrees: Double,
        distanceMeters: Double,
        source: ReliableDirectionSourceKind
    )
    case distanceRingOnly(distanceMeters: Double)
}

/// Pure, stateless direction math — always recomputed on every location/heading update (never cached).
public enum RadarDirectionMath {
    private static let earthRadiusMeters: Double = 6_371_000.0

    /// Normalizes any angle in degrees into `[0, 360)`.
    public static func normalizeDegrees(_ degrees: Double) -> Double {
        guard degrees.isFinite else { return 0.0 }
        let rem = degrees.truncatingRemainder(dividingBy: 360.0)
        let positive = rem < 0 ? rem + 360.0 : rem
        if positive >= 360.0 || positive == 0.0 {
            return 0.0
        }
        return positive
    }

    /// Shortest signed angular delta from `from` to `to` in `[-180, 180]`.
    public static func shortestAngleDelta(from: Double, to: Double) -> Double {
        let a = normalizeDegrees(from)
        let b = normalizeDegrees(to)
        var delta = b - a
        if delta > 180.0 {
            delta -= 360.0
        } else if delta < -180.0 {
            delta += 360.0
        }
        return delta
    }

    /// Bearing relative to the device's current heading in `[0, 360)` (0 = straight ahead, 90 = right).
    public static func relativeBearing(targetBearingDegrees: Double, deviceHeadingDegrees: Double) -> Double {
        normalizeDegrees(targetBearingDegrees - deviceHeadingDegrees)
    }

    /// Great-circle distance in meters between two WGS84 coordinates (haversine).
    public static func haversineDistanceMeters(
        lat1: Double,
        lon1: Double,
        lat2: Double,
        lon2: Double
    ) -> Double {
        guard lat1.isFinite, lon1.isFinite, lat2.isFinite, lon2.isFinite else { return .nan }
        let phi1 = lat1 * .pi / 180.0
        let phi2 = lat2 * .pi / 180.0
        let dPhi = (lat2 - lat1) * .pi / 180.0
        let dLambda = (lon2 - lon1) * .pi / 180.0

        let sinDPhi = sin(dPhi / 2.0)
        let sinDLambda = sin(dLambda / 2.0)
        let a = sinDPhi * sinDPhi + cos(phi1) * cos(phi2) * sinDLambda * sinDLambda
        let c = 2.0 * atan2(sqrt(max(0.0, a)), sqrt(max(0.0, 1.0 - a)))
        return earthRadiusMeters * c
    }

    /// Initial forward azimuth in degrees `[0, 360)` from `(lat1, lon1)` to `(lat2, lon2)` (0 = North, 90 = East).
    public static func initialBearingDegrees(
        lat1: Double,
        lon1: Double,
        lat2: Double,
        lon2: Double
    ) -> Double {
        guard lat1.isFinite, lon1.isFinite, lat2.isFinite, lon2.isFinite else { return 0.0 }
        let phi1 = lat1 * .pi / 180.0
        let phi2 = lat2 * .pi / 180.0
        let dLambda = (lon2 - lon1) * .pi / 180.0

        let y = sin(dLambda) * cos(phi2)
        let x = cos(phi1) * sin(phi2) - sin(phi1) * cos(phi2) * cos(dLambda)
        return normalizeDegrees(atan2(y, x) * 180.0 / .pi)
    }

    public enum GPSPrecision: String, Equatable, Sendable {
        case precise, approximate, none
    }

    /// RADAR-3 r5 (#4682, core `gpsPrecision`): combined = self + peer accuracy.
    /// distance > 2 × combined → precise; combined < distance ≤ 2 × combined → approximate (dot with an
    /// uncertainty wedge, "~"); distance ≤ combined or invalid input → none (distance ring, no direction).
    public static func gpsPrecision(
        selfAccuracyMeters: Double,
        peerAccuracyMeters: Double,
        distanceMeters: Double
    ) -> GPSPrecision {
        guard selfAccuracyMeters.isFinite,
              peerAccuracyMeters.isFinite,
              distanceMeters.isFinite,
              selfAccuracyMeters > 0,
              peerAccuracyMeters > 0,
              distanceMeters > 0 else {
            return .none
        }
        let combined = selfAccuracyMeters + peerAccuracyMeters
        if distanceMeters <= combined { return .none }
        return distanceMeters > 2.0 * combined ? .precise : .approximate
    }

    /// Half-angle of the uncertainty wedge in degrees: asin(combined / distance), 90 when distance ≤ combined.
    public static func uncertaintyDegrees(
        selfAccuracyMeters: Double,
        peerAccuracyMeters: Double,
        distanceMeters: Double
    ) -> Double {
        let r = (selfAccuracyMeters + peerAccuracyMeters) / distanceMeters
        guard r.isFinite, r < 1 else { return 90 }
        return asin(r) * 180.0 / .pi
    }

    /// GPS direction is shown when the separation exceeds the combined accuracy (r5: 1×, was 2× per side).
    public static func isGPSDirectionReliable(
        selfAccuracyMeters: Double,
        peerAccuracyMeters: Double,
        distanceMeters: Double
    ) -> Bool {
        gpsPrecision(
            selfAccuracyMeters: selfAccuracyMeters,
            peerAccuracyMeters: peerAccuracyMeters,
            distanceMeters: distanceMeters
        ) != .none
    }

    /// For a GPS source plotted with a direction but only *approximately* (r5): the wedge half-angle in degrees.
    /// nil for precise GPS, UWB, RSSI, or when no direction is shown.
    public static func approximateUncertaintyDegrees(for source: RadarDirectionSource) -> Double? {
        guard case let .gps(selfLat, selfLon, selfAcc, peerLat, peerLon, peerAcc) = source else { return nil }
        let d = haversineDistanceMeters(lat1: selfLat, lon1: selfLon, lat2: peerLat, lon2: peerLon)
        guard gpsPrecision(selfAccuracyMeters: selfAcc, peerAccuracyMeters: peerAcc, distanceMeters: d) == .approximate else {
            return nil
        }
        return uncertaintyDegrees(selfAccuracyMeters: selfAcc, peerAccuracyMeters: peerAcc, distanceMeters: d)
    }

    /// Evaluates whether a peer should be plotted at an honest bearing or only as a distance ring.
    public static func evaluate(
        source: RadarDirectionSource,
        deviceHeadingDegrees: Double
    ) -> RadarFriendPlot {
        switch source {
        case let .uwb(bearingDegrees, distanceMeters):
            guard bearingDegrees.isFinite, distanceMeters.isFinite, distanceMeters >= 0 else {
                let safeDistance = distanceMeters.isFinite ? max(0.0, distanceMeters) : 0.0
                return .distanceRingOnly(distanceMeters: safeDistance)
            }
            let absolute = normalizeDegrees(bearingDegrees)
            let relative = relativeBearing(
                targetBearingDegrees: absolute,
                deviceHeadingDegrees: deviceHeadingDegrees
            )
            return .reliableBearing(
                absoluteBearingDegrees: absolute,
                relativeBearingDegrees: relative,
                distanceMeters: distanceMeters,
                source: .uwb
            )

        case let .gps(selfLat, selfLon, selfAccuracyMeters, peerLat, peerLon, peerAccuracyMeters):
            let distance = haversineDistanceMeters(
                lat1: selfLat,
                lon1: selfLon,
                lat2: peerLat,
                lon2: peerLon
            )
            guard isGPSDirectionReliable(
                selfAccuracyMeters: selfAccuracyMeters,
                peerAccuracyMeters: peerAccuracyMeters,
                distanceMeters: distance
            ) else {
                let safeDistance = distance.isFinite ? max(0.0, distance) : 0.0
                return .distanceRingOnly(distanceMeters: safeDistance)
            }
            let absolute = initialBearingDegrees(
                lat1: selfLat,
                lon1: selfLon,
                lat2: peerLat,
                lon2: peerLon
            )
            let relative = relativeBearing(
                targetBearingDegrees: absolute,
                deviceHeadingDegrees: deviceHeadingDegrees
            )
            return .reliableBearing(
                absoluteBearingDegrees: absolute,
                relativeBearingDegrees: relative,
                distanceMeters: distance,
                source: .gps
            )

        case let .rssiOnly(distanceMeters):
            let safeDistance = distanceMeters.isFinite ? max(0.0, distanceMeters) : 0.0
            return .distanceRingOnly(distanceMeters: safeDistance)
        }
    }

    /// Converts a `RadarFriendPlot` into a 2D offset from the radar center, or `nil` when direction is unknown.
    public static func radarPoint(
        for plot: RadarFriendPlot,
        orientationMode: RadarOrientationMode,
        deviceHeadingDegrees: Double,
        maxDistance: Double,
        maxRadius: CGFloat
    ) -> CGPoint? {
        switch plot {
        case .distanceRingOnly:
            return nil
        case let .reliableBearing(absoluteBearingDegrees, relativeBearingDegrees, distanceMeters, _):
            let angleDegrees: Double
            switch orientationMode {
            case .headingUp:
                angleDegrees = relativeBearingDegrees
            case .northUp:
                angleDegrees = absoluteBearingDegrees
            }
            let radians = angleDegrees * .pi / 180.0
            let radius = ringRadius(
                distanceMeters: distanceMeters,
                maxDistance: maxDistance,
                maxRadius: maxRadius
            )
            return CGPoint(
                x: radius * CGFloat(sin(radians)),
                y: -radius * CGFloat(cos(radians))
            )
        }
    }

    /// Evenly distributes unknown-direction peers around their distance ring, away from the top heading cone.
    /// Deterministic by slot index and count — never derived from `userId` or rotated by compass heading.
    public static func unknownDirectionSlotAngleDegrees(slotIndex: Int, totalCount: Int) -> Double {
        if totalCount <= 1 {
            return 180.0
        }
        if totalCount == 2 {
            return abs(slotIndex) % 2 == 0 ? 90.0 : 270.0
        }
        return normalizeDegrees(180.0 + Double(slotIndex) * (360.0 / Double(totalCount)))
    }

    /// 2D offset on the distance ring for a `.distanceRingOnly` peer at its stable evenly-spaced slot.
    public static func unknownDirectionSlotPoint(
        slotIndex: Int,
        totalCount: Int,
        distanceMeters: Double,
        maxDistance: Double,
        maxRadius: CGFloat
    ) -> CGPoint {
        let angleDegrees = unknownDirectionSlotAngleDegrees(slotIndex: slotIndex, totalCount: totalCount)
        let radians = angleDegrees * .pi / 180.0
        let radius = ringRadius(
            distanceMeters: distanceMeters,
            maxDistance: maxDistance,
            maxRadius: maxRadius
        )
        return CGPoint(
            x: radius * CGFloat(sin(radians)),
            y: -radius * CGFloat(cos(radians))
        )
    }

    /// Maps an estimated distance in meters to a radar ring radius clamped to `[22, maxRadius]`.
    public static func ringRadius(
        distanceMeters: Double,
        maxDistance: Double,
        maxRadius: CGFloat
    ) -> CGFloat {
        guard maxDistance.isFinite, maxDistance > 0, maxRadius.isFinite, maxRadius > 0 else {
            return 0
        }
        let safeDistance = distanceMeters.isFinite ? distanceMeters : maxDistance
        let clampedDistance = min(max(safeDistance, 0.5), maxDistance)
        let normalized = CGFloat(clampedDistance / maxDistance)
        let minRadius = min(CGFloat(22), maxRadius)
        return min(maxRadius, max(minRadius, normalized * maxRadius))
    }
}
