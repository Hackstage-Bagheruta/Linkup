import XCTest
@testable import LinkUp

/// Field-test flag defaults: DEBUG builds range-rate + token exchange ON when the key is unset, release stays OFF.
/// An explicit NO in UserDefaults always wins.
final class FieldTestFlagDefaultsTests: XCTestCase {
    private func freshDefaults() -> UserDefaults {
        let name = "FieldTestFlagDefaultsTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    func testReleaseDefaultForRangeRateBearingIsOff() {
        XCTAssertFalse(RangeRateBearingPolicy.releaseUnsetDefault)
    }

    func testDebugUnsetDefaultsAreOnAndExplicitNoWins() {
        let d = freshDefaults()
        XCTAssertTrue(RangeRateBearingPolicy.isEnabled(in: d))
        XCTAssertTrue(RadarUWBPolicy.isRangeExchangeEnabled(in: d))
        d.set(false, forKey: RangeRateBearingPolicy.enabledDefaultsKey)
        d.set(false, forKey: RadarUWBPolicy.rangeExchangeDefaultsKey)
        XCTAssertFalse(RangeRateBearingPolicy.isEnabled(in: d))
        XCTAssertFalse(RadarUWBPolicy.isRangeExchangeEnabled(in: d))
    }
}
