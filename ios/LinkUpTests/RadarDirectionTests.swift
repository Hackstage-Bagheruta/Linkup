import CoreGraphics
import Foundation
import XCTest
@testable import LinkUp

/// Task 35ece0f8 (RADAR-1 iOS): Find-My heading cone, heading-up/north-up radar, and honest direction.
final class RadarDirectionTests: XCTestCase {
    // MARK: - GPS Reliability & Honest Direction Rules

    func testGPSReliableWhenBothAccuraciesAreStrictlyLessThanHalfDistance() {
        // ~111.2 m north along the prime meridian (0.001 deg latitude).
        let source = RadarDirectionSource.gps(
            selfLat: 44.4268,
            selfLon: 26.1025,
            selfAccuracyMeters: 10.0,
            peerLat: 44.4278,
            peerLon: 26.1025,
            peerAccuracyMeters: 12.0
        )
        let plot = RadarDirectionMath.evaluate(source: source, deviceHeadingDegrees: 0)
        guard case let .reliableBearing(absBearing, relBearing, distance, kind) = plot else {
            return XCTFail("Expected reliable GPS bearing, got \(plot)")
        }
        XCTAssertEqual(kind, .gps)
        XCTAssertEqual(distance, 111.2, accuracy: 1.0)
        XCTAssertEqual(absBearing, 0.0, accuracy: 0.5)
        XCTAssertEqual(relBearing, 0.0, accuracy: 0.5)
    }

    func testGPSDirectionBoundariesUseCombinedAccuracy() {
        // RADAR-3 r5 (#4682): combined = self + peer; direction when distance > combined.
        XCTAssertTrue(
            RadarDirectionMath.isGPSDirectionReliable(
                selfAccuracyMeters: 9.99,
                peerAccuracyMeters: 9.99,
                distanceMeters: 20.0
            )
        )
        XCTAssertFalse(
            RadarDirectionMath.isGPSDirectionReliable(
                selfAccuracyMeters: 10.0,
                peerAccuracyMeters: 10.0,
                distanceMeters: 20.0
            ),
            "Boundary: combined accuracy == distance must NOT show a direction"
        )
        XCTAssertEqual(
            RadarDirectionMath.gpsPrecision(selfAccuracyMeters: 10, peerAccuracyMeters: 5, distanceMeters: 20),
            .approximate
        )
        XCTAssertEqual(
            RadarDirectionMath.gpsPrecision(selfAccuracyMeters: 10, peerAccuracyMeters: 10, distanceMeters: 40),
            .approximate,
            "Boundary: distance == 2 x combined is still approximate"
        )
        XCTAssertEqual(
            RadarDirectionMath.gpsPrecision(selfAccuracyMeters: 10, peerAccuracyMeters: 10, distanceMeters: 40.001),
            .precise
        )
    }

    func testGPSFallsBackToDistanceRingWhenOnePhoneHasPoorAccuracy() {
        // ~111.2 m apart, self has 5 m accuracy but peer has 110 m accuracy (5 + 110 = 115 >= 111.2).
        let source = RadarDirectionSource.gps(
            selfLat: 44.4268,
            selfLon: 26.1025,
            selfAccuracyMeters: 5.0,
            peerLat: 44.4278,
            peerLon: 26.1025,
            peerAccuracyMeters: 110.0
        )
        let plot = RadarDirectionMath.evaluate(source: source, deviceHeadingDegrees: 45)
        guard case let .distanceRingOnly(distance) = plot else {
            return XCTFail("Expected distanceRingOnly when peer accuracy is poor, got \(plot)")
        }
        XCTAssertEqual(distance, 111.2, accuracy: 1.0)
    }

    func testGPSRejectsZeroNegativeAndNonFiniteAccuracy() {
        for bad in [0.0, -1.0, -25.0, Double.nan, Double.infinity, -Double.infinity] {
            XCTAssertFalse(
                RadarDirectionMath.isGPSDirectionReliable(
                    selfAccuracyMeters: bad,
                    peerAccuracyMeters: 5.0,
                    distanceMeters: 100.0
                )
            )
            XCTAssertFalse(
                RadarDirectionMath.isGPSDirectionReliable(
                    selfAccuracyMeters: 5.0,
                    peerAccuracyMeters: bad,
                    distanceMeters: 100.0
                )
            )
        }

        let zeroAccuracySource = RadarDirectionSource.gps(
            selfLat: 44.4268,
            selfLon: 26.1025,
            selfAccuracyMeters: 0.0,
            peerLat: 44.4278,
            peerLon: 26.1025,
            peerAccuracyMeters: 5.0
        )
        if case .reliableBearing = RadarDirectionMath.evaluate(source: zeroAccuracySource, deviceHeadingDegrees: 0) {
            XCTFail("Zero accuracy GPS must never produce a reliable bearing")
        }
    }

    func testUWBProducesReliableBearingAndRSSIOnlyProducesDistanceRing() {
        let uwbPlot = RadarDirectionMath.evaluate(
            source: .uwb(bearingDegrees: 135.0, distanceMeters: 6.5),
            deviceHeadingDegrees: 45.0
        )
        guard case let .reliableBearing(absBearing, relBearing, distance, kind) = uwbPlot else {
            return XCTFail("Expected reliable UWB bearing, got \(uwbPlot)")
        }
        XCTAssertEqual(kind, .uwb)
        XCTAssertEqual(absBearing, 135.0, accuracy: 0.001)
        XCTAssertEqual(relBearing, 90.0, accuracy: 0.001)
        XCTAssertEqual(distance, 6.5, accuracy: 0.001)

        let rssiPlot = RadarDirectionMath.evaluate(
            source: .rssiOnly(distanceMeters: 8.0),
            deviceHeadingDegrees: 45.0
        )
        XCTAssertEqual(rssiPlot, .distanceRingOnly(distanceMeters: 8.0))
    }

    // MARK: - HeadingSmoother Wraparound & Cone Spread

    func testHeadingSmootherWraps359To0And1To359WithoutJumpingTo180() {
        var smootherUp = HeadingSmoother(alpha: 0.3)
        let s1 = smootherUp.update(rawHeadingDegrees: 359.0, accuracyDegrees: 8.0)
        XCTAssertEqual(s1.degrees, 359.0, accuracy: 0.001)

        let s2 = smootherUp.update(rawHeadingDegrees: 0.0, accuracyDegrees: 8.0)
        // Shortest distance from 359° to 0° is +1°; smoothed angle must remain near 359°..0°, never ~180°.
        let distFromNorthUp = abs(RadarDirectionMath.shortestAngleDelta(from: 0.0, to: s2.degrees))
        XCTAssertLessThan(distFromNorthUp, 1.0, "359 -> 0 jumped to \(s2.degrees)")

        var smootherDown = HeadingSmoother(alpha: 0.3)
        _ = smootherDown.update(rawHeadingDegrees: 1.0, accuracyDegrees: 8.0)
        let s3 = smootherDown.update(rawHeadingDegrees: 359.0, accuracyDegrees: 8.0)
        let distFromNorthDown = abs(RadarDirectionMath.shortestAngleDelta(from: 0.0, to: s3.degrees))
        XCTAssertLessThan(distFromNorthDown, 1.5, "1 -> 359 jumped to \(s3.degrees)")
    }

    func testHeadingSmootherConvergesToTarget() {
        var smoother = HeadingSmoother(alpha: 0.28)
        _ = smoother.update(rawHeadingDegrees: 350.0, accuracyDegrees: 10.0)
        var last = smoother.currentDegrees ?? 0
        for _ in 0..<25 {
            last = smoother.update(rawHeadingDegrees: 10.0, accuracyDegrees: 10.0).degrees
        }
        XCTAssertLessThan(abs(RadarDirectionMath.shortestAngleDelta(from: 10.0, to: last)), 0.2)
    }

    func testConeSpreadReflectsAccuracy() {
        let tight = HeadingSmoother.coneSpreadDegrees(forAccuracy: 5.0)
        let medium = HeadingSmoother.coneSpreadDegrees(forAccuracy: 25.0)
        let wide = HeadingSmoother.coneSpreadDegrees(forAccuracy: 50.0)
        let uncalibrated = HeadingSmoother.coneSpreadDegrees(forAccuracy: -1.0)
        let nanSpread = HeadingSmoother.coneSpreadDegrees(forAccuracy: .nan)

        XCTAssertEqual(tight, 26.0, accuracy: 0.001)
        XCTAssertEqual(medium, 66.0, accuracy: 0.001)
        XCTAssertEqual(wide, 110.0, accuracy: 0.001)
        XCTAssertEqual(uncalibrated, 110.0, accuracy: 0.001)
        XCTAssertEqual(nanSpread, 110.0, accuracy: 0.001)
        XCTAssertLessThan(tight, medium)
        XCTAssertLessThan(medium, wide)
    }

    // MARK: - Relative Bearing & Circle-Walk Recomputation

    func testRelativeBearingCardinalsAndWraparound() {
        XCTAssertEqual(RadarDirectionMath.relativeBearing(targetBearingDegrees: 90, deviceHeadingDegrees: 90), 0, accuracy: 0.001)
        XCTAssertEqual(RadarDirectionMath.relativeBearing(targetBearingDegrees: 180, deviceHeadingDegrees: 90), 90, accuracy: 0.001)
        XCTAssertEqual(RadarDirectionMath.relativeBearing(targetBearingDegrees: 270, deviceHeadingDegrees: 90), 180, accuracy: 0.001)
        XCTAssertEqual(RadarDirectionMath.relativeBearing(targetBearingDegrees: 0, deviceHeadingDegrees: 90), 270, accuracy: 0.001)
        // Wraparound across 0°/360°
        XCTAssertEqual(RadarDirectionMath.relativeBearing(targetBearingDegrees: 10, deviceHeadingDegrees: 350), 20, accuracy: 0.001)
        XCTAssertEqual(RadarDirectionMath.relativeBearing(targetBearingDegrees: 350, deviceHeadingDegrees: 10), 340, accuracy: 0.001)
    }

    func testCircleWalkRecomputesBearingOnEveryUpdateWithoutCaching() {
        let baseLat = 44.4268
        let baseLon = 26.1025
        let dLat = 0.001 // ~111 m N/S
        let dLon = 0.001 / cos(baseLat * .pi / 180.0) // ~111 m E/W

        let waypoints: [(lat: Double, lon: Double, expectedBearing: Double)] = [
            (baseLat + dLat, baseLon, 0.0),    // North
            (baseLat, baseLon + dLon, 90.0),   // East
            (baseLat - dLat, baseLon, 180.0),  // South
            (baseLat, baseLon - dLon, 270.0),  // West
        ]

        for waypoint in waypoints {
            let source = RadarDirectionSource.gps(
                selfLat: baseLat,
                selfLon: baseLon,
                selfAccuracyMeters: 5.0,
                peerLat: waypoint.lat,
                peerLon: waypoint.lon,
                peerAccuracyMeters: 5.0
            )
            let plot = RadarDirectionMath.evaluate(source: source, deviceHeadingDegrees: 0.0)
            guard case let .reliableBearing(absBearing, relBearing, _, kind) = plot else {
                return XCTFail("Expected reliable bearing for waypoint \(waypoint)")
            }
            XCTAssertEqual(kind, .gps)
            XCTAssertLessThan(
                abs(RadarDirectionMath.shortestAngleDelta(from: waypoint.expectedBearing, to: absBearing)),
                1.0,
                "Expected bearing near \(waypoint.expectedBearing), got \(absBearing)"
            )
            XCTAssertLessThan(
                abs(RadarDirectionMath.shortestAngleDelta(from: waypoint.expectedBearing, to: relBearing)),
                1.0
            )
        }
    }

    // MARK: - Radar Point Projection

    func testRadarPointReturnsNilForDistanceRingOnlyAndPlotsTopWhenStraightAhead() {
        let ringPlot = RadarFriendPlot.distanceRingOnly(distanceMeters: 10.0)
        XCTAssertNil(
            RadarDirectionMath.radarPoint(
                for: ringPlot,
                orientationMode: .headingUp,
                deviceHeadingDegrees: 45,
                maxDistance: 25.0,
                maxRadius: 120.0
            ),
            "Distance-ring-only peers must NEVER be plotted at an invented point"
        )
        XCTAssertNil(
            RadarDirectionMath.radarPoint(
                for: ringPlot,
                orientationMode: .northUp,
                deviceHeadingDegrees: 45,
                maxDistance: 25.0,
                maxRadius: 120.0
            )
        )

        // Target is due East (90°), phone faces due East (90°) -> straight ahead in heading-up (top: x ~ 0, y < 0).
        let aheadPlot = RadarDirectionMath.evaluate(
            source: .uwb(bearingDegrees: 90.0, distanceMeters: 12.5),
            deviceHeadingDegrees: 90.0
        )
        let headingUpPoint = RadarDirectionMath.radarPoint(
            for: aheadPlot,
            orientationMode: .headingUp,
            deviceHeadingDegrees: 90.0,
            maxDistance: 25.0,
            maxRadius: 120.0
        )
        guard let headingUpPoint else {
            return XCTFail("Expected non-nil point for reliable bearing")
        }
        XCTAssertEqual(headingUpPoint.x, 0.0, accuracy: 0.01)
        XCTAssertLessThan(headingUpPoint.y, 0.0)
        XCTAssertEqual(headingUpPoint.y, -60.0, accuracy: 0.01)

        // Same plot in north-up mode -> due East (right: x > 0, y ~ 0).
        let northUpPoint = RadarDirectionMath.radarPoint(
            for: aheadPlot,
            orientationMode: .northUp,
            deviceHeadingDegrees: 90.0,
            maxDistance: 25.0,
            maxRadius: 120.0
        )
        guard let northUpPoint else {
            return XCTFail("Expected non-nil point for north-up reliable bearing")
        }
        XCTAssertEqual(northUpPoint.x, 60.0, accuracy: 0.01)
        XCTAssertEqual(northUpPoint.y, 0.0, accuracy: 0.01)
    }

    // MARK: - Release Wording & AppState Integration

    func testDirectionUnknownHintExactReleaseWording() {
        XCTAssertEqual(
            ReleaseWording.directionUnknownHint,
            "Direction unknown — move apart or go outdoors"
        )
    }

    @MainActor
    func testAppStateApplyHeadingUpdateWrapsSmoothlyAndUpdatesConeSpread() throws {
        let suite = "org.linkup.tests.radar1.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let appState = AppState(userDefaults: defaults)
        XCTAssertEqual(appState.headingConeSpreadDegrees, 110.0, accuracy: 0.001)

        appState.applyHeadingUpdate(rawDegrees: 359.0, accuracyDegrees: 5.0)
        XCTAssertEqual(appState.headingDegrees, 359.0, accuracy: 0.001)
        XCTAssertEqual(appState.headingAccuracyDegrees, 5.0, accuracy: 0.001)
        XCTAssertEqual(appState.headingConeSpreadDegrees, 26.0, accuracy: 0.001)

        appState.applyHeadingUpdate(rawDegrees: 1.0, accuracyDegrees: 25.0)
        let deltaFromNorth = abs(RadarDirectionMath.shortestAngleDelta(from: 0.0, to: appState.headingDegrees))
        XCTAssertLessThan(deltaFromNorth, 1.5, "Wraparound should stay near 0°/360°, got \(appState.headingDegrees)")
        XCTAssertEqual(appState.headingAccuracyDegrees, 25.0, accuracy: 0.001)
        XCTAssertEqual(appState.headingConeSpreadDegrees, 66.0, accuracy: 0.001)

        // Default peer direction source is honest .rssiOnly, overridable via radarDirectionSources.
        let peerId = Data([1, 2, 3, 4, 5, 6, 7, 8])
        let peer = RadarPeer(
            userId: peerId,
            displayName: "Ana",
            rawRSSI: -65,
            smoothedRSSI: -65,
            estimatedMeters: 7.5,
            peripheralId: UUID()
        )
        XCTAssertEqual(appState.directionSource(for: peer), .rssiOnly(distanceMeters: 7.5))

        appState.radarDirectionSources[peerId] = .uwb(bearingDegrees: 42.0, distanceMeters: 4.0)
        XCTAssertEqual(appState.directionSource(for: peer), .uwb(bearingDegrees: 42.0, distanceMeters: 4.0))
    }

    // MARK: - RADAR-1b Unknown-Direction Ring Slots

    func testUnknownDirectionSlotAnglesAndPointsForOneAndTwoPeers() {
        // N = 1: bottom (180°), away from top heading cone.
        XCTAssertEqual(RadarDirectionMath.unknownDirectionSlotAngleDegrees(slotIndex: 0, totalCount: 1), 180.0, accuracy: 0.001)
        let singlePoint = RadarDirectionMath.unknownDirectionSlotPoint(
            slotIndex: 0,
            totalCount: 1,
            distanceMeters: 12.5,
            maxDistance: 25.0,
            maxRadius: 120.0
        )
        XCTAssertEqual(singlePoint.x, 0.0, accuracy: 0.01)
        XCTAssertEqual(singlePoint.y, 60.0, accuracy: 0.01)

        // N = 2: right (90°) and left (270°), away from top heading cone.
        XCTAssertEqual(RadarDirectionMath.unknownDirectionSlotAngleDegrees(slotIndex: 0, totalCount: 2), 90.0, accuracy: 0.001)
        XCTAssertEqual(RadarDirectionMath.unknownDirectionSlotAngleDegrees(slotIndex: 1, totalCount: 2), 270.0, accuracy: 0.001)
        let rightPoint = RadarDirectionMath.unknownDirectionSlotPoint(
            slotIndex: 0,
            totalCount: 2,
            distanceMeters: 12.5,
            maxDistance: 25.0,
            maxRadius: 120.0
        )
        let leftPoint = RadarDirectionMath.unknownDirectionSlotPoint(
            slotIndex: 1,
            totalCount: 2,
            distanceMeters: 12.5,
            maxDistance: 25.0,
            maxRadius: 120.0
        )
        XCTAssertEqual(rightPoint.x, 60.0, accuracy: 0.01)
        XCTAssertEqual(rightPoint.y, 0.0, accuracy: 0.01)
        XCTAssertEqual(leftPoint.x, -60.0, accuracy: 0.01)
        XCTAssertEqual(leftPoint.y, 0.0, accuracy: 0.01)

        // Deterministic & independent of compass heading / userId.
        let repeatPoint = RadarDirectionMath.unknownDirectionSlotPoint(
            slotIndex: 1,
            totalCount: 2,
            distanceMeters: 12.5,
            maxDistance: 25.0,
            maxRadius: 120.0
        )
        XCTAssertEqual(leftPoint, repeatPoint)
    }

    func testUnknownDirectionSlotsNeverOverlapForPeerCountsOneThroughEight() {
        for count in 1...8 {
            let angles = (0..<count).map {
                RadarDirectionMath.unknownDirectionSlotAngleDegrees(slotIndex: $0, totalCount: count)
            }
            let points = (0..<count).map {
                RadarDirectionMath.unknownDirectionSlotPoint(
                    slotIndex: $0,
                    totalCount: count,
                    distanceMeters: 10.0,
                    maxDistance: 25.0,
                    maxRadius: 120.0
                )
            }

            if count >= 2 {
                var minPairwiseAngle = Double.greatestFiniteMagnitude
                for i in 0..<count {
                    for j in (i + 1)..<count {
                        let angleSep = abs(RadarDirectionMath.shortestAngleDelta(from: angles[i], to: angles[j]))
                        minPairwiseAngle = min(minPairwiseAngle, angleSep)

                        let dx = points[i].x - points[j].x
                        let dy = points[i].y - points[j].y
                        let dist = hypot(dx, dy)
                        XCTAssertGreaterThan(dist, 1.0, "Slots \(i) and \(j) overlapped for N=\(count)")
                    }
                }
                XCTAssertEqual(
                    minPairwiseAngle,
                    360.0 / Double(count),
                    accuracy: 0.001,
                    "Expected even angular spacing 360/\(count) for N=\(count)"
                )
            }
        }
    }

    func testReliableBearingBehaviorUnchangedAlongsideRingSlots() {
        let plot = RadarDirectionMath.evaluate(
            source: .uwb(bearingDegrees: 270.0, distanceMeters: 12.5),
            deviceHeadingDegrees: 0.0
        )
        let point = RadarDirectionMath.radarPoint(
            for: plot,
            orientationMode: .headingUp,
            deviceHeadingDegrees: 0.0,
            maxDistance: 25.0,
            maxRadius: 120.0
        )
        guard let point else {
            return XCTFail("Expected reliable bearing to still plot via radarPoint")
        }
        XCTAssertEqual(point.x, -60.0, accuracy: 0.01)
        XCTAssertEqual(point.y, 0.0, accuracy: 0.01)
    }
}
