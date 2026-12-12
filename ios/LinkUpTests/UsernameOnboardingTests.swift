import Foundation
import XCTest
@testable import LinkUp

final class UsernameValidatorTests: XCTestCase {
    func testEmptyIsRejected() {
        XCTAssertEqual(UsernameValidator.validate(""), .failure(.empty))
    }

    func testWhitespaceOnlyIsRejected() {
        XCTAssertEqual(UsernameValidator.validate("   \n\t  "), .failure(.empty))
    }

    func testSurroundingWhitespaceIsTrimmed() {
        XCTAssertEqual(UsernameValidator.validate("  Ana \n"), .success("Ana"))
    }

    func testInteriorSpacesAreKept() {
        XCTAssertEqual(UsernameValidator.validate("Ana Maria"), .success("Ana Maria"))
    }

    func testControlCharactersAreRejected() {
        XCTAssertEqual(UsernameValidator.validate("Ana\nMaria"), .failure(.controlCharacters))
        XCTAssertEqual(UsernameValidator.validate("Ana\u{0007}"), .failure(.controlCharacters))
        XCTAssertEqual(UsernameValidator.validate("A\u{0000}B"), .failure(.controlCharacters))
        XCTAssertEqual(UsernameValidator.validate("A\u{007F}B"), .failure(.controlCharacters))
        XCTAssertEqual(UsernameValidator.validate("A\u{2028}B"), .failure(.controlCharacters))
    }

    func testExactly32AsciiBytesIsAccepted() {
        let name = String(repeating: "a", count: 32)
        XCTAssertEqual(UsernameValidator.validate(name), .success(name))
    }

    func testLongAsciiIsTruncatedTo32Bytes() throws {
        let name = String(repeating: "b", count: 40)
        let result = try UsernameValidator.validate(name).get()
        XCTAssertEqual(result, String(repeating: "b", count: 32))
    }

    func testMultibyteTruncationStopsAtCodePointBoundary() throws {
        // "ă" is 2 bytes in UTF-8; 17 of them = 34 bytes -> 16 fit (32 bytes).
        let name = String(repeating: "ă", count: 17)
        let result = try UsernameValidator.validate(name).get()
        XCTAssertEqual(result, String(repeating: "ă", count: 16))
        XCTAssertEqual(result.utf8.count, 32)

        // 3-byte CJK: 11 * 3 = 33 bytes -> 10 fit (30 bytes), never a partial scalar.
        let cjk = String(repeating: "音", count: 11)
        let cjkResult = try UsernameValidator.validate(cjk).get()
        XCTAssertEqual(cjkResult, String(repeating: "音", count: 10))
        XCTAssertEqual(cjkResult.utf8.count, 30)
        XCTAssertNotNil(String(data: Data(cjkResult.utf8), encoding: .utf8))
    }

    func testEmojiIsAcceptedAndTruncatedOnScalarBoundary() throws {
        XCTAssertEqual(UsernameValidator.validate("Rares 🎉"), .success("Rares 🎉"))

        // 🎶 is 4 bytes; "abc" + 8 emoji = 3 + 32 = 35 bytes -> "abc" + 7 emoji (31 bytes).
        let name = "abc" + String(repeating: "🎶", count: 8)
        let result = try UsernameValidator.validate(name).get()
        XCTAssertEqual(result, "abc" + String(repeating: "🎶", count: 7))
        XCTAssertEqual(result.utf8.count, 31)
        XCTAssertLessThanOrEqual(result.utf8.count, BLEConstants.maxDisplayNameBytes)
    }

    func testZWJEmojiSequenceIsNotTreatedAsControl() {
        // Family emoji uses U+200D (format, not control) and must be allowed.
        let family = "👨‍👩‍👧"
        XCTAssertEqual(UsernameValidator.validate(family), .success(family))
    }

    func testTruncationDoesNotLeaveTrailingWhitespace() throws {
        let name = String(repeating: "x", count: 31) + " yz"
        let result = try UsernameValidator.validate(name).get()
        XCTAssertEqual(result, String(repeating: "x", count: 31))
    }

    func testValidatedNameIsAcceptedByPeerIdentity() throws {
        let id = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let name = try UsernameValidator.validate(String(repeating: "🎶", count: 20)).get()
        XCTAssertNoThrow(try PeerIdentity(userId: id, displayName: name))
    }

    func testByteCountReflectsTrimmedInput() {
        XCTAssertEqual(UsernameValidator.byteCount("  ab  "), 2)
        XCTAssertEqual(UsernameValidator.byteCount("🎶"), 4)
    }
}

final class UsernameOnboardingPolicyTests: XCTestCase {
    private let device = "iPhone"

    func testFreshInstallShowsOnboarding() {
        XCTAssertTrue(UsernameOnboardingPolicy.shouldShowOnboarding(usernameChosen: false, savedName: nil, deviceName: device))
        XCTAssertTrue(UsernameOnboardingPolicy.shouldShowOnboarding(usernameChosen: false, savedName: "", deviceName: device))
    }

    func testLegacyFallbackNameShowsOnboarding() {
        XCTAssertTrue(UsernameOnboardingPolicy.shouldShowOnboarding(usernameChosen: false, savedName: "FestivalGoer", deviceName: device))
    }

    func testLegacyDeviceNameDefaultShowsOnboarding() {
        XCTAssertTrue(UsernameOnboardingPolicy.shouldShowOnboarding(usernameChosen: false, savedName: "iPhone", deviceName: "iPhone"))
        let longDevice = String(repeating: "D", count: 40)
        XCTAssertTrue(UsernameOnboardingPolicy.shouldShowOnboarding(
            usernameChosen: false,
            savedName: String(repeating: "D", count: 32),
            deviceName: longDevice
        ))
    }

    func testExistingRealNameSkipsOnboarding() {
        XCTAssertFalse(UsernameOnboardingPolicy.shouldShowOnboarding(usernameChosen: false, savedName: "Rares", deviceName: device))
    }

    func testFlagSetSkipsOnboardingEvenWithDefaultName() {
        XCTAssertFalse(UsernameOnboardingPolicy.shouldShowOnboarding(usernameChosen: true, savedName: nil, deviceName: device))
        XCTAssertFalse(UsernameOnboardingPolicy.shouldShowOnboarding(usernameChosen: true, savedName: "FestivalGoer", deviceName: device))
    }
}

final class AppStateUsernameOnboardingTests: XCTestCase {
    private let displayNameKey = "linkup.displayName.v1"
    private let flagKey = "linkup.usernameChosen.v1"

    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "org.linkup.tests.onboarding.\(UUID().uuidString)"
        return (try XCTUnwrap(UserDefaults(suiteName: suite)), suite)
    }

    @MainActor
    func testFreshInstallRequiresOnboardingAndCompletionPersists() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let appState = AppState(userDefaults: defaults)
        XCTAssertTrue(appState.needsUsernameOnboarding)

        XCTAssertEqual(appState.completeUsernameOnboarding("   "), .failure(.empty))
        XCTAssertTrue(appState.needsUsernameOnboarding)

        XCTAssertEqual(appState.completeUsernameOnboarding("  Ana 🎉 "), .success("Ana 🎉"))
        XCTAssertFalse(appState.needsUsernameOnboarding)
        XCTAssertEqual(appState.displayName, "Ana 🎉")
        XCTAssertEqual(defaults.string(forKey: displayNameKey), "Ana 🎉")
        XCTAssertTrue(defaults.bool(forKey: flagKey))
        guard case let .pair(qrId, qrName) = try QRPayload.decodeURI(appState.ownPairingURI) else {
            return XCTFail("Own pairing URI is not a pair payload")
        }
        XCTAssertEqual(qrId, appState.ownUserId)
        XCTAssertEqual(qrName, "Ana 🎉")

        let relaunched = AppState(userDefaults: defaults)
        XCTAssertFalse(relaunched.needsUsernameOnboarding)
        XCTAssertEqual(relaunched.displayName, "Ana 🎉")
    }

    @MainActor
    func testExistingRealNameIsMigratedWithoutOnboarding() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("Rares", forKey: displayNameKey)

        let appState = AppState(userDefaults: defaults)
        XCTAssertFalse(appState.needsUsernameOnboarding)
        XCTAssertEqual(appState.displayName, "Rares")
        XCTAssertTrue(defaults.bool(forKey: flagKey))
    }

    @MainActor
    func testLegacyDefaultNameRequiresOnboarding() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("FestivalGoer", forKey: displayNameKey)

        let appState = AppState(userDefaults: defaults)
        XCTAssertTrue(appState.needsUsernameOnboarding)
        XCTAssertFalse(defaults.bool(forKey: flagKey))
    }

    @MainActor
    func testUpdateDisplayNameRejectsInvalidAndKeepsPreviousName() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("Rares", forKey: displayNameKey)

        let appState = AppState(userDefaults: defaults)
        XCTAssertEqual(appState.updateDisplayName("Bad\nName"), .failure(.controlCharacters))
        XCTAssertEqual(appState.updateDisplayName(""), .failure(.empty))
        XCTAssertEqual(appState.displayName, "Rares")
        XCTAssertEqual(defaults.string(forKey: displayNameKey), "Rares")
    }
}
