import Foundation
import XCTest
#if canImport(LinkUp)
@testable import LinkUp
#endif

/// UWB-FIND-TOKEN (task 9f2d80e4, human lead 2026-12-13): the `RANGE` (0x08) carrier that moves an
/// `NIDiscoveryToken` between two iPhones over the LinkUp BLE link, the refusal paths that keep a bad token from
/// ever reaching `NISession`, and the honest `±σ` wedge that decides whether Find may draw an arrow at all.
///
/// Runs without Xcode via `tools/ios/uwb_spike_pure_tests.sh` (Swift 6.3.2 on Linux): everything here is
/// Foundation-only product code. What it cannot prove is listed in `docs/ops/IOS-UWB-SPIKE.md` §7a — a real
/// `NISession`, a real `CBPeripheral`, and the two-phone measurement.
final class UWBFindTokenTests: XCTestCase {
    private let friendA = Data([0xA1, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])
    private let friendB = Data([0xB1, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])
    private let stranger = Data([0xC1, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])
    private let nonce = UUID(uuidString: "00010203-0405-0607-0809-0A0B0C0D0E0F")!

    // MARK: - Carrier round trip

    func testCarrierRoundTripsOneToken() throws {
        let token = archivedToken(bytes: 120)
        let carriers = try UWBRangeTokenFrame.encode(kind: .request,
                                                     nonce: UWBRangeTokenExchange.nonceData(from: nonce),
                                                     token: token)
        XCTAssertEqual(carriers.count, 1)
        XCTAssertEqual(carriers[0].count, UWBRangeCarrier.headerBytes + token.count)
        // Nothing but the token rides this frame: no distance, no bearing, no position.
        let decoded = try UWBRangeTokenFrame.decode(carriers)
        XCTAssertEqual(decoded.kind, .request)
        XCTAssertEqual(decoded.nonce, UWBRangeTokenExchange.nonceData(from: nonce))
        XCTAssertEqual(decoded.token, token)
    }

    func testCarrierStartsWithTheParkedRangeTypeByte() throws {
        let carrier = try UWBRangeTokenFrame.encode(kind: .response,
                                                   nonce: UWBRangeTokenExchange.nonceData(from: nonce),
                                                   token: archivedToken(bytes: 8))[0]
        XCTAssertEqual(carrier[carrier.startIndex], 0x08)
        XCTAssertEqual(carrier[carrier.startIndex + 1], UWBRangeCarrier.version)
        XCTAssertEqual(carrier[carrier.startIndex + 2], UWBRangeCarrier.Kind.response.rawValue)
        XCTAssertTrue(UWBRangeCarrier.looksLikeCarrier(carrier))
        // An ordinary LinkUp frame (MSG = 0x01) is never mistaken for a carrier; neither is a short blob.
        XCTAssertFalse(UWBRangeCarrier.looksLikeCarrier(Data([0x01, 0x01, 0x01, 0x01])))
        XCTAssertFalse(UWBRangeCarrier.looksLikeCarrier(Data([0x08])))
    }

    func testSizeSafetyAtThe420ByteCapAndBeyond() throws {
        // The parked RANGE cap is 420 B (docs/spec/UWB-FINDING.md §3.1): one carrier, one chunk group.
        let atCap = try UWBRangeTokenFrame.encode(kind: .request,
                                                 nonce: UWBRangeTokenExchange.nonceData(from: nonce),
                                                 token: archivedToken(bytes: 420))
        XCTAssertEqual(atCap.count, 1)
        XCTAssertLessThanOrEqual(atCap[0].count, UWBRangeCarrier.maxCarrierBytes)
        XCTAssertEqual(try UWBRangeTokenFrame.decode(atCap).token.count, 420)

        // A token past the cap still fits the BLE frame limit because it is chunked into carriers.
        let big = archivedToken(bytes: 1000)
        let chunked = try UWBRangeTokenFrame.encode(kind: .request,
                                                    nonce: UWBRangeTokenExchange.nonceData(from: nonce),
                                                    token: big)
        XCTAssertEqual(chunked.count, 3) // 488 + 488 + 24 payload bytes
        for carrier in chunked {
            XCTAssertLessThanOrEqual(carrier.count, UWBRangeCarrier.maxCarrierBytes)
            XCTAssertLessThanOrEqual(carrier.count, 512) // LinkUpBLEManager.maxFrameBytes
        }
        XCTAssertEqual(try UWBRangeTokenFrame.decode(chunked).token, big)
    }

    func testChunkedCarriersReassembleOutOfOrder() throws {
        let token = archivedToken(bytes: 700)
        let carriers = try UWBRangeTokenFrame.encode(kind: .request,
                                                    nonce: UWBRangeTokenExchange.nonceData(from: nonce),
                                                    token: token)
        XCTAssertEqual(carriers.count, 2)
        let shuffled = [carriers[1], carriers[0]]
        XCTAssertEqual(try UWBRangeTokenFrame.decode(shuffled).token, token)
    }

    func testCarrierRefusesMalformedSets() {
        let nonceBytes = UWBRangeTokenExchange.nonceData(from: nonce)
        let good = try! UWBRangeTokenFrame.encode(kind: .request, nonce: nonceBytes, token: archivedToken(bytes: 40))[0]

        XCTAssertThrowsError(try UWBRangeTokenFrame.decode([Data(good.prefix(10))])) {
            XCTAssertEqual($0 as? UWBRangeTokenFrameError, .truncated(10))
        }
        var badVersion = good
        badVersion[1] = 0x09
        XCTAssertThrowsError(try UWBRangeTokenFrame.decode([badVersion])) {
            XCTAssertEqual($0 as? UWBRangeTokenFrameError, .badVersion(0x09))
        }
        var badKind = good
        badKind[2] = 0x7F
        XCTAssertThrowsError(try UWBRangeTokenFrame.decode([badKind])) {
            XCTAssertEqual($0 as? UWBRangeTokenFrameError, .badKind(0x7F))
        }
        var flags = good
        flags[3] = 0x01
        XCTAssertThrowsError(try UWBRangeTokenFrame.decode([flags])) {
            XCTAssertEqual($0 as? UWBRangeTokenFrameError, .reservedFlagsSet(0x01))
        }
        var wrongLength = good
        wrongLength[23] = UInt8((wrongLength[23] &+ 1) & 0xFF)
        XCTAssertThrowsError(try UWBRangeTokenFrame.decode([wrongLength])) {
            XCTAssertEqual($0 as? UWBRangeTokenFrameError, .lengthMismatch(expected: 41, actual: 40))
        }
        // Two chunks that claim different nonces cannot be one token.
        let other = try! UWBRangeTokenFrame.encode(kind: .request,
                                                  nonce: UWBRangeTokenExchange.nonceData(from: UUID()),
                                                  token: archivedToken(bytes: 600))
        XCTAssertThrowsError(try UWBRangeTokenFrame.decode([good, other[0]])) {
            XCTAssertEqual($0 as? UWBRangeTokenFrameError, .inconsistentChunks)
        }
        // An empty token is not a token.
        XCTAssertThrowsError(try UWBRangeTokenFrame.encode(kind: .request, nonce: nonceBytes, token: Data())) {
            XCTAssertEqual($0 as? UWBRangeTokenFrameError, .emptyToken)
        }
        XCTAssertThrowsError(try UWBRangeTokenFrame.encode(kind: .request,
                                                          nonce: Data(repeating: 0, count: 4),
                                                          token: archivedToken(bytes: 8))) {
            XCTAssertEqual($0 as? UWBRangeTokenFrameError, .badNonce(4))
        }
        // Not a carrier at all.
        XCTAssertThrowsError(try UWBRangeTokenFrame.decode([Data(repeating: 0x01, count: 40)])) {
            XCTAssertEqual($0 as? UWBRangeTokenFrameError, .notACarrier)
        }
    }

    // MARK: - Refusal paths

    @MainActor
    func testRefusesToAskWithoutATokenOfItsOwn() async {
        let exchange = makeExchange()
        let request = RangingExchangeRequest(friendID: friendA, mode: PrecisionRanging.mode, nonce: nonce,
                                             localToken: Data())
        await assertRefusal(.noToken) { _ = try await exchange.exchangeToken(request) }
        XCTAssertEqual(exchange.lastRefusal, .noToken)
    }

    @MainActor
    func testRefusesAnUnpairedPeer() async {
        let exchange = makeExchange(isPaired: { $0 == self.friendA })
        let request = RangingExchangeRequest(friendID: stranger, mode: PrecisionRanging.mode, nonce: nonce,
                                             localToken: archivedToken(bytes: 100))
        await assertRefusal(.unpairedPeer) { _ = try await exchange.exchangeToken(request) }
    }

    @MainActor
    func testRefusesWhenTheTransportCannotQueue() async {
        let exchange = UWBRangeTokenExchange(isPaired: { _ in true }, send: { _, _ in false },
                                             responseWindowSec: 0.2)
        let request = RangingExchangeRequest(friendID: friendA, mode: PrecisionRanging.mode, nonce: nonce,
                                             localToken: archivedToken(bytes: 100))
        await assertRefusal(.noTransport) { _ = try await exchange.exchangeToken(request) }
    }

    /// The peer never minted a token: the request is deferred and the asking side times out. This is the "no token"
    /// path a broken two-phone handoff actually produces, and it must refuse rather than run a session with nothing.
    @MainActor
    func testTimesOutWhenThePeerHasNoTokenYet() async {
        let transport = LoopbackTransport()
        let a = transport.register(friendID: friendA, isPaired: true, responseWindowSec: 0.2)
        let b = transport.register(friendID: friendB, isPaired: true)
        let request = RangingExchangeRequest(friendID: friendB, mode: PrecisionRanging.mode, nonce: nonce,
                                             localToken: archivedToken(bytes: 100))
        // `b` never announces a token, so it can only defer.
        await assertRefusal(.timedOut) { _ = try await a.exchangeToken(request) }
        XCTAssertEqual(b.lastRefusal, .noLocalTokenYet)
    }

    @MainActor
    func testAnswersAPeerRequestOnceItsLocalTokenIsAnnounced() async throws {
        let transport = LoopbackTransport()
        let a = transport.register(friendID: friendA, isPaired: true)
        let b = transport.register(friendID: friendB, isPaired: true)
        let tokenB = archivedToken(bytes: 200)
        let requestA = RangingExchangeRequest(friendID: friendB, mode: PrecisionRanging.mode, nonce: nonce,
                                              localToken: archivedToken(bytes: 100))
        let tokenA = requestA.localToken

        async let replyA = a.exchangeToken(requestA)
        // The ordering a real two-phone handoff has: B's own `start()` mints its token a moment later.
        try await Task.sleep(nanoseconds: 150_000_000)
        b.announce(localToken: tokenB, for: friendA)

        let reply = try await replyA
        XCTAssertEqual(reply.peerToken, tokenB)
        XCTAssertEqual(reply.friendID, friendB)
        XCTAssertEqual(reply.nonce, nonce)
        XCTAssertEqual(reply.mode, PrecisionRanging.mode)
        XCTAssertTrue(reply.peerConsented)
        XCTAssertEqual(a.responsesAccepted, 1)
        XCTAssertEqual(b.requestsAnswered, 1)
        XCTAssertNotEqual(reply.peerToken, tokenA)
    }

    @MainActor
    func testTwoPhonesExchangeBothTokensOverTheCarrierPath() async throws {
        let transport = LoopbackTransport()
        let a = transport.register(friendID: friendA, isPaired: true)
        let b = transport.register(friendID: friendB, isPaired: true)
        let requestA = RangingExchangeRequest(friendID: friendB, mode: PrecisionRanging.mode, nonce: nonce,
                                              localToken: archivedToken(bytes: 300))
        let requestB = RangingExchangeRequest(friendID: friendA, mode: PrecisionRanging.mode, nonce: UUID(),
                                              localToken: archivedToken(bytes: 260))
        async let replyA = a.exchangeToken(requestA)
        async let replyB = b.exchangeToken(requestB)
        let (forA, forB) = try await (replyA, replyB)
        XCTAssertEqual(forA.peerToken, requestB.localToken)
        XCTAssertEqual(forB.peerToken, requestA.localToken)
        XCTAssertEqual(forA.nonce, nonce)
        XCTAssertEqual(forB.nonce, requestB.nonce)
    }

    @MainActor
    func testRefusesAResponseForANonceItNeverAsked() async {
        let transport = LoopbackTransport()
        let a = transport.register(friendID: friendA, isPaired: true)
        let response = try! UWBRangeTokenFrame.encode(kind: .response,
                                                     nonce: UWBRangeTokenExchange.nonceData(from: UUID()),
                                                     token: archivedToken(bytes: 60))[0]
        let outcome = a.accept(response, from: friendB)
        XCTAssertEqual(outcome, .refused(.staleToken, peer: friendB))
    }

    @MainActor
    func testRefusesAResponseFromTheWrongPeer() async throws {
        let transport = LoopbackTransport()
        let a = transport.register(friendID: friendA, isPaired: true)
        _ = transport.register(friendID: friendB, isPaired: true)
        let request = RangingExchangeRequest(friendID: friendB, mode: PrecisionRanging.mode, nonce: nonce,
                                             localToken: archivedToken(bytes: 100))
        let asking = Task { try await a.exchangeToken(request) }
        try await Task.sleep(nanoseconds: 50_000_000)
        // The answer carries the right nonce but comes from a third phone.
        let response = try UWBRangeTokenFrame.encode(kind: .response,
                                                    nonce: UWBRangeTokenExchange.nonceData(from: nonce),
                                                    token: archivedToken(bytes: 60))[0]
        XCTAssertEqual(a.accept(response, from: stranger), .refused(.wrongPeer, peer: stranger))
        await assertRefusal(.wrongPeer) { _ = try await asking.value }
    }

    @MainActor
    func testRefusesAStaleResponseAfterTheWindow() async throws {
        let transport = LoopbackTransport()
        let a = transport.register(friendID: friendA, isPaired: true, responseWindowSec: 0.2)
        _ = transport.register(friendID: friendB, isPaired: true)
        let request = RangingExchangeRequest(friendID: friendB, mode: PrecisionRanging.mode, nonce: nonce,
                                             localToken: archivedToken(bytes: 100))
        let asking = Task { try await a.exchangeToken(request) }
        // Past the window the request is dead: the answer must not resurrect it.
        try await Task.sleep(nanoseconds: 400_000_000)
        let response = try UWBRangeTokenFrame.encode(kind: .response,
                                                    nonce: UWBRangeTokenExchange.nonceData(from: nonce),
                                                    token: archivedToken(bytes: 60))[0]
        let outcome = a.accept(response, from: friendB)
        XCTAssertEqual(outcome, .refused(.staleToken, peer: friendB))
        await assertRefusal(.timedOut) { _ = try await asking.value }
    }

    @MainActor
    func testRefusesAReplayedRequestNonceWithDifferentBytes() async {
        let transport = LoopbackTransport()
        _ = transport.register(friendID: friendA, isPaired: true)
        let b = transport.register(friendID: friendB, isPaired: true)
        b.announce(localToken: archivedToken(bytes: 90), for: friendA)
        let first = try! UWBRangeTokenFrame.encode(kind: .request,
                                                   nonce: UWBRangeTokenExchange.nonceData(from: nonce),
                                                   token: archivedToken(bytes: 40))[0]
        let replay = try! UWBRangeTokenFrame.encode(kind: .request,
                                                    nonce: UWBRangeTokenExchange.nonceData(from: nonce),
                                                    token: archivedToken(bytes: 41))[0]
        guard case .replied = b.accept(first, from: friendA) else {
            return XCTFail("the first request must be answered")
        }
        XCTAssertEqual(b.accept(replay, from: friendA), .refused(.replayedNonce, peer: friendA))
    }

    @MainActor
    func testRefusesItsOwnTokenEchoedBack() async throws {
        let transport = LoopbackTransport()
        let a = transport.register(friendID: friendA, isPaired: true)
        _ = transport.register(friendID: friendB, isPaired: true)
        let token = archivedToken(bytes: 100)
        let request = RangingExchangeRequest(friendID: friendB, mode: PrecisionRanging.mode, nonce: nonce,
                                             localToken: token)
        let asking = Task { try await a.exchangeToken(request) }
        try await Task.sleep(nanoseconds: 50_000_000)
        let echoed = try UWBRangeTokenFrame.encode(kind: .response,
                                                  nonce: UWBRangeTokenExchange.nonceData(from: nonce),
                                                  token: token)[0]
        XCTAssertEqual(a.accept(echoed, from: friendB), .refused(.selfToken, peer: friendB))
        await assertRefusal(.selfToken) { _ = try await asking.value }
    }

    @MainActor
    func testRefusesAnUnidentifiedSenderAndIgnoresForeignBytes() {
        let transport = LoopbackTransport()
        _ = transport.register(friendID: friendA, isPaired: true)
        let b = transport.register(friendID: friendB, isPaired: true)
        b.announce(localToken: archivedToken(bytes: 90), for: friendA)
        let request = try! UWBRangeTokenFrame.encode(kind: .request,
                                                    nonce: UWBRangeTokenExchange.nonceData(from: nonce),
                                                    token: archivedToken(bytes: 40))[0]
        // UWB-RANGE-STALE-TOKEN: an unattributable carrier is `unknownPeer`, not `wrongPeer`. The old assertion here
        // is exactly the conflation the field log suffered: "the transport could not name this link" printed as "the
        // wrong phone answered". `wrongPeer` now means a phone we can NAME and that is not a friend.
        XCTAssertEqual(b.accept(request, from: nil), .refused(.unknownPeer, peer: nil))
        // A message frame is handed back untouched: the ordinary path must still see it.
        XCTAssertEqual(b.accept(Data([0x01, 0x01, 0x02, 0x03]), from: friendA), .notACarrier)
    }

    @MainActor
    func testRefusesAnUnpairedSender() {
        let transport = LoopbackTransport()
        _ = transport.register(friendID: friendA, isPaired: true)
        let b = transport.register(friendID: friendB, isPaired: { $0 == self.friendA })
        b.announce(localToken: archivedToken(bytes: 90), for: friendA)
        let request = try! UWBRangeTokenFrame.encode(kind: .request,
                                                    nonce: UWBRangeTokenExchange.nonceData(from: nonce),
                                                    token: archivedToken(bytes: 40))[0]
        XCTAssertEqual(b.accept(request, from: stranger), .refused(.wrongPeer, peer: stranger))
    }

    // MARK: - The point of all this: startFind() stops being inert

    @MainActor
    func testPrerangingStaysInertWithoutAnExchange() async {
        // The bug alex-claude field-calibrated: `exchange: nil` in AppState means NI never starts.
        let native = FakePeerRanging(token: archivedToken(bytes: 16))
        let ranging = PrecisionRanging(native: native, exchange: nil, enabled: true)
        ranging.setConsent(true, for: friendA)
        await ranging.start(friendID: friendA, ignoringFlag: true)
        XCTAssertEqual(native.prepareCount, 0)
        XCTAssertEqual(ranging.state, .bluetooth)
        XCTAssertFalse(ranging.isExchangeAvailable)
    }

    @MainActor
    func testPrerangingReachesPrecisionWithTheCarrierExchange() async throws {
        let transport = LoopbackTransport()
        let nativeA = FakePeerRanging(token: archivedToken(bytes: 24))
        let nativeB = FakePeerRanging(token: archivedToken(bytes: 25))
        let exchangeA = transport.register(friendID: friendA, isPaired: true)
        let exchangeB = transport.register(friendID: friendB, isPaired: true)
        let rangingA = PrecisionRanging(native: nativeA, exchange: exchangeA, enabled: true)
        let rangingB = PrecisionRanging(native: nativeB, exchange: exchangeB, enabled: true)
        rangingA.onLocalToken = { friend, token in exchangeA.announce(localToken: token, for: friend) }
        rangingB.onLocalToken = { friend, token in exchangeB.announce(localToken: token, for: friend) }
        rangingA.setConsent(true, for: friendB)
        rangingB.setConsent(true, for: friendA)

        async let startA: Void = rangingA.start(friendID: friendB, ignoringFlag: true)
        async let startB: Void = rangingB.start(friendID: friendA, ignoringFlag: true)
        _ = await (startA, startB)
        // Both sides now hold the other's token and have been `run`.
        XCTAssertEqual(nativeA.startedWith, nativeB.token)
        XCTAssertEqual(nativeB.startedWith, nativeA.token)
        XCTAssertNotNil(nativeA.startedWith)

        nativeA.emit(distanceMeters: 3.2, direction: SIMD3<Float>(0, 1, 0))
        nativeB.emit(distanceMeters: 3.2, direction: SIMD3<Float>(0, 1, 0))
        XCTAssertEqual(rangingA.state, .precision)
        XCTAssertEqual(rangingB.state, .precision)
        XCTAssertEqual(rangingA.selectedFriend, friendB)
        XCTAssertNotNil(rangingA.estimate(for: friendB))
    }

    // MARK: - Honest bearing, and the ≤25° wedge

    @MainActor
    func testNoArrowWhenTheSigmaIsWiderThan25Degrees() throws {
        // A 40° sigma is a real geometry: the peer is high enough that the 45° pitch assumption swings the azimuth.
        let plot = try XCTUnwrap(UWBFindFeed.plot(bearingDeg: 90, distanceM: 4, bearingSigmaDeg: 40))
        XCTAssertEqual(FindCompass.wedgeDeg(plot) ?? -1, 40, accuracy: 0.1)
        let first = FindCompass.step(plot: plot, headingDeg: 0, headingAccuracyDeg: 5, prev: .init(), now: 10)
        let second = FindCompass.step(plot: plot, headingDeg: 0, headingAccuracyDeg: 5, prev: first.state, now: 11)
        XCTAssertEqual(second.mode, .lookAround)
        XCTAssertNil(second.arrowDeg)
        XCTAssertNil(second.wedgeDeg)
        // The distance is still honest — only the direction is refused. `u = d·tan(40°) = 3.4 m`, so the #9044
        // band rule reads the upper bound (`d + u = 7.4 m`) and says "nearby" rather than inventing a measurement.
        XCTAssertEqual(second.distanceText, "nearby")
    }

    @MainActor
    func testArrowWhenTheSigmaIsNarrow() throws {
        let plot = try XCTUnwrap(UWBFindFeed.plot(bearingDeg: 90, distanceM: 4, bearingSigmaDeg: 6))
        XCTAssertEqual(FindCompass.wedgeDeg(plot) ?? -1, 6, accuracy: 0.05)
        var state = FindCompass.State()
        var out = FindCompass.step(plot: plot, headingDeg: 0, headingAccuracyDeg: 5, prev: state, now: 10)
        XCTAssertEqual(out.mode, .lookAround) // one tick is not evidence (arrowEnterTicks = 2)
        state = out.state
        out = FindCompass.step(plot: plot, headingDeg: 0, headingAccuracyDeg: 5, prev: state, now: 11)
        XCTAssertEqual(out.mode, .arrow)
        XCTAssertEqual(out.arrowDeg ?? -1, 90, accuracy: 0.01)
        XCTAssertEqual(out.wedgeDeg ?? -1, 6, accuracy: 0.05)
    }

    func testBearingSigmaGrowsAsThePeerMovesOverhead() throws {
        // Level with the phone: a pitch error barely rotates the azimuth.
        let level = try XCTUnwrap(UWBBearingSigma.degrees(from: SIMD3<Float>(0, 1, 0)))
        XCTAssertEqual(level, UWBBearingSigma.minimumDegrees, accuracy: 0.001)
        // Straight overhead: the horizontal projection collapses and the azimuth is undefined inside the band.
        let overhead = try XCTUnwrap(UWBBearingSigma.degrees(from: SIMD3<Float>(0.02, 0.0, 0.0)))
        XCTAssertEqual(overhead, UWBBearingSigma.maximumDegrees, accuracy: 0.001)
        // Somewhere between: monotone, and still inside the band the wedge rule accepts.
        let between = try XCTUnwrap(UWBBearingSigma.degrees(from: SIMD3<Float>(0.5, 0.7, 0.5)))
        XCTAssertGreaterThan(between, level)
        XCTAssertLessThan(between, overhead)
        XCTAssertNil(UWBBearingSigma.degrees(from: SIMD3<Float>(.nan, 0, 0)))
    }

    func testADistanceOnlyFixNeverPoints() throws {
        let plot = try XCTUnwrap(UWBFindFeed.plot(bearingDeg: .nan, distanceM: 5, bearingSigmaDeg: 5))
        XCTAssertFalse(plot.bearingKnown)
        XCTAssertEqual(plot.distanceM, 5)
        let out = FindCompass.step(plot: plot, headingDeg: 0, headingAccuracyDeg: 5, prev: .init(), now: 1)
        XCTAssertEqual(out.mode, .lookAround)
        XCTAssertNil(out.arrowDeg)
    }

    func testTheHaloMakesTheWedgeEqualTheSigma() {
        for sigma in [3.0, 8.0, 15.0, 24.9] {
            for distance in [0.5, 2.0, 9.0, 40.0] {
                let halo = UWBFindFeed.haloMeters(distanceM: distance, bearingSigmaDeg: sigma)
                let wedge = FindCompass.wedgeDeg(FindCompass.PlotInput(kind: .point, bearingDeg: 10,
                                                                       bearingKnown: true, distanceM: distance,
                                                                       haloM: halo))
                XCTAssertEqual(wedge ?? -1, sigma, accuracy: 0.101,
                               "sigma \(sigma) at \(distance) m must read back as the same wedge")
            }
        }
    }

    func testUWBFeedsFindOnlyForTheLivePeerFindIsOpenFor() {
        XCTAssertTrue(UWBFindFeed.admits(fixFriendID: friendA, activePeerID: friendA, findFriendID: friendA))
        // Find is open for another friend.
        XCTAssertFalse(UWBFindFeed.admits(fixFriendID: friendA, activePeerID: friendA, findFriendID: friendB))
        // The fix belongs to a friend this phone is not ranging.
        XCTAssertFalse(UWBFindFeed.admits(fixFriendID: friendA, activePeerID: friendB, findFriendID: friendA))
        // Find is closed, or no NI peer at all.
        XCTAssertFalse(UWBFindFeed.admits(fixFriendID: friendA, activePeerID: friendA, findFriendID: nil))
        XCTAssertFalse(UWBFindFeed.admits(fixFriendID: friendA, activePeerID: nil, findFriendID: friendA))
    }

    // MARK: - The Release path stays untouched

    /// The token path must not exist outside `#if DEBUG`. This is the same claim `tools/release_leak_sweep.py`
    /// makes for the demo material, applied to UWB: a Release build has no `RANGE` carrier, no carrier sender and
    /// no exchange flag to turn on.
    ///
    /// The repo root comes from `LINKUP_REPO_ROOT` (set by `tools/ios/uwb_spike_pure_tests.sh`) or from this
    /// file's own path in the Xcode checkout.
    func testReleaseSourcesCarryNoTokenPath() throws {
        let root = try repoRoot()
        let sources = try swiftSources(under: root.appendingPathComponent("ios/LinkUp"))
        XCTAssertGreaterThan(sources.count, 50, "expected the iOS product sources under \(root.path)")

        let markers = [
            "UWBRangeCarrier", "UWBRangeTokenFrame", "UWBRangeTokenExchange", "UWBRangeTokenAccept",
            "UWBRangeTokenRefusal", "sendDebugRangeCarrier", "onDebugRangeCarrier",
            "isRangeExchangeEnabled", "rangeExchangeDefaultsKey", "uwbRangeExchange", "uwbTokenExchangeLog",
        ]
        for file in sources {
            let text = try String(contentsOf: file, encoding: .utf8)
            var debugDepth = 0
            var stack: [Bool] = []
            for (lineNumber, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("#if") {
                    let isDebug = trimmed.contains("DEBUG")
                    stack.append(isDebug)
                    debugDepth = stack.filter { $0 }.count
                    continue
                }
                if trimmed.hasPrefix("#elseif") {
                    if !stack.isEmpty { stack[stack.count - 1] = trimmed.contains("DEBUG") }
                    debugDepth = stack.filter { $0 }.count
                    continue
                }
                if trimmed.hasPrefix("#else") {
                    if !stack.isEmpty { stack[stack.count - 1] = false }
                    debugDepth = stack.filter { $0 }.count
                    continue
                }
                if trimmed.hasPrefix("#endif") {
                    if !stack.isEmpty { stack.removeLast() }
                    debugDepth = stack.filter { $0 }.count
                    continue
                }
                guard debugDepth == 0 else { continue }
                for marker in markers where line.contains(marker) {
                    XCTFail("\(file.lastPathComponent):\(lineNumber + 1) mentions \(marker) outside #if DEBUG")
                }
            }
        }
    }

    /// `0x08` must stay an unknown type in the shipped `FrameType`: no new case, no new arm, no new payload.
    func testShippedFrameTypeListHasNoRangeCarrier() throws {
        let root = try repoRoot()
        let codec = try String(contentsOf: root.appendingPathComponent("ios/LinkUp/Protocol/FrameCodec.swift"),
                               encoding: .utf8)
        XCTAssertFalse(codec.contains("0x08"), "FrameCodec must not learn a RANGE (0x08) type")
        XCTAssertFalse(codec.contains("case range"), "FrameType must keep its seven shipped cases")
    }

    // MARK: - UWB-RANGE-STALE-TOKEN: deferred answered, stale named, wrongPeer un-conflated

    /// A mutable clock the exchange reads, so a window can be *crossed* in a test instead of slept through.
    private final class FakeClock {
        var now: TimeInterval = 1_000
        func advance(_ seconds: TimeInterval) { now += seconds }
    }

    /// An exchange wired to a captured send list and a controllable clock.
    @MainActor
    private func makeTimedExchange(_ clock: FakeClock,
                                   isPaired: @escaping (Data) -> Bool = { _ in true },
                                   sent: @escaping (Data) -> Void = { _ in }) -> UWBRangeTokenExchange {
        UWBRangeTokenExchange(
            isPaired: isPaired,
            send: { carrier, _ in sent(carrier); return true },
            responseWindowSec: 8,
            requestWindowSec: 10,
            localTokenMaxAgeSec: 30,
            clock: { clock.now },
            pause: { try await Task.sleep(nanoseconds: 1_000_000) }
        )
    }

    /// The mint-then-answer race, lost: our token appears AFTER the request's 10 s window. The request is not
    /// `wrongPeer` (nobody was wrong) and it is not `noLocalTokenYet` any more either — it is a request that was
    /// asked and never answered in time, which is what `staleToken` means.
    ///
    /// RED on the pre-fix tree: `lastRefusal` stayed `noLocalTokenYet` and the deferred request was silently dropped
    /// by `announce`, so the field log had no line at all for it.
    @MainActor
    func testADeferredRequestThatLosesTheMintRaceIsRefusedAsStaleToken() throws {
        let clock = FakeClock()
        var sentCarriers: [Data] = []
        let exchange = makeTimedExchange(clock, sent: { sentCarriers.append($0) })

        let outcome = exchange.accept(try requestCarrier(nonce: nonce, token: archivedToken(bytes: 90)), from: friendA)
        XCTAssertEqual(outcome, .deferred(peer: friendA))
        XCTAssertEqual(exchange.lastRefusal, .noLocalTokenYet)

        clock.advance(11)                       // past `requestWindowSec`
        exchange.announce(localToken: archivedToken(bytes: 200), for: friendA)

        XCTAssertEqual(exchange.lastRefusal, .staleToken)
        XCTAssertEqual(exchange.requestsAnswered, 0, "a request that expired must not be answered late")
        XCTAssertTrue(sentCarriers.isEmpty, "nothing may go on the wire for an expired request")
    }

    /// We hold a token, but it was minted for ANOTHER friend: it cannot answer this request and never will. Pre-fix
    /// the request was parked as "no local token yet" — a lie — and the peer watched its window close.
    ///
    /// RED on the pre-fix tree: outcome was `.deferred(peer:)` and `lastRefusal` was `noLocalTokenYet`.
    @MainActor
    func testARequestOnlyAnswerableWithAnotherFriendsTokenIsRefusedAsStaleToken() throws {
        let clock = FakeClock()
        let exchange = makeTimedExchange(clock)
        exchange.announce(localToken: archivedToken(bytes: 220), for: friendB)

        let outcome = exchange.accept(try requestCarrier(nonce: nonce, token: archivedToken(bytes: 90)), from: friendA)

        XCTAssertEqual(outcome, .refused(.staleToken, peer: friendA))
        XCTAssertEqual(exchange.lastRefusal, .staleToken)
    }

    /// The same, one step further along: the token we hold belongs to this friend but is older than
    /// `localTokenMaxAgeSec`, i.e. the `NISession` that minted it is gone. Answering with it would hand the peer a
    /// token that cannot range.
    ///
    /// RED on the pre-fix tree: outcome was `.deferred(peer:)` and `lastRefusal` was `noLocalTokenYet`.
    @MainActor
    func testARequestAnswerableOnlyWithAnExpiredLocalTokenIsRefusedAsStaleToken() throws {
        let clock = FakeClock()
        let exchange = makeTimedExchange(clock)
        exchange.announce(localToken: archivedToken(bytes: 240), for: friendA)
        clock.advance(31)                       // past `localTokenMaxAgeSec`

        let outcome = exchange.accept(try requestCarrier(nonce: nonce, token: archivedToken(bytes: 90)), from: friendA)

        XCTAssertEqual(outcome, .refused(.staleToken, peer: friendA))
    }

    /// The carrier arrived on a link the transport could not name (`identityByPeripheralId` missed, which is what
    /// the field log showed before the binder existed). That is not "the wrong phone answered", and the log word
    /// must say so: `unknownPeer`, never `wrongPeer`.
    ///
    /// Asserted on the raw value, which is exactly the string a field log and the Find path line print.
    ///
    /// RED on the pre-fix tree: `range_token_refused reason=wrongPeer`.
    @MainActor
    func testAnUnattributableLinkIsUnknownPeerNotEmptyWrongPeer() throws {
        let clock = FakeClock()
        let exchange = makeTimedExchange(clock)

        let outcome = exchange.accept(try requestCarrier(nonce: nonce, token: archivedToken(bytes: 90)), from: nil)

        XCTAssertEqual(outcome, .refused(.unknownPeer, peer: nil))
        XCTAssertEqual(exchange.lastRefusal?.rawValue, "unknownPeer")
        guard case let .refused(refusal, _) = outcome else { return XCTFail("expected a refusal") }
        XCTAssertEqual(refusal.rawValue, "unknownPeer", "the log word must not be wrongPeer")
    }

    /// A named, paired friend is still accepted (no behaviour change on the happy path) and the counters name it.
    @MainActor
    func testAPairedNamedLinkIsStillAnsweredAndCounted() throws {
        let clock = FakeClock()
        var sentCarriers: [Data] = []
        let exchange = makeTimedExchange(clock, sent: { sentCarriers.append($0) })
        let token = archivedToken(bytes: 210)
        exchange.announce(localToken: token, for: friendA)

        let outcome = exchange.accept(try requestCarrier(nonce: nonce, token: archivedToken(bytes: 90)), from: friendA)

        XCTAssertEqual(outcome, .replied(peer: friendA, bytes: token.count))
        XCTAssertEqual(exchange.requestsAnswered, 1)
        XCTAssertEqual(exchange.staleRequestsRefused, 0)
        XCTAssertFalse(sentCarriers.isEmpty, "the answer must go on the wire")
    }

    /// The two counters, on the outcomes that produce them: one deferred-then-lost request and one unattributable
    /// carrier. The Find path line prints these as `defer 1` / `stale 1`.
    @MainActor
    func testTheCountersSeparateNobodyAnsweredFromWrongPeer() throws {
        let clock = FakeClock()
        let exchange = makeTimedExchange(clock)

        _ = exchange.accept(try requestCarrier(nonce: nonce, token: archivedToken(bytes: 90)), from: friendA)
        XCTAssertEqual(exchange.requestsDeferred, 1)
        XCTAssertEqual(exchange.staleRequestsRefused, 0)

        clock.advance(11)
        exchange.announce(localToken: archivedToken(bytes: 200), for: friendA)
        XCTAssertEqual(exchange.staleRequestsRefused, 1)

        // A phone we can name and that is not a friend stays `wrongPeer` — a different failure, not counted stale.
        let strangerExchange = makeTimedExchange(clock, isPaired: { $0 != self.stranger })
        let otherNonce = UUID()
        let outcome = strangerExchange.accept(try requestCarrier(nonce: otherNonce,
                                                                 token: archivedToken(bytes: 90)),
                                              from: stranger)
        XCTAssertEqual(outcome, .refused(.wrongPeer, peer: stranger))
        XCTAssertEqual(strangerExchange.staleRequestsRefused, 0)
        XCTAssertEqual(strangerExchange.lastRefusal, .wrongPeer)
    }

    /// A request that is answered when the token appears must be answered with the token that is current **then**,
    /// not with a copy from when the request arrived.
    @MainActor
    func testADeferredRequestIsAnsweredWithTheFreshlyAnnouncedToken() throws {
        let clock = FakeClock()
        var sentCarriers: [Data] = []
        let exchange = makeTimedExchange(clock, sent: { sentCarriers.append($0) })

        _ = exchange.accept(try requestCarrier(nonce: nonce, token: archivedToken(bytes: 90)), from: friendA)
        clock.advance(2)
        exchange.announce(localToken: archivedToken(bytes: 200), for: friendA)
        clock.advance(1)
        exchange.announce(localToken: archivedToken(bytes: 230), for: friendA)   // a newer session's token

        XCTAssertEqual(exchange.requestsAnswered, 1, "one request, one answer")
        let answered = try sentCarriers.compactMap { try? UWBRangeTokenFrame.decode([$0]) }.last
        XCTAssertEqual(answered?.kind, .response)
        XCTAssertEqual(answered?.token, archivedToken(bytes: 200),
                       "the answer carries the token that was current when the request was answered")
    }

    // MARK: - UWB-TOKEN-RACE (field b9bbdee 08:46: first opener timed out, second ranged against a dead session)

    /// While we wait for B's answer, B's own REQUEST carries B's token: it is the answer.
    @MainActor
    func testARequestFromTheAwaitedPeerIsAdoptedAsItsAnswer() async throws {
        let clock = FakeClock()
        let exchange = makeTimedExchange(clock)
        let request = RangingExchangeRequest(friendID: friendB, mode: PrecisionRanging.mode, nonce: nonce,
                                             localToken: archivedToken(bytes: 100))
        async let reply = exchange.exchangeToken(request)
        try await Task.sleep(nanoseconds: 20_000_000)
        let tokenB = archivedToken(bytes: 150)
        _ = exchange.accept(try requestCarrier(nonce: UUID(), token: tokenB), from: friendB)
        let got = try await reply
        XCTAssertEqual(got.peerToken, tokenB)
        XCTAssertEqual(got.nonce, nonce, "the reply is bound to OUR request's nonce")
        XCTAssertEqual(got.friendID, friendB)
        XCTAssertEqual(exchange.requestsAdopted, 1)
        XCTAssertEqual(exchange.requestsAnswered, 1, "and B still gets our token back")
    }

    /// A request from someone other than the awaited friend is never adopted.
    @MainActor
    func testARequestFromAnotherFriendIsNotAdopted() async throws {
        let clock = FakeClock()
        let exchange = makeTimedExchange(clock)
        let request = RangingExchangeRequest(friendID: friendB, mode: PrecisionRanging.mode, nonce: nonce,
                                             localToken: archivedToken(bytes: 100))
        let task = Task { try await exchange.exchangeToken(request) }
        try await Task.sleep(nanoseconds: 20_000_000)
        _ = exchange.accept(try requestCarrier(nonce: UUID(), token: archivedToken(bytes: 150)), from: friendA)
        XCTAssertEqual(exchange.requestsAdopted, 0)
        task.cancel()
        _ = try? await task.value
    }

    /// The session behind the announced token ended: a request that arrives now is deferred to the next live
    /// session instead of being answered with a dead token (what the second opener ranged against in the field).
    @MainActor
    func testARetractedTokenIsNeverSentAsAnAnswer() throws {
        let clock = FakeClock()
        var sentCarriers: [Data] = []
        let exchange = makeTimedExchange(clock, sent: { sentCarriers.append($0) })
        exchange.announce(localToken: archivedToken(bytes: 200), for: friendA)
        exchange.retractLocalToken()

        let outcome = exchange.accept(try requestCarrier(nonce: nonce, token: archivedToken(bytes: 90)), from: friendA)
        XCTAssertEqual(outcome, .deferred(peer: friendA))
        XCTAssertTrue(sentCarriers.isEmpty, "no answer with the dead session's token")

        clock.advance(1)
        exchange.announce(localToken: archivedToken(bytes: 230), for: friendA)  // the retry's live session
        let answered = try sentCarriers.compactMap { try? UWBRangeTokenFrame.decode([$0]) }.last
        XCTAssertEqual(answered?.kind, .response)
        XCTAssertEqual(answered?.token, archivedToken(bytes: 230))
    }

    /// Find retries only an attempt that lost the peer's token, while Find is open, under the cap.
    func testFindRetriesOnlyALostTokenWhileFindIsOpen() {
        typealias C = PrecisionRanging
        XCTAssertTrue(C.shouldRetryFind(attempt: 1, consented: true, state: .bluetooth, lastRefusal: .peerTokenRefused))
        XCTAssertFalse(C.shouldRetryFind(attempt: 1, consented: false, state: .bluetooth, lastRefusal: .peerTokenRefused),
                       "Find closed")
        XCTAssertFalse(C.shouldRetryFind(attempt: 1, consented: true, state: .precision, lastRefusal: .peerTokenRefused),
                       "already ranging")
        XCTAssertFalse(C.shouldRetryFind(attempt: 1, consented: true, state: .bluetooth, lastRefusal: .niUnavailableHardware),
                       "a gate refusal does not heal by retrying")
        XCTAssertFalse(C.shouldRetryFind(attempt: 1, consented: true, state: .denied, lastRefusal: .peerTokenRefused),
                       "the user denied Nearby Interaction")
        XCTAssertFalse(C.shouldRetryFind(attempt: C.findMaxAttempts, consented: true, state: .bluetooth,
                                         lastRefusal: .peerTokenRefused), "capped")
        XCTAssertTrue(C.shouldRetryFind(attempt: 1, consented: true, state: .bluetooth, lastRefusal: nil),
                      "a session that ended with no refusal (NI lost) while Find is open is retried")
    }

    /// Review B (RB-1): a running session with no sample for `silenceRestartSec` is ended so Find retries it.
    func testASilentRunningSessionIsEndedSoFindCanRetry() {
        typealias P = PrecisionRanging
        XCTAssertFalse(P.isSilent(state: .waiting, lastHeardAt: 100, now: 100 + P.silenceRestartSec - 0.1))
        XCTAssertTrue(P.isSilent(state: .waiting, lastHeardAt: 100, now: 100 + P.silenceRestartSec))
        XCTAssertFalse(P.isSilent(state: .precision, lastHeardAt: 100, now: 200), "ranging is never silent")
        XCTAssertFalse(P.isSilent(state: .bluetooth, lastHeardAt: 100, now: 200))
    }

    /// Review B (RB-3): after a retract and a new session, an echo of our OWN previous token is never adopted.
    @MainActor
    func testAnEchoOfOurOwnRetractedTokenIsNeverAdopted() async throws {
        let clock = FakeClock()
        let exchange = makeTimedExchange(clock)
        let oldToken = archivedToken(bytes: 120)
        exchange.announce(localToken: oldToken, for: friendB)
        exchange.retractLocalToken()
        let request = RangingExchangeRequest(friendID: friendB, mode: PrecisionRanging.mode, nonce: nonce,
                                             localToken: archivedToken(bytes: 130))
        let task = Task { try await exchange.exchangeToken(request) }
        try await Task.sleep(nanoseconds: 20_000_000)
        _ = exchange.accept(try requestCarrier(nonce: UUID(), token: oldToken), from: friendB)
        XCTAssertEqual(exchange.requestsAdopted, 0, "our own old token is not the peer's")
        task.cancel()
        _ = try? await task.value
    }

    /// The carrier bytes for one request, so these tests read as "a peer asked" rather than as encoder plumbing.
    private func requestCarrier(nonce: UUID, token: Data) throws -> Data {
        try XCTUnwrap(UWBRangeTokenFrame.encode(kind: .request,
                                               nonce: UWBRangeTokenExchange.nonceData(from: nonce),
                                               token: token).first)
    }

    // MARK: - Helpers

    private func archivedToken(bytes: Int) -> Data {
        // A stand-in for `NSKeyedArchiver` output: opaque bytes, the right length.
        var data = Data()
        for index in 0..<bytes { data.append(UInt8((index &* 31 &+ 7) & 0xFF)) }
        return data
    }

    @MainActor
    private func makeExchange(isPaired: @escaping (Data) -> Bool = { _ in true }) -> UWBRangeTokenExchange {
        UWBRangeTokenExchange(isPaired: isPaired, send: { _, _ in true }, responseWindowSec: 0.2)
    }

    @MainActor
    private func assertRefusal(_ expected: UWBRangeTokenRefusal,
                               file: StaticString = #filePath, line: UInt = #line,
                               _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("expected refusal \(expected.rawValue)", file: file, line: line)
        } catch let refusal as UWBRangeTokenRefusal {
            XCTAssertEqual(refusal, expected, file: file, line: line)
        } catch {
            XCTFail("expected refusal \(expected.rawValue), got \(error)", file: file, line: line)
        }
    }

    private func repoRoot() throws -> URL {
        if let value = ProcessInfo.processInfo.environment["LINKUP_REPO_ROOT"], !value.isEmpty {
            return URL(fileURLWithPath: value)
        }
        var candidate = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<6 {
            if FileManager.default.fileExists(
                atPath: candidate.appendingPathComponent("ios/LinkUp/Protocol/FrameCodec.swift").path
            ) {
                return candidate
            }
            candidate = candidate.deletingLastPathComponent()
        }
        throw XCTSkip("no repo root: set LINKUP_REPO_ROOT to the LinkUp checkout")
    }

    private func swiftSources(under directory: URL) throws -> [URL] {
        guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            return []
        }
        var result: [URL] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            result.append(url)
        }
        return result
    }
}

// MARK: - Loopback transport

/// Two `UWBRangeTokenExchange` objects wired to each other the way two phones' BLE links are: a carrier sent to
/// `friendID` is delivered to the exchange that owns that id, synchronously, with the sender identified.
@MainActor
final class LoopbackTransport {
    private final class Node {
        let friendID: Data
        let isPaired: (Data) -> Bool
        var exchange: UWBRangeTokenExchange?
        init(friendID: Data, isPaired: @escaping (Data) -> Bool) {
            self.friendID = friendID
            self.isPaired = isPaired
        }
    }

    private var nodes: [Node] = []
    private(set) var sent = 0

    func register(friendID: Data, isPaired: Bool,
                  responseWindowSec: TimeInterval = 8) -> UWBRangeTokenExchange {
        register(friendID: friendID, isPaired: { _ in isPaired }, responseWindowSec: responseWindowSec)
    }

    func register(friendID: Data, isPaired: @escaping (Data) -> Bool,
                  responseWindowSec: TimeInterval = 8) -> UWBRangeTokenExchange {
        let node = Node(friendID: friendID, isPaired: isPaired)
        nodes.append(node)
        let exchange = UWBRangeTokenExchange(
            isPaired: isPaired,
            send: { [weak self] carrier, dst in
                guard let self else { return false }
                return self.deliver(carrier, from: friendID, to: dst)
            },
            responseWindowSec: responseWindowSec
        )
        node.exchange = exchange
        return exchange
    }

    private func deliver(_ carrier: Data, from sender: Data, to destination: Data) -> Bool {
        guard let target = nodes.first(where: { $0.friendID == destination }), let exchange = target.exchange else {
            return false
        }
        sent += 1
        exchange.accept(carrier, from: sender)
        return true
    }
}

// MARK: - Fake NI adapter

@MainActor
final class FakePeerRanging: NativePeerRanging {
    let token: Data
    var isAvailable = true
    var prepareCount = 0
    var startedWith: Data?
    private var events: ((PrecisionRangingEvent) -> Void)?

    init(token: Data) {
        self.token = token
    }

    func prepare(events: @escaping (PrecisionRangingEvent) -> Void) throws -> Data {
        prepareCount += 1
        self.events = events
        return token
    }

    func run(peerToken: Data) throws {
        startedWith = peerToken
    }

    func stop() {
        events = nil
    }

    func emit(distanceMeters: Float, direction: SIMD3<Float>?) {
        let sigma = direction.flatMap { UWBBearingSigma.degrees(from: $0) }
        events?(.observation(PrecisionObservation(meters: distanceMeters, direction: direction,
                                                  bearingSigmaDeg: sigma)))
    }
}
