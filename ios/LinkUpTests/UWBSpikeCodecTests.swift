#if canImport(LinkUp)
@testable import LinkUp
#endif
import XCTest

/// IOS-UWB-SPIKE (task 89220f17): the debug token codec — round trips, and every refusal.
///
/// `#if canImport(LinkUp)` is not a style choice. These two files (`UWBSpikeTokenCodec.swift`,
/// `UWBSpikeFinding.swift`) import Foundation and nothing else on purpose, so this test file also
/// compiles and runs **outside Xcode**: a plain `swift test` package that includes the three sources
/// executes every assertion below on a machine with no iOS toolchain (see
/// `docs/ops/IOS-UWB-SPIKE.md` §5). In the app's test target `canImport(LinkUp)` is true and the import
/// is exactly the one the rest of `LinkUpTests` uses.
final class UWBSpikeCodecTests: XCTestCase {
    /// A stand-in for `NSKeyedArchiver` output: archive sizes are opaque and platform-specific, so the
    /// codec is tested as a byte carrier, which is all it is.
    private func token(_ count: Int, seed: UInt8 = 0x5A) -> Data {
        Data((0..<count).map { UInt8(($0 &* 31 &+ Int(seed)) & 0xFF) })
    }

    // MARK: - Known-answer

    func testChecksumIsFNV1a32OfThePayload() {
        // FNV-1a 32 of "hello" is a published constant; pinning it proves the checksum is the stated
        // algorithm and not, say, an inverted or truncated variant that a typo test would still pass.
        XCTAssertEqual(UWBSpikeTokenCodec.checksumHex(Data("hello".utf8)), "4f9f2cab")
        XCTAssertEqual(UWBSpikeTokenCodec.checksumHex(Data()), "811c9dc5")
    }

    // MARK: - Round trips

    func testURIRoundTripPreservesEveryByte() {
        for count in [1, 2, 16, 240, UWBSpikeTokenCodec.maxTokenBytes] {
            let original = token(count)
            guard case let .success(uri) = UWBSpikeTokenCodec.encodeURI(token: original) else {
                return XCTFail("encodeURI refused a \(count)-byte token")
            }
            XCTAssertTrue(uri.hasPrefix("linkup://uwb-spike?v=1&c="), "unexpected shape: \(uri.prefix(40))")
            XCTAssertTrue(uri.contains("&k="))
            switch UWBSpikeTokenCodec.decodeURI(uri) {
            case let .success(decoded): XCTAssertEqual(decoded, original, "count \(count)")
            case let .failure(error): XCTFail("decodeURI failed for count \(count): \(error)")
            }
        }
    }

    func testManualCodeRoundTripPreservesEveryByteAndGroupsByFour() {
        for count in [1, 3, 5, 240, UWBSpikeTokenCodec.maxTokenBytes] {
            let original = token(count)
            guard case let .success(code) = UWBSpikeTokenCodec.encodeManualCode(token: original) else {
                return XCTFail("encodeManualCode refused a \(count)-byte token")
            }
            let groups = code.split(separator: "-").map(String.init)
            XCTAssertEqual(groups.first, "UWB1", "count \(count)")
            XCTAssertEqual(groups.last?.count, UWBSpikeTokenCodec.checksumLength, "checksum group, count \(count)")
            XCTAssertTrue(groups.last!.allSatisfy(\.isHexDigit))
            for group in groups[1..<(groups.count - 1)].dropLast() {
                XCTAssertEqual(group.count, UWBSpikeTokenCodec.manualGroupSize, "payload group shape, count \(count)")
            }
            switch UWBSpikeTokenCodec.decodeManualCode(code) {
            case let .success(decoded): XCTAssertEqual(decoded, original, "count \(count)")
            case let .failure(error): XCTFail("decodeManualCode failed for count \(count): \(error)")
            }
        }
    }

    func testManualCodeAcceptsLowercaseSpacesAndCrockfordConfusions() {
        let original = token(64)
        guard case let .success(code) = UWBSpikeTokenCodec.encodeManualCode(token: original) else {
            return XCTFail("encode refused")
        }
        // What a person types: lowercase, space-separated.
        let typed = code.lowercased().replacingOccurrences(of: "-", with: " ")
        switch UWBSpikeTokenCodec.decodeManualCode(typed) {
        case let .success(decoded): XCTAssertEqual(decoded, original)
        case let .failure(error): XCTFail("lowercase/space form refused: \(error)")
        }
        // Crockford folds: `i`/`l` are `1`, `o` is `0`. The code must survive a dictation slip.
        let confused = code.replacingOccurrences(of: "1", with: "i").replacingOccurrences(of: "0", with: "o")
        switch UWBSpikeTokenCodec.decodeManualCode(confused) {
        case let .success(decoded): XCTAssertEqual(decoded, original)
        case let .failure(error): XCTFail("i/l/o folding refused: \(error)")
        }
    }

    func testDecodeDispatchesOnTheSchemePrefix() {
        let original = token(32)
        guard case let .success(uri) = UWBSpikeTokenCodec.encodeURI(token: original),
              case let .success(code) = UWBSpikeTokenCodec.encodeManualCode(token: original) else {
            return XCTFail("encode refused")
        }
        XCTAssertEqual(try? UWBSpikeTokenCodec.decode(" " + uri + "\n").get(), original)
        XCTAssertEqual(try? UWBSpikeTokenCodec.decode(code).get(), original)
    }

    // MARK: - Refusals (a typo must never become a token)

    func testSingleCharacterTypoInPayloadIsRefused() {
        let original = token(64)
        guard case let .success(code) = UWBSpikeTokenCodec.encodeManualCode(token: original) else {
            return XCTFail("encode refused")
        }
        let groups = code.split(separator: "-").map(String.init)
        // Flip one payload character to a different one in the same alphabet.
        var payload = Array(groups[1])
        payload[2] = payload[2] == "A" ? "B" : "A"
        var mutated = groups
        mutated[1] = String(payload)
        let typo = mutated.joined(separator: "-")
        switch UWBSpikeTokenCodec.decodeManualCode(typo) {
        case .success: XCTFail("a one-character typo decoded into a token")
        case let .failure(error):
            // The checksum is computed over the *decoded* payload, so a flip changes `expected` and the
            // carried group no longer matches it. Either refusal is acceptable; acceptance never is.
            switch error {
            case let .checksumMismatch(expected, found):
                XCTAssertNotEqual(expected, found)
                XCTAssertEqual(found, groups.last)
            case .nonCanonicalPayload, .invalidPayload:
                break
            default:
                XCTFail("unexpected refusal: \(error)")
            }
        }
    }

    func testSingleCharacterTypoInChecksumIsRefused() {
        let original = token(48)
        guard case let .success(code) = UWBSpikeTokenCodec.encodeManualCode(token: original) else {
            return XCTFail("encode refused")
        }
        var groups = code.split(separator: "-").map(String.init)
        let checksum = groups[groups.count - 1]
        groups[groups.count - 1] = checksum == "00000000" ? "00000001" : "00000000"
        switch UWBSpikeTokenCodec.decodeManualCode(groups.joined(separator: "-")) {
        case .success: XCTFail("a wrong checksum decoded into a token")
        case let .failure(error):
            guard case .checksumMismatch = error else {
                return XCTFail("expected checksumMismatch, got \(error)")
            }
        }
    }

    func testDroppedOrAddedCharacterIsRefused() {
        let original = token(40)
        guard case let .success(code) = UWBSpikeTokenCodec.encodeManualCode(token: original) else {
            return XCTFail("encode refused")
        }
        var dropped = code
        if let dashIndex = code.lastIndex(of: "-") {
            // Drop one payload character, keeping the checksum: a truncated token must not pass.
            let payloadStart = code.index(code.startIndex, offsetBy: "UWB1-".count)
            if payloadStart < dashIndex {
                dropped.remove(at: payloadStart)
            }
        }
        switch UWBSpikeTokenCodec.decodeManualCode(dropped) {
        case .success: XCTFail("a truncated code decoded into a token")
        case .failure: break
        }

        let extended = code + "X"
        switch UWBSpikeTokenCodec.decodeManualCode(extended) {
        case .success: XCTFail("an over-long checksum group decoded into a token")
        case .failure: break
        }
    }

    func testEmptyAndMalformedInputAreRefusedNotCrashed() {
        XCTAssertEqual(failure(UWBSpikeTokenCodec.decodeURI("")), .empty)
        XCTAssertEqual(failure(UWBSpikeTokenCodec.decodeURI("   \n")), .empty)
        XCTAssertEqual(failure(UWBSpikeTokenCodec.decodeManualCode("")), .empty)
        XCTAssertEqual(failure(UWBSpikeTokenCodec.decodeManualCode("UWB1")), .malformedCode("UWB1"))
        XCTAssertEqual(failure(UWBSpikeTokenCodec.decodeManualCode("hello world")), .malformedCode("hello world"))
        // Garbage that would crash a `fatalError`-on-remote-input implementation (uwb-repos-ios.md §7.3 D10).
        XCTAssertNotNil(failure(UWBSpikeTokenCodec.decodeManualCode("UWB1-!!!!-????????")))
        XCTAssertNotNil(failure(UWBSpikeTokenCodec.decodeURI("linkup://uwb-spike?v=1&c=***&k=00000000")))
        XCTAssertNotNil(failure(UWBSpikeTokenCodec.decode("not-a-code")))
    }

    func testWrongSchemeHostVersionAndParametersAreRefused() {
        XCTAssertEqual(failure(UWBSpikeTokenCodec.decodeURI("other://uwb-spike?v=1&c=AA&k=00")),
                       .unsupportedScheme("other"))
        // A pairing code is a different host: a spike code can never be read as one, or the reverse.
        XCTAssertEqual(failure(UWBSpikeTokenCodec.decodeURI("linkup://pair?v=1&id=00&n=x")),
                       .unsupportedHost("pair"))
        XCTAssertEqual(failure(UWBSpikeTokenCodec.decodeURI("linkup://uwb-spike?v=2&c=AA&k=00")),
                       .unsupportedVersion("2"))
        XCTAssertEqual(failure(UWBSpikeTokenCodec.decodeURI("linkup://uwb-spike?v=1&c=AA")),
                       .missingParameter("k"))
        XCTAssertEqual(failure(UWBSpikeTokenCodec.decodeURI("linkup://uwb-spike?v=1&k=00")),
                       .missingParameter("c"))
        XCTAssertEqual(failure(UWBSpikeTokenCodec.decodeURI("linkup://uwb-spike?c=AA&k=00")),
                       .missingParameter("v"))
        XCTAssertEqual(failure(UWBSpikeTokenCodec.decodeURI("linkup://uwb-spike?v=1&c=AA&k=00&x=1")),
                       .unexpectedParameter("x"))
        XCTAssertEqual(failure(UWBSpikeTokenCodec.decodeURI("linkup://uwb-spike?v=1&v=1&c=AA&k=00")),
                       .malformedCode("linkup://uwb-spike?v=1&v=1&c=AA&k=00"))
        XCTAssertEqual(failure(UWBSpikeTokenCodec.decodeURI("linkup://uwb-spike")),
                       .malformedCode("linkup://uwb-spike"))
        XCTAssertEqual(failure(UWBSpikeTokenCodec.decodeURI("uwb-spike?v=1&c=AA&k=00")),
                       .malformedCode("uwb-spike?v=1&c=AA&k=00"))
    }

    func testNonCanonicalBase64URLIsRefused() {
        let original = token(9)
        guard case let .success(uri) = UWBSpikeTokenCodec.encodeURI(token: original) else {
            return XCTFail("encode refused")
        }
        // `+` and `/` are the standard-alphabet leftovers that base64url must never carry.
        let standard = uri.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        if standard != uri {
            XCTAssertNotNil(failure(UWBSpikeTokenCodec.decodeURI(standard)))
        }
        XCTAssertNotNil(failure(UWBSpikeTokenCodec.decodeURI(uri + "=")))
    }

    func testSizeCeilingIsRefusedRatherThanTruncated() {
        // The carrier refuses rather than truncates: a truncated token would decode into a *different* token.
        let tooLarge = token(UWBSpikeTokenCodec.maxTokenBytes + 1)
        XCTAssertEqual(failure(UWBSpikeTokenCodec.encodeURI(token: tooLarge)),
                       .tokenTooLarge(UWBSpikeTokenCodec.maxTokenBytes + 1))
        XCTAssertEqual(failure(UWBSpikeTokenCodec.encodeManualCode(token: tooLarge)),
                       .tokenTooLarge(UWBSpikeTokenCodec.maxTokenBytes + 1))
        XCTAssertEqual(failure(UWBSpikeTokenCodec.encodeURI(token: Data())),
                       .invalidPayload("empty token"))
        XCTAssertEqual(failure(UWBSpikeTokenCodec.encodeManualCode(token: Data())),
                       .invalidPayload("empty token"))
        // Exactly at the ceiling is still offered.
        guard case .success = UWBSpikeTokenCodec.encodeURI(token: token(UWBSpikeTokenCodec.maxTokenBytes)) else {
            return XCTFail("a token at the carrier limit must be offered")
        }
    }

    func testATokenOverTheParkedRangeCapIsStillCarriedAndReported() {
        // UWB-FINDING §3.1's `≤ 420` is a property of the parked RANGE frame, not of this debug carrier: if the
        // carrier refused it, the field test that measures whether the cap binds could never run. So a 500-byte
        // token is carried, round-trips byte for byte, and only *reports* that it would not fit a RANGE frame.
        let overCap = token(UWBSpikeTokenCodec.rangeFrameCapBytes + 80)
        XCTAssertFalse(UWBSpikeTokenCodec.fitsRangeFrame(overCap))
        guard case let .success(uri) = UWBSpikeTokenCodec.encodeURI(token: overCap) else {
            return XCTFail("a 500-byte token must still be offered by the debug carrier")
        }
        XCTAssertEqual(try? UWBSpikeTokenCodec.decodeURI(uri).get(), overCap)
        // ...and the cap itself is exact at its boundary.
        XCTAssertTrue(UWBSpikeTokenCodec.fitsRangeFrame(token(UWBSpikeTokenCodec.rangeFrameCapBytes)))
        XCTAssertFalse(UWBSpikeTokenCodec.fitsRangeFrame(token(UWBSpikeTokenCodec.rangeFrameCapBytes + 1)))
    }

    // MARK: - Helpers

    private func failure<T>(_ result: Result<T, UWBSpikeTokenCodec.CodecError>) -> UWBSpikeTokenCodec.CodecError? {
        if case let .failure(error) = result { return error }
        return nil
    }
}
