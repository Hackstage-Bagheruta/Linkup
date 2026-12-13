import Foundation
import XCTest
@testable import LinkUp

/// RADAR-2 (eb016d05): feature flag (default OFF), NI device-frame direction -> bearing math
/// (flat-on-table, upright, 45° handheld, degenerate overhead), UWB > GPS > RSSI precedence,
/// per-friend consent, paired-friend gating, "Precise" badge, and automatic fallback on
/// loss/denial/background/radar-exit/unpair.
final class RadarUWBTests: XCTestCase {
    private let friendA = Data([0xAA, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])
    private let friendB = Data([0xBB, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])
    private let stranger = Data([0xCC, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])

    // MARK: - Feature Flag

    func testFeatureFlagDefaultsOffAndReadsUserDefaults() {
        let suite = "linkup.tests.radar2.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertFalse(RadarUWBPolicy.isEnabled(in: defaults))
        defaults.set(true, forKey: RadarUWBPolicy.enabledDefaultsKey)
        XCTAssertTrue(RadarUWBPolicy.isEnabled(in: defaults))
    }

    // MARK: - NI Device-Frame Direction -> Bearing Math

    func testUWBDirectionMathTableCircleAndUpright() {
        // Phone lying flat on a table (z ≈ 0): +y is forward (0°), +x is right (90°),
        // -y is behind (180°), -x is left (270°).
        XCTAssertEqual(UWBDirectionMath.relativeAzimuthDegrees(from: SIMD3<Float>(0, 1, 0)) ?? -1, 0, accuracy: 0.01)
        XCTAssertEqual(UWBDirectionMath.relativeAzimuthDegrees(from: SIMD3<Float>(1, 0, 0)) ?? -1, 90, accuracy: 0.01)
        XCTAssertEqual(UWBDirectionMath.relativeAzimuthDegrees(from: SIMD3<Float>(0, -1, 0)) ?? -1, 180, accuracy: 0.01)
        XCTAssertEqual(UWBDirectionMath.relativeAzimuthDegrees(from: SIMD3<Float>(-1, 0, 0)) ?? -1, 270, accuracy: 0.01)

        // Phone held vertically upright (y ≈ 0): -z is forward (0°), +x is right (90°),
        // +z is behind (180°), -x is left (270°).
        XCTAssertEqual(UWBDirectionMath.relativeAzimuthDegrees(from: SIMD3<Float>(0, 0, -1)) ?? -1, 0, accuracy: 0.01)
        XCTAssertEqual(UWBDirectionMath.relativeAzimuthDegrees(from: SIMD3<Float>(1, 0, 0)) ?? -1, 90, accuracy: 0.01)
        XCTAssertEqual(UWBDirectionMath.relativeAzimuthDegrees(from: SIMD3<Float>(0, 0, 1)) ?? -1, 180, accuracy: 0.01)
        XCTAssertEqual(UWBDirectionMath.relativeAzimuthDegrees(from: SIMD3<Float>(-1, 0, 0)) ?? -1, 270, accuracy: 0.01)

        // Directly along the normal axis at default 45° pitch (0, 0.707, 0.707) -> degenerate -> nil (no fake bearing).
        XCTAssertNil(UWBDirectionMath.relativeAzimuthDegrees(from: SIMD3<Float>(0, 0.7071068, 0.7071068)))
        XCTAssertNil(UWBDirectionMath.relativeAzimuthDegrees(from: SIMD3<Float>(.nan, 1, 0)))
    }

    func testDirectionSourceConvertsRelativeAzimuthToWorldBearingAndPreservesHeadingUp() {
        // Phone facing East (90°), friend is 90° to the right -> absolute bearing = South (180°).
        let obs = PrecisionObservation(meters: 1.8, direction: SIMD3<Float>(1, 0, 0))
        let src = UWBDirectionMath.directionSource(from: obs, deviceHeadingDegrees: 90)
        guard case let .uwb(srcBearing, srcDist)? = src else {
            return XCTFail("Expected .uwb source, got \(String(describing: src))")
        }
        XCTAssertEqual(srcBearing, 180, accuracy: 0.01)
        XCTAssertEqual(srcDist, 1.8, accuracy: 0.001)

        let plot = RadarDirectionMath.evaluate(source: src!, deviceHeadingDegrees: 90)
        guard case let .reliableBearing(absDeg, relDeg, dist, kind) = plot else {
            return XCTFail("Expected reliable UWB bearing, got \(plot)")
        }
        XCTAssertEqual(kind, .uwb)
        XCTAssertEqual(absDeg, 180, accuracy: 0.01)
        XCTAssertEqual(relDeg, 90, accuracy: 0.01)
        XCTAssertEqual(dist, 1.8, accuracy: 0.001)
    }

    func testDistanceOnlyUWBObservationProducesHonestDistanceRingNotFakeBearing() {
        let obs = PrecisionObservation(meters: 3.2, direction: nil)
        let src = UWBDirectionMath.directionSource(from: obs, deviceHeadingDegrees: 45)!
        let plot = RadarDirectionMath.evaluate(source: src, deviceHeadingDegrees: 45)
        guard case let .distanceRingOnly(distanceMeters) = plot else {
            return XCTFail("Expected honest distance ring for nil NI direction, got \(plot)")
        }
        XCTAssertEqual(distanceMeters, 3.2, accuracy: 0.001)
    }

    // MARK: - Precedence: UWB > GPS > RSSI

    func testPrecedenceUWBBeatsReliableGPSAndFallsBackCleanly() {
        let reliableGPS = RadarDirectionSource.gps(
            selfLat: 44.4752, selfLon: 26.0690, selfAccuracyMeters: 4,
            peerLat: 44.4756, peerLon: 26.0690, peerAccuracyMeters: 4
        )
        let uwb = RadarDirectionSource.uwb(bearingDegrees: 120, distanceMeters: 2.1)

        // UWB with bearing wins over reliable GPS.
        let chosen = RadarDirectionPrecedence.resolve(
            uwb: uwb, gps: reliableGPS, rssiDistanceMeters: 5.0, deviceHeadingDegrees: 0
        )
        XCTAssertEqual(chosen, uwb)

        // Distance-only UWB + reliable GPS keeps the GPS bearing and takes the precise distance from UWB (#4802).
        let distOnlyUWB = RadarDirectionSource.uwb(bearingDegrees: .nan, distanceMeters: 2.1)
        let chosenWithGPS = RadarDirectionPrecedence.resolve(
            uwb: distOnlyUWB, gps: reliableGPS, rssiDistanceMeters: 5.0, deviceHeadingDegrees: 0
        )
        guard case let .reliableBearing(gpsBearing, _, mergedDist, mergedSource) = RadarDirectionMath.evaluate(
            source: chosenWithGPS, deviceHeadingDegrees: 0
        ) else {
            return XCTFail("Expected reliableBearing from merged distance-only UWB + GPS, got \(chosenWithGPS)")
        }
        XCTAssertEqual(gpsBearing, 0.0, accuracy: 0.5)
        XCTAssertEqual(mergedDist, 2.1, accuracy: 0.001)
        XCTAssertEqual(mergedSource, .uwb)

        // Distance-only UWB + unreliable GPS (too close for combined accuracy) stays a distance ring with UWB distance.
        let unreliableGPS = RadarDirectionSource.gps(
            selfLat: 44.4752, selfLon: 26.0690, selfAccuracyMeters: 25,
            peerLat: 44.47522, peerLon: 26.0690, peerAccuracyMeters: 25
        )
        let chosenWithUnreliableGPS = RadarDirectionPrecedence.resolve(
            uwb: distOnlyUWB, gps: unreliableGPS, rssiDistanceMeters: 5.0, deviceHeadingDegrees: 0
        )
        if case let .distanceRingOnly(d) = RadarDirectionMath.evaluate(source: chosenWithUnreliableGPS, deviceHeadingDegrees: 0) {
            XCTAssertEqual(d, 2.1, accuracy: 0.001)
        } else {
            XCTFail("Expected distanceRingOnly when GPS is unreliable and UWB has NaN bearing")
        }

        // Distance-only UWB beats RSSI when GPS is absent (keeps accurate UWB distance ring, no fake bearing).
        let chosenNoGPS = RadarDirectionPrecedence.resolve(
            uwb: distOnlyUWB, gps: nil, rssiDistanceMeters: 5.0, deviceHeadingDegrees: 0
        )
        if case let .distanceRingOnly(d) = RadarDirectionMath.evaluate(source: chosenNoGPS, deviceHeadingDegrees: 0) {
            XCTAssertEqual(d, 2.1, accuracy: 0.001)
        } else {
            XCTFail("Expected distanceRingOnly from distance-only UWB")
        }

        // No UWB -> falls back to GPS, then RSSI.
        XCTAssertEqual(
            RadarDirectionPrecedence.resolve(uwb: nil, gps: reliableGPS, rssiDistanceMeters: 5.0, deviceHeadingDegrees: 0),
            reliableGPS
        )
        XCTAssertEqual(
            RadarDirectionPrecedence.resolve(uwb: nil, gps: nil, rssiDistanceMeters: 5.0, deviceHeadingDegrees: 0),
            .rssiOnly(distanceMeters: 5.0)
        )
    }

    // MARK: - Coordinator Lifecycle, Paired Gate, Consent, Badge & Fallback

    @MainActor
    func testCoordinatorGatingLiveCircleUpdatesAndFallback() async {
        let native = MockUWBNative()
        let exchange = MockUWBExchange()
        var now: TimeInterval = 100.0
        let paired: Set<Data> = [friendA, friendB]
        let ranging = PrecisionRanging(native: native, exchange: exchange, enabled: true, clock: { now })
        let coordinator = RadarUWBCoordinator(ranging: ranging, isPairedFriend: { paired.contains($0) })

        // Unpaired stranger can never consent or start UWB.
        coordinator.setRadarVisible(true)
        coordinator.setConsent(true, for: stranger)
        XCTAssertFalse(coordinator.hasConsent(for: stranger))
        XCTAssertFalse(coordinator.canStartPrecision(for: stranger))
        await coordinator.start(for: stranger)
        XCTAssertEqual(coordinator.state, .bluetooth)
        XCTAssertEqual(native.prepareCount, 0)

        // Paired friend without consent does not start.
        XCTAssertTrue(coordinator.canStartPrecision(for: friendA))
        await coordinator.start(for: friendA)
        XCTAssertEqual(coordinator.state, .bluetooth)

        // Grant consent and start while Radar is visible.
        coordinator.setConsent(true, for: friendA)
        await coordinator.start(for: friendA)
        XCTAssertEqual(coordinator.state, .waiting)
        XCTAssertFalse(coordinator.showsPreciseBadge(for: friendA))

        // Simulate friend circling the table phone (heading = 30°): ahead, right, behind, left.
        coordinator.updateHeading(degrees: 30)
        let waypoints: [(SIMD3<Float>, Double)] = [
            (SIMD3<Float>(0, 1, 0), 30),    // ahead -> 30°
            (SIMD3<Float>(1, 0, 0), 120),   // right -> 120°
            (SIMD3<Float>(0, -1, 0), 210),  // behind -> 210°
            (SIMD3<Float>(-1, 0, 0), 300),  // left -> 300°
        ]
        for (vec, expectedAbs) in waypoints {
            native.events?(.observation(PrecisionObservation(meters: 1.5, direction: vec)))
            XCTAssertTrue(coordinator.showsPreciseBadge(for: friendA))
            let src = coordinator.effectiveDirectionSource(
                for: friendA, gpsFallback: nil, rssiDistanceMeters: 8.0, deviceHeadingDegrees: 30
            )
            guard case let .uwb(bearing, dist) = src else {
                return XCTFail("Expected .uwb source, got \(src)")
            }
            XCTAssertEqual(bearing, expectedAbs, accuracy: 0.01)
            XCTAssertEqual(dist, 1.5, accuracy: 0.001)
        }

        // Heading update recomputes absolute bearing while keeping relative azimuth steady.
        coordinator.updateHeading(degrees: 60)
        if case let .uwb(bearing, _) = coordinator.uwbSources[friendA] {
            XCTAssertEqual(bearing, 330, accuracy: 0.01) // left (270°) + 60° = 330°
        } else {
            XCTFail("Expected updated UWB source after heading change")
        }

        // Expiry (> 2 s) falls back automatically to GPS/RSSI.
        let gps = RadarDirectionSource.gps(
            selfLat: 44.4752, selfLon: 26.0690, selfAccuracyMeters: 4,
            peerLat: 44.4756, peerLon: 26.0690, peerAccuracyMeters: 4
        )
        now += 2.1
        XCTAssertEqual(
            coordinator.effectiveDirectionSource(for: friendA, gpsFallback: gps, rssiDistanceMeters: 8.0, deviceHeadingDegrees: 60),
            gps
        )

        // Fresh observation, then app background -> stops NI, clears badge, falls back to RSSI.
        native.events?(.observation(PrecisionObservation(meters: 1.2, direction: SIMD3<Float>(0, 1, 0))))
        XCTAssertTrue(coordinator.showsPreciseBadge(for: friendA))
        coordinator.handleAppBackground()
        XCTAssertEqual(coordinator.state, .bluetooth)
        XCTAssertFalse(coordinator.showsPreciseBadge(for: friendA))
        XCTAssertTrue(coordinator.uwbSources.isEmpty)
        XCTAssertEqual(
            coordinator.effectiveDirectionSource(for: friendA, gpsFallback: nil, rssiDistanceMeters: 6.0, deviceHeadingDegrees: 60),
            .rssiOnly(distanceMeters: 6.0)
        )

        // Denial clears consent & UWB source.
        coordinator.setRadarVisible(true)
        await coordinator.start(for: friendA)
        native.events?(.denied)
        XCTAssertEqual(coordinator.state, .denied)
        XCTAssertFalse(coordinator.hasConsent(for: friendA))
        XCTAssertTrue(coordinator.uwbSources.isEmpty)

        // Unpairing revokes consent and stops active session.
        coordinator.setConsent(true, for: friendB)
        await coordinator.start(for: friendB)
        native.events?(.observation(PrecisionObservation(meters: 2.0, direction: SIMD3<Float>(0, 1, 0))))
        XCTAssertTrue(coordinator.showsPreciseBadge(for: friendB))
        coordinator.handleFriendUnpaired(friendB)
        XCTAssertEqual(coordinator.state, .bluetooth)
        XCTAssertFalse(coordinator.hasConsent(for: friendB))
        XCTAssertTrue(coordinator.uwbSources.isEmpty)
    }

    @MainActor
    func testDisabledCoordinatorNeverStartsNativeSession() async {
        let native = MockUWBNative()
        let exchange = MockUWBExchange()
        let ranging = PrecisionRanging(native: native, exchange: exchange, enabled: false)
        let coordinator = RadarUWBCoordinator(ranging: ranging, isPairedFriend: { $0 == self.friendA })
        coordinator.setRadarVisible(true)
        coordinator.setConsent(true, for: friendA)
        XCTAssertFalse(coordinator.canStartPrecision(for: friendA))
        await coordinator.start(for: friendA)
        XCTAssertEqual(coordinator.state, .bluetooth)
        XCTAssertEqual(native.prepareCount, 0)
    }

    @MainActor
    func testApplyToRadarDirectionSourcesPreservesOtherFriendsGPSAndOverridesActiveFriend() async {
        let native = MockUWBNative()
        let exchange = MockUWBExchange()
        let paired: Set<Data> = [friendA, friendB]
        let ranging = PrecisionRanging(native: native, exchange: exchange, enabled: true)
        let coordinator = RadarUWBCoordinator(ranging: ranging, isPairedFriend: { paired.contains($0) })

        let gpsA = RadarDirectionSource.gps(
            selfLat: 44.4752, selfLon: 26.0690, selfAccuracyMeters: 4,
            peerLat: 44.4756, peerLon: 26.0690, peerAccuracyMeters: 4
        )
        let gpsB = RadarDirectionSource.gps(
            selfLat: 44.4752, selfLon: 26.0690, selfAccuracyMeters: 4,
            peerLat: 44.4750, peerLon: 26.0695, peerAccuracyMeters: 4
        )
        var radarSources: [Data: RadarDirectionSource] = [friendA: gpsA, friendB: gpsB]

        coordinator.setRadarVisible(true)
        coordinator.setConsent(true, for: friendA)
        await coordinator.start(for: friendA)
        native.events?(.observation(PrecisionObservation(meters: 1.4, direction: SIMD3<Float>(0, 1, 0))))

        coordinator.applyToRadarDirectionSources(&radarSources)
        if case let .uwb(_, dist)? = radarSources[friendA] {
            XCTAssertEqual(dist, 1.4, accuracy: 0.001)
        } else {
            XCTFail("Expected .uwb override for friendA, got \(String(describing: radarSources[friendA]))")
        }
        XCTAssertEqual(radarSources[friendB], gpsB, "Other friends' GPS sources must stay untouched")

        // When NI stops/loses session, friendA's .uwb is removed while friendB's .gps stays intact.
        native.events?(.lost)
        coordinator.applyToRadarDirectionSources(&radarSources)
        XCTAssertNil(radarSources[friendA])
        XCTAssertEqual(radarSources[friendB], gpsB)
    }

    @MainActor
    func testAppStateDefaultFlagOffNeverOffersOrPopulatesUWB() {
        let suite = "linkup.tests.radar2.appstate.off.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let app = AppState(userDefaults: defaults, dedupStorageURL: nil, messageHistoryStorageURL: nil)
        app.pairedFriends = [PairedFriend(id: friendA, displayName: "Ana", pairedAt: Date())]
        XCTAssertFalse(app.canOfferPrecisionUWB(for: friendA))
        XCTAssertFalse(app.showsPreciseBadge(for: friendA))
        app.setUWBVisibleOnRadar(true)
        app.togglePrecisionUWB(for: friendA)
        XCTAssertNil(app.radarDirectionSources[friendA])
        XCTAssertEqual(app.uwbRangingState, .bluetooth)
    }

    @MainActor
    func testAppStateUWBWiringOverridesGPSShowsPreciseBadgeAndFallsBack() async throws {
        let suite = "linkup.tests.radar2.appstate.on.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let native = MockUWBNative()
        let exchange = MockUWBExchange()
        let ranging = PrecisionRanging(native: native, exchange: exchange, enabled: true)
        var pairedSet: Set<Data> = [friendA, friendB]
        let coordinator = RadarUWBCoordinator(ranging: ranging, isPairedFriend: { pairedSet.contains($0) })
        let app = AppState(
            userDefaults: defaults,
            dedupStorageURL: nil,
            messageHistoryStorageURL: nil,
            uwbCoordinator: coordinator
        )
        app.pairedFriends = [
            PairedFriend(id: friendA, displayName: "Ana", pairedAt: Date()),
            PairedFriend(id: friendB, displayName: "Bea", pairedAt: Date()),
        ]

        let gpsA = RadarDirectionSource.gps(
            selfLat: 44.4752, selfLon: 26.0690, selfAccuracyMeters: 4,
            peerLat: 44.4756, peerLon: 26.0690, peerAccuracyMeters: 4
        )
        let gpsB = RadarDirectionSource.gps(
            selfLat: 44.4752, selfLon: 26.0690, selfAccuracyMeters: 4,
            peerLat: 44.4750, peerLon: 26.0695, peerAccuracyMeters: 4
        )
        app.radarDirectionSources[friendA] = gpsA
        app.radarDirectionSources[friendB] = gpsB

        XCTAssertTrue(app.canOfferPrecisionUWB(for: friendA))
        app.setUWBVisibleOnRadar(true)
        app.togglePrecisionUWB(for: friendA)
        // Yield to let the Task in togglePrecisionUWB run `start(for:)`.
        try await Task.sleep(nanoseconds: 50_000_000)

        app.applyHeadingUpdate(rawDegrees: 45, accuracyDegrees: 5)
        native.events?(.observation(PrecisionObservation(meters: 1.6, direction: SIMD3<Float>(1, 0, 0))))

        XCTAssertTrue(app.showsPreciseBadge(for: friendA))
        XCTAssertFalse(app.showsPreciseBadge(for: friendB))
        guard case let .uwb(bearing, dist)? = app.radarDirectionSources[friendA] else {
            return XCTFail("Expected .uwb source for friendA, got \(String(describing: app.radarDirectionSources[friendA]))")
        }
        XCTAssertEqual(bearing, 135, accuracy: 0.01) // heading 45° + right 90° = 135°
        XCTAssertEqual(dist, 1.6, accuracy: 0.001)
        XCTAssertEqual(app.radarDirectionSources[friendB], gpsB, "Other friend's GPS must stay untouched")

        // Leaving the Radar screen stops UWB, clears badge and removes friendA's .uwb without touching friendB.
        app.setUWBVisibleOnRadar(false)
        XCTAssertFalse(app.showsPreciseBadge(for: friendA))
        XCTAssertNil(app.radarDirectionSources[friendA])
        XCTAssertEqual(app.radarDirectionSources[friendB], gpsB)

        // Restarting then removing friend revokes consent and clears UWB.
        app.setUWBVisibleOnRadar(true)
        app.togglePrecisionUWB(for: friendA)
        try await Task.sleep(nanoseconds: 50_000_000)
        native.events?(.observation(PrecisionObservation(meters: 1.1, direction: SIMD3<Float>(0, 1, 0))))
        XCTAssertTrue(app.showsPreciseBadge(for: friendA))
        pairedSet.remove(friendA)
        app.removeFriend(friendA, deleteMessages: false)
        XCTAssertFalse(app.showsPreciseBadge(for: friendA))
        XCTAssertNil(app.radarDirectionSources[friendA])
    }

    @MainActor
    func testApplyToRadarDirectionSourcesMergesDistanceOnlyUWBWithGPSBearing() async {
        let native = MockUWBNative()
        let exchange = MockUWBExchange()
        let paired: Set<Data> = [friendA, friendB]
        let ranging = PrecisionRanging(native: native, exchange: exchange, enabled: true)
        let coordinator = RadarUWBCoordinator(ranging: ranging, isPairedFriend: { paired.contains($0) })

        // friendA is due North (~44 m), friendB is South-East.
        let gpsA = RadarDirectionSource.gps(
            selfLat: 44.4752, selfLon: 26.0690, selfAccuracyMeters: 4,
            peerLat: 44.4756, peerLon: 26.0690, peerAccuracyMeters: 4
        )
        let gpsB = RadarDirectionSource.gps(
            selfLat: 44.4752, selfLon: 26.0690, selfAccuracyMeters: 4,
            peerLat: 44.4750, peerLon: 26.0695, peerAccuracyMeters: 4
        )
        var radarSources: [Data: RadarDirectionSource] = [friendA: gpsA, friendB: gpsB]

        coordinator.setRadarVisible(true)
        coordinator.setConsent(true, for: friendA)
        await coordinator.start(for: friendA)

        // NI without direction (iPhone 15 outside FOV): keep GPS bearing, take UWB distance (2.3 m).
        native.events?(.observation(PrecisionObservation(meters: 2.3, direction: nil)))
        coordinator.applyToRadarDirectionSources(&radarSources)
        guard let merged1 = radarSources[friendA],
              case let .reliableBearing(bearing1, _, dist1, source1) = RadarDirectionMath.evaluate(
                  source: merged1, deviceHeadingDegrees: 0
              ) else {
            return XCTFail("Expected reliableBearing (GPS bearing + UWB distance), got \(String(describing: radarSources[friendA]))")
        }
        XCTAssertEqual(bearing1, 0.0, accuracy: 0.5)
        XCTAssertEqual(dist1, 2.3, accuracy: 0.001)
        XCTAssertEqual(source1, .uwb)
        XCTAssertEqual(radarSources[friendB], gpsB)

        // Subsequent distance-only tick (or finite UWB -> outside FOV) when radarSources[friendA] is already .uwb:
        // gpsFallback supplies the live RADAR-3 GPS fix so bearing stays valid as UWB distance updates to 1.9 m.
        native.events?(.observation(PrecisionObservation(meters: 1.9, direction: nil)))
        coordinator.applyToRadarDirectionSources(&radarSources, gpsFallback: { $0 == self.friendA ? gpsA : nil })
        guard let merged2 = radarSources[friendA],
              case let .reliableBearing(bearing2, _, dist2, _) = RadarDirectionMath.evaluate(
                  source: merged2, deviceHeadingDegrees: 0
              ) else {
            return XCTFail("Expected reliableBearing via gpsFallback, got \(String(describing: radarSources[friendA]))")
        }
        XCTAssertEqual(bearing2, 0.0, accuracy: 0.5)
        XCTAssertEqual(dist2, 1.9, accuracy: 0.001)

        // When GPS expires (gpsFallback returns nil), drop honestly to distance-only UWB ring (no stale GPS bearing).
        coordinator.applyToRadarDirectionSources(&radarSources, gpsFallback: { _ in nil })
        guard let ringOnly = radarSources[friendA],
              case let .distanceRingOnly(ringDist) = RadarDirectionMath.evaluate(
                  source: ringOnly, deviceHeadingDegrees: 0
              ) else {
            return XCTFail("Expected distanceRingOnly after GPS expires, got \(String(describing: radarSources[friendA]))")
        }
        XCTAssertEqual(ringDist, 1.9, accuracy: 0.001)
    }

    @MainActor
    func testAppStateDistanceOnlyUWBMergesWithExistingGPSAndNeverDropsToRing() async throws {
        let suite = "linkup.tests.radar2.appstate.nanmerge.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let native = MockUWBNative()
        let exchange = MockUWBExchange()
        let ranging = PrecisionRanging(native: native, exchange: exchange, enabled: true)
        let coordinator = RadarUWBCoordinator(ranging: ranging, isPairedFriend: { $0 == self.friendA })
        let app = AppState(
            userDefaults: defaults,
            dedupStorageURL: nil,
            messageHistoryStorageURL: nil,
            uwbCoordinator: coordinator
        )
        app.pairedFriends = [PairedFriend(id: friendA, displayName: "Ana", pairedAt: Date())]

        // friendA due East (~40 m) -> GPS bearing ~90°.
        let gpsEast = RadarDirectionSource.gps(
            selfLat: 44.4752, selfLon: 26.0690, selfAccuracyMeters: 4,
            peerLat: 44.4752, peerLon: 26.0695, peerAccuracyMeters: 4
        )
        app.radarDirectionSources[friendA] = gpsEast

        app.setUWBVisibleOnRadar(true)
        app.togglePrecisionUWB(for: friendA)
        try await Task.sleep(nanoseconds: 50_000_000)

        // NI delivers distance-only observation (outside FOV) -> keeps GPS East bearing + UWB 1.8 m distance.
        native.events?(.observation(PrecisionObservation(meters: 1.8, direction: nil)))
        guard let merged = app.radarDirectionSources[friendA],
              case let .reliableBearing(bearing, _, dist, source) = RadarDirectionMath.evaluate(
                  source: merged, deviceHeadingDegrees: 0
              ) else {
            return XCTFail("Expected merged reliableBearing, got \(String(describing: app.radarDirectionSources[friendA]))")
        }
        XCTAssertEqual(bearing, 90.0, accuracy: 1.0)
        XCTAssertEqual(dist, 1.8, accuracy: 0.001)
        XCTAssertEqual(source, .uwb)
        XCTAssertTrue(app.showsPreciseBadge(for: friendA))

        // When NI regains direction vector, UWB bearing overrides GPS bearing seamlessly.
        app.applyHeadingUpdate(rawDegrees: 45, accuracyDegrees: 5)
        native.events?(.observation(PrecisionObservation(meters: 1.5, direction: SIMD3<Float>(0, 1, 0))))
        guard let uwbFull = app.radarDirectionSources[friendA],
              case let .reliableBearing(uwbBearing, _, uwbDist, _) = RadarDirectionMath.evaluate(
                  source: uwbFull, deviceHeadingDegrees: 45
              ) else {
            return XCTFail("Expected full UWB reliableBearing")
        }
        XCTAssertEqual(uwbBearing, 45.0, accuracy: 0.5)
        XCTAssertEqual(uwbDist, 1.5, accuracy: 0.001)
    }
}

@MainActor
private final class MockUWBNative: NativePeerRanging {
    var isAvailable = true
    var prepareCount = 0
    var events: ((PrecisionRangingEvent) -> Void)?
    var startedWith: Data?

    func prepare(events: @escaping (PrecisionRangingEvent) -> Void) throws -> Data {
        prepareCount += 1
        self.events = events
        return Data([0x10, 0x20])
    }

    func run(peerToken: Data) throws { startedWith = peerToken }
    func stop() { events = nil }
}

@MainActor
private final class MockUWBExchange: AuthenticatedRangingExchange {
    var isAvailable = true

    func exchangeToken(_ request: RangingExchangeRequest) async throws -> AuthenticatedRangingReply {
        AuthenticatedRangingReply(
            friendID: request.friendID,
            mode: request.mode,
            nonce: request.nonce,
            peerToken: Data([0x30, 0x40]),
            peerConsented: true
        )
    }
}
