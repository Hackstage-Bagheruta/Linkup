#if canImport(LinkUp)
@testable import LinkUp
#endif
import XCTest

/// IOS-UWB-SPIKE (task 89220f17): the capability gate and the "may an arrow exist" declaration.
///
/// These are the two places where an iPhone↔iPhone spike can lie, and neither needs a radio to test:
/// the gate decides whether a session runs at all (and whether a direction is even expected), and
/// `UWBSpikeFinding.declare` decides whether the screen may point anywhere. `docs/spec/UWB-FINDING.md`
/// REQ-C is the rule under test: a distance without a measured bearing must say "direction unknown",
/// and must never degrade silently.
final class UWBSpikeGateTests: XCTestCase {
    private let distanceCapable = UWBPeerCapabilities(supportsPreciseDistance: true,
                                                     supportsDirection: true,
                                                     supportsExtendedDistance: true)
    private let distanceOnly = UWBPeerCapabilities(supportsPreciseDistance: true,
                                                   supportsDirection: false,
                                                   supportsExtendedDistance: false)
    private let noRadio = UWBPeerCapabilities()

    // MARK: - Gate: may a session run?

    func testRefusesWhenThisPhoneCannotMeasurePreciseDistance() {
        XCTAssertEqual(UWBSessionGate.decide(local: noRadio, peer: distanceCapable),
                       .refuse(.localNoPreciseDistance))
        // Nothing is measured, so the screen says so and points nowhere.
        let reading = UWBSpikeFinding.refused(.localNoPreciseDistance)
        XCTAssertNil(reading.arrowDeg)
        XCTAssertEqual(reading.reason, .rangingRefused)
        XCTAssertEqual(reading.mode, .lookAround)
    }

    func testRefusesWhenThePeerTokenSaysItCannotMeasurePreciseDistance() {
        // Apple's sample reads the *peer's* capabilities off the received token and refuses rather than
        // running degraded (uwb-repos-ios.md §7.1 V4) — the rule the gate copies.
        XCTAssertEqual(UWBSessionGate.decide(local: distanceCapable, peer: noRadio),
                       .refuse(.peerNoPreciseDistance))
    }

    func testRunsDistanceOnlyWhenEitherSideLacksDirection() {
        XCTAssertEqual(UWBSessionGate.decide(local: distanceOnly, peer: distanceCapable),
                       .run(directionExpected: false))
        XCTAssertEqual(UWBSessionGate.decide(local: distanceCapable, peer: distanceOnly),
                       .run(directionExpected: false))
        XCTAssertEqual(UWBSessionGate.decide(local: distanceOnly, peer: distanceOnly),
                       .run(directionExpected: false))
    }

    func testExpectsDirectionOnlyWhenBothSidesReportIt() {
        XCTAssertEqual(UWBSessionGate.decide(local: distanceCapable, peer: distanceCapable),
                       .run(directionExpected: true))
    }

    // MARK: - Camera assistance is a decision, not a flag (V14 / Appendix R Q2)

    func testCameraAssistanceIsOffWheneverTheRadioMeasuresDirection() {
        // Paying the camera for an angle the radio gives for free is uwb-repos-ios.md §7.3 D14.
        XCTAssertFalse(UWBSessionGate.cameraAssistanceEnabled(directionMeasured: true,
                                                              hardwareSupportsCamera: true,
                                                              v1RulingAllowsCamera: true))
        XCTAssertFalse(UWBSessionGate.cameraAssistanceEnabled(directionMeasured: true,
                                                              hardwareSupportsCamera: true,
                                                              v1RulingAllowsCamera: false))
    }

    func testCameraAssistanceFollowsTheV1RulingAndTheHardware() {
        // Appendix R Q2 keeps camera assistance OFF for v1, whatever the hardware offers.
        XCTAssertFalse(UWBSessionGate.cameraAssistanceEnabled(directionMeasured: false,
                                                              hardwareSupportsCamera: true,
                                                              v1RulingAllowsCamera: false))
        // The third option (dustedrob's rule) is only reachable when the ruling allows it.
        XCTAssertTrue(UWBSessionGate.cameraAssistanceEnabled(directionMeasured: false,
                                                             hardwareSupportsCamera: true,
                                                             v1RulingAllowsCamera: true))
        XCTAssertFalse(UWBSessionGate.cameraAssistanceEnabled(directionMeasured: false,
                                                              hardwareSupportsCamera: false,
                                                              v1RulingAllowsCamera: true))
    }

    // MARK: - Declaration: may the screen point anywhere?

    func testArrowExistsOnlyWithAMeasuredFreshDirection() {
        let reading = UWBSpikeFinding.declare(distanceMeters: 3.2, relativeAzimuthDeg: 90,
                                              azimuthSampledAt: 100, now: 100.5)
        XCTAssertEqual(reading.mode, .arrow)
        XCTAssertEqual(reading.reason, .ok)
        XCTAssertEqual(reading.arrowDeg ?? -1, 90, accuracy: 0.001)
        XCTAssertEqual(reading.label, "~3.2 m")
        XCTAssertEqual(reading.distanceMeters, 3.2)
    }

    func testNoDirectionMeansLookAroundWithTheShippedUnknownMarker() {
        // UWB-FINDING §6.5: `uwb_direction_missing` → `look_around`, copy `<label> · direction unknown`.
        let reading = UWBSpikeFinding.declare(distanceMeters: 3.2, relativeAzimuthDeg: nil,
                                              azimuthSampledAt: nil, now: 100)
        XCTAssertEqual(reading.mode, .lookAround)
        XCTAssertEqual(reading.reason, .uwbDirectionMissing)
        XCTAssertNil(reading.arrowDeg)
        XCTAssertEqual(reading.label, "~3.2 m · direction unknown")
        XCTAssertEqual(reading.distanceMeters, 3.2, "the distance is still shown; only the arrow is refused")
    }

    func testHeldDirectionIsDroppedAfterFiveSeconds() {
        // FIND-COMPASS `arrowExitSec`: 5 s of hold, then no arrow. The boundary is inclusive.
        let atLimit = UWBSpikeFinding.declare(distanceMeters: 2, relativeAzimuthDeg: 45,
                                              azimuthSampledAt: 10, now: 15)
        XCTAssertEqual(atLimit.mode, .arrow)
        XCTAssertEqual(atLimit.arrowDeg ?? -1, 45, accuracy: 0.001)

        let past = UWBSpikeFinding.declare(distanceMeters: 2, relativeAzimuthDeg: 45,
                                           azimuthSampledAt: 10, now: 15.001)
        XCTAssertEqual(past.mode, .lookAround)
        XCTAssertEqual(past.reason, .directionStale)
        XCTAssertNil(past.arrowDeg)

        // A direction with no timestamp is not evidence of freshness.
        let untimed = UWBSpikeFinding.declare(distanceMeters: 2, relativeAzimuthDeg: 45,
                                              azimuthSampledAt: nil, now: 15)
        XCTAssertEqual(untimed.mode, .lookAround)
        XCTAssertEqual(untimed.reason, .directionStale)
    }

    func testNonFiniteInputIsADataRefusalNotAnArrow() {
        for azimuth in [Double.nan, Double.infinity, -Double.infinity] {
            let reading = UWBSpikeFinding.declare(distanceMeters: 2, relativeAzimuthDeg: azimuth,
                                                  azimuthSampledAt: 10, now: 10)
            XCTAssertEqual(reading.mode, .lookAround, "azimuth \(azimuth)")
            XCTAssertNil(reading.arrowDeg)
        }
        for distance in [Float.nan, Float.infinity, -1] {
            let reading = UWBSpikeFinding.declare(distanceMeters: distance, relativeAzimuthDeg: 45,
                                                  azimuthSampledAt: 10, now: 10)
            XCTAssertEqual(reading.mode, .noData, "distance \(distance)")
            XCTAssertEqual(reading.reason, .uwbDistanceUnavailable)
            XCTAssertNil(reading.arrowDeg)
            XCTAssertNil(reading.distanceMeters)
        }
        XCTAssertEqual(UWBSpikeFinding.declare(distanceMeters: nil, relativeAzimuthDeg: 45,
                                               azimuthSampledAt: 10, now: 10).mode, .noData)
    }

    func testArrowDegreesStayInsideOneTurn() {
        XCTAssertEqual(UWBSpikeFinding.declare(distanceMeters: 2, relativeAzimuthDeg: -20,
                                               azimuthSampledAt: 10, now: 10).arrowDeg ?? -1,
                       340, accuracy: 0.001)
        XCTAssertEqual(UWBSpikeFinding.declare(distanceMeters: 2, relativeAzimuthDeg: 380,
                                               azimuthSampledAt: 10, now: 10).arrowDeg ?? -1,
                       20, accuracy: 0.001)
        XCTAssertEqual(UWBSpikeFinding.declare(distanceMeters: 2, relativeAzimuthDeg: 360,
                                               azimuthSampledAt: 10, now: 10).arrowDeg ?? -1,
                       0, accuracy: 0.001)
        XCTAssertEqual(UWBSpikeFinding.declare(distanceMeters: 2, relativeAzimuthDeg: 0,
                                               azimuthSampledAt: 10, now: 10).arrowDeg ?? -1,
                       0, accuracy: 0.001)
    }

    func testLabelsNeverPrintTwoDecimals() {
        // UWB-FINDING §6.6 rule 1: Apple's sample prints `Distance %.2f m` and all four mined repos do
        // the same; we are not entitled to it. One decimal, always marked approximate.
        XCTAssertEqual(UWBSpikeFinding.label(distanceMeters: 3.14159), "~3.1 m")
        XCTAssertEqual(UWBSpikeFinding.label(distanceMeters: 12.04), "~12.0 m")
        XCTAssertEqual(UWBSpikeFinding.label(distanceMeters: 0.99), UWBSpikeFinding.closestLabel)
        XCTAssertEqual(UWBSpikeFinding.label(distanceMeters: 1.0), "~1.0 m")
        XCTAssertEqual(UWBSpikeFinding.label(distanceMeters: nil), "Nearby, no direction")
        XCTAssertFalse(UWBSpikeFinding.label(distanceMeters: 3.14159).contains("3.14"))
    }

    // MARK: - Android <-> iPhone is a MUST-NOT (docs/ops/UWB-FIELD-TEST.md §2)

    func testAnAndroidStylePeerCodeNeverReachesASessionOrAnArrow() {
        // "Android <-> iPhone must never show an arrow" is the highest-severity MUST-NOT in the field kit:
        // the pair must say "direction unknown". Two independent reasons make an arrow impossible here:
        //
        // 1. An Android phone cannot mint or read an `NIDiscoveryToken` — the one both-platform codebase
        //    sets `discoveryToken = null` on Android (uwb-repos-ios.md §6.1) — so the only thing an Android
        //    peer can hand over is a string this codec refuses, before any gate exists to consult.
        // 2. Even a *token-bearing* peer that reports distance-only is gated to `directionExpected: false`,
        //    and `declare` refuses an arrow without a measured angle.
        let androidStylePayloads = [
            "linkup://pair?v=2&id=0011223344556677&n=Pixel&pk=AAAA&ik=AAAA&t=AAAA",
            "android-uwb://fira?session=42&static_sts=xyz",
            "UWB1-AAAA-BBBB-00000000",
            "uwb-spike?v=1&c=AAAA&k=00000000",
            "",
        ]
        for payload in androidStylePayloads {
            XCTAssertNotNil(failure(UWBSpikeTokenCodec.decode(payload)),
                            "an Android-style payload decoded into a token: \(payload)")
        }
        XCTAssertEqual(UWBSessionGate.decide(local: distanceCapable, peer: distanceOnly),
                       .run(directionExpected: false))
        let reading = UWBSpikeFinding.declare(distanceMeters: 3.2, relativeAzimuthDeg: nil,
                                              azimuthSampledAt: nil, now: 0)
        XCTAssertEqual(reading.mode, .lookAround)
        XCTAssertNil(reading.arrowDeg)
        XCTAssertEqual(reading.label, "~3.2 m · direction unknown")
    }

    private func failure<T>(_ result: Result<T, UWBSpikeTokenCodec.CodecError>) -> UWBSpikeTokenCodec.CodecError? {
        if case let .failure(error) = result { return error }
        return nil
    }

    // MARK: - Frozen spellings (a rename must fail here, not in the UI)

    func testReasonAndRefusalSpellingsArePinned() {
        // UWB-FINDING §6.5 / REQ-D: reason codes are frozen snake_case strings.
        XCTAssertEqual(UWBSpikeReading.Reason.ok.rawValue, "ok")
        XCTAssertEqual(UWBSpikeReading.Reason.uwbDirectionMissing.rawValue, "uwb_direction_missing")
        XCTAssertEqual(UWBSpikeReading.Reason.directionStale.rawValue, "direction_stale")
        XCTAssertEqual(UWBSpikeReading.Reason.uwbDistanceUnavailable.rawValue, "uwb_distance_unavailable")
        XCTAssertEqual(UWBSpikeReading.Reason.rangingRefused.rawValue, "ranging_refused")
        // FIND-COMPASS contract spellings: `arrow` · `look_around` · `no_data`.
        XCTAssertEqual(UWBSpikeReading.Mode.arrow.rawValue, "arrow")
        XCTAssertEqual(UWBSpikeReading.Mode.lookAround.rawValue, "look_around")
        XCTAssertEqual(UWBSpikeReading.Mode.noData.rawValue, "no_data")
        XCTAssertEqual(UWBSessionGate.Refusal.localNoPreciseDistance.rawValue, "local_no_precise_distance")
        XCTAssertEqual(UWBSessionGate.Refusal.peerNoPreciseDistance.rawValue, "peer_no_precise_distance")
    }

    func testEveryNonArrowReadingCarriesAReason() {
        // The invariant sweep UWB-FINDING REQ-C asks for: no case may be "not an arrow" with no reason.
        let cases: [UWBSpikeReading] = [
            UWBSpikeFinding.declare(distanceMeters: nil, relativeAzimuthDeg: nil, azimuthSampledAt: nil, now: 0),
            UWBSpikeFinding.declare(distanceMeters: 4, relativeAzimuthDeg: nil, azimuthSampledAt: nil, now: 0),
            UWBSpikeFinding.declare(distanceMeters: 4, relativeAzimuthDeg: 45, azimuthSampledAt: 0, now: 99),
            UWBSpikeFinding.refused(.peerNoPreciseDistance),
        ]
        for reading in cases {
            XCTAssertNotEqual(reading.mode, .arrow)
            XCTAssertNotEqual(reading.reason, .ok, "a non-arrow reading must not claim `ok`")
            XCTAssertNil(reading.arrowDeg)
        }
        // ...and every arrow carries its angle.
        let arrow = UWBSpikeFinding.declare(distanceMeters: 4, relativeAzimuthDeg: 45,
                                            azimuthSampledAt: 0, now: 0)
        XCTAssertEqual(arrow.mode, .arrow)
        XCTAssertNotNil(arrow.arrowDeg)
    }
}
