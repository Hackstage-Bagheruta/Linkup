import Foundation
import XCTest
@testable import LinkUp

/// QR-PAIR-FIX: "QR-code pairing doesn't work well" (iOS <-> iOS, iOS <-> Android).
///
/// 1. Crossed scans: both people scan each other's QR (the TEST_MATRIX F2-01 instruction, and what people do).
///    Each phone answered the other's request AND kept its own, and the overlay shows the responder card, so
///    phone X showed the SAS of Y's transcript while Y showed the SAS of X's: the codes never matched.
///    Now exactly one transcript survives on both phones (lower `user_id` initiator wins).
/// 2. Scanning the same QR twice orphaned the first request; scanning a friend whose request is already on
///    screen started a second, conflicting transcript.
/// 3. The initiator's `FRIEND_REQ` / first `FRIEND_CONFIRM` had no urgent delivery window (only the
///    responder's `FRIEND_ACK`/`RECEIPT` did), so it waited behind the unknown-peer backoff.
final class QRPairingFixTests: XCTestCase {
    private var suites: [(name: String, defaults: UserDefaults)] = []

    override func tearDown() {
        for suite in suites {
            suite.defaults.removePersistentDomain(forName: suite.name)
        }
        suites.removeAll()
        super.tearDown()
    }

    private let lowId = Data([0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11])
    private let highId = Data([0xe2, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22])

    private func makeEngine(_ id: Data) -> PairingEngine {
        PairingEngine(ownId: id, deviceKeys: DeviceKeyStore())
    }

    @MainActor
    private func makeApp(_ label: String, name: String) throws -> AppState {
        let suiteName = "org.linkup.tests.qrpairfix.\(label).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        suites.append((suiteName, defaults))
        let app = AppState(userDefaults: defaults, deviceKeyStore: DeviceKeyStore())
        _ = app.updateDisplayName(name)
        return app
    }

    // MARK: - Tie-break rule

    func testCrossedScanTieBreakIsDeterministicAndSymmetric() {
        XCTAssertTrue(PairingEngine.initiatorWinsCrossedScan(ownId: lowId, peerId: highId))
        XCTAssertFalse(PairingEngine.initiatorWinsCrossedScan(ownId: highId, peerId: lowId))
        // Unsigned byte order (0xe2 > 0x11), the same order as the SAS salt min_lex/max_lex.
        let signedTrap = Data([0x80, 0, 0, 0, 0, 0, 0, 1])
        XCTAssertTrue(PairingEngine.initiatorWinsCrossedScan(ownId: lowId, peerId: signedTrap))
    }

    // MARK: - Engine: crossed scans end with ONE transcript and matching codes

    func testCrossedScansKeepOneTranscriptAndBothPhonesShowTheSameCode() throws {
        let x = makeEngine(lowId)   // lower user_id
        let y = makeEngine(highId)
        let qrX = try QRPayload.decodeURI(x.buildPairV2URI(displayName: "Xena", now: 1_000))
        let qrY = try QRPayload.decodeURI(y.buildPairV2URI(displayName: "Yuri", now: 1_000))

        // Both scanned each other before either request arrived.
        let (reqFromX, _) = try x.startOutboundPairing(scannedV2: qrY, ownName: "Xena", now: 1_001)
        let (reqFromY, _) = try y.startOutboundPairing(scannedV2: qrX, ownName: "Yuri", now: 1_001)

        // X (lower id) keeps its own transcript: Y's request is refused, X's token stays unused.
        XCTAssertEqual(x.handleIncomingFriendReq(reqFromY, now: 1_002), .drop(.promptBusy))
        XCTAssertNil(x.activeInboundPrompt)
        XCTAssertNotNil(x.outboundSession)
        XCTAssertFalse(x.isTokenConsumed(try XCTUnwrap(x.activeQRToken).token, now: 1_002))

        // Y answers X's request and retires its own session.
        guard case let .promptAndSendAck(promptY, ackFromY) = y.handleIncomingFriendReq(reqFromX, now: 1_002) else {
            return XCTFail("Y must answer the winning transcript")
        }
        XCTAssertNil(y.outboundSession, "Y's losing session must be retired")

        guard case let .showSAS(sessionX) = x.handleIncomingFriendAck(ackFromY, now: 1_003) else {
            return XCTFail("X must get the SAS")
        }
        XCTAssertEqual(sessionX.sasCode, promptY.sasCode, "both phones must show the same 6-digit code")

        // And the pairing completes on BOTH sides.
        _ = y.confirmOnResponder(now: 1_004)
        let confirm = try XCTUnwrap(try x.confirmOnInitiator(now: 1_005))
        guard case let .completed(peerOnY, receipt) = y.handleIncomingFriendConfirm(confirm, now: 1_006) else {
            return XCTFail("Y must complete")
        }
        XCTAssertEqual(peerOnY.userId, lowId)
        guard case let .completed(peerOnX) = x.handleIncomingReceipt(receipt) else {
            return XCTFail("X must complete")
        }
        XCTAssertEqual(peerOnX.userId, highId)
    }

    func testCrossedScanRequestArrivingInTheOtherOrderStillConverges() throws {
        let x = makeEngine(lowId)
        let y = makeEngine(highId)
        let qrX = try QRPayload.decodeURI(x.buildPairV2URI(displayName: "Xena", now: 2_000))
        let qrY = try QRPayload.decodeURI(y.buildPairV2URI(displayName: "Yuri", now: 2_000))
        let (reqFromX, _) = try x.startOutboundPairing(scannedV2: qrY, ownName: "Xena", now: 2_001)
        let (reqFromY, _) = try y.startOutboundPairing(scannedV2: qrX, ownName: "Yuri", now: 2_001)

        // Y sees X's request first this time; X sees Y's afterwards. Same outcome.
        guard case let .promptAndSendAck(promptY, ackFromY) = y.handleIncomingFriendReq(reqFromX, now: 2_002) else {
            return XCTFail("Y must answer X")
        }
        XCTAssertEqual(x.handleIncomingFriendReq(reqFromY, now: 2_003), .drop(.promptBusy))
        guard case let .showSAS(sessionX) = x.handleIncomingFriendAck(ackFromY, now: 2_004) else {
            return XCTFail("X must get the SAS")
        }
        XCTAssertEqual(sessionX.sasCode, promptY.sasCode)
    }

    func testRequestFromAPeerWhoAlreadyAnsweredOursIsRefusedWhateverTheIds() throws {
        // Y (higher id) scanned X; X answered (ACK reached Y, SAS on screen). A late request from X must not
        // open a second prompt on Y: Y's card already shows the code X is showing.
        let x = makeEngine(lowId)
        let y = makeEngine(highId)
        let qrX = try QRPayload.decodeURI(x.buildPairV2URI(displayName: "Xena", now: 3_000))
        let qrY = try QRPayload.decodeURI(y.buildPairV2URI(displayName: "Yuri", now: 3_000))
        let (reqFromY, _) = try y.startOutboundPairing(scannedV2: qrX, ownName: "Yuri", now: 3_001)
        guard case let .promptAndSendAck(_, ack) = x.handleIncomingFriendReq(reqFromY, now: 3_002) else {
            return XCTFail("X must answer Y")
        }
        guard case .showSAS = y.handleIncomingFriendAck(ack, now: 3_003) else { return XCTFail("SAS on Y") }

        let (lateReqFromX, _) = try x.startOutboundPairing(scannedV2: qrY, ownName: "Xena", now: 3_004)
        XCTAssertEqual(y.handleIncomingFriendReq(lateReqFromX, now: 3_005), .drop(.promptBusy))
        XCTAssertNotNil(y.outboundSession?.sasCode, "Y's answered session must survive")
    }

    func testDeadOutboundSessionDoesNotBlockTheFriendsRequest() throws {
        let x = makeEngine(lowId)
        let y = makeEngine(highId)
        let qrY = try QRPayload.decodeURI(y.buildPairV2URI(displayName: "Yuri", now: 4_000))
        _ = try x.startOutboundPairing(scannedV2: qrY, ownName: "Xena", now: 4_000)
        let qrX = try QRPayload.decodeURI(x.buildPairV2URI(displayName: "Xena", now: 4_040))
        let (reqFromY, _) = try y.startOutboundPairing(scannedV2: qrX, ownName: "Yuri", now: 4_040)
        // X's own request went unanswered for > 30 s: it no longer wins anything.
        guard case .promptAndSendAck = x.handleIncomingFriendReq(reqFromY, now: 4_041) else {
            return XCTFail("a dead session must not refuse the friend's request")
        }
    }

    // MARK: - Engine: scan guard

    func testScanDecisionGuardsDoubleScanAndScanningAFriendWhoIsAlreadyAddingYou() throws {
        let a = makeEngine(lowId)
        let b = makeEngine(highId)
        guard case let .pairV2(bId, _, _, _, bToken) = try QRPayload.decodeURI(b.buildPairV2URI(displayName: "Bea", now: 5_000)) else {
            return XCTFail("v2 expected")
        }
        XCTAssertEqual(a.scanDecision(peerUserId: bId, token: bToken, now: 5_000), .start)
        let (req, _) = try a.startOutboundPairing(
            scannedV2: try QRPayload.decodeURI(b.buildPairV2URI(displayName: "Bea", now: 5_000)),
            ownName: "Ana",
            now: 5_000
        )
        // Same QR again while the request is live: keep the first one.
        XCTAssertEqual(a.scanDecision(peerUserId: bId, token: bToken, now: 5_010), .alreadyWaiting)
        // A new QR from B (new token) replaces it; so does the same QR after the 30 s ACK wait.
        XCTAssertEqual(a.scanDecision(peerUserId: bId, token: Data(repeating: 7, count: 16), now: 5_010), .start)
        XCTAssertEqual(a.scanDecision(peerUserId: bId, token: bToken, now: 5_031), .start)

        // B has A's request on screen: B scanning A must not start a second transcript.
        guard case .promptAndSendAck = b.handleIncomingFriendReq(req, now: 5_001) else { return XCTFail("prompt") }
        guard case let .pairV2(aId, _, _, _, aToken) = try QRPayload.decodeURI(a.buildPairV2URI(displayName: "Ana", now: 5_002)) else {
            return XCTFail("v2 expected")
        }
        XCTAssertEqual(b.scanDecision(peerUserId: aId, token: aToken, now: 5_002), .alreadyResponding)
    }

    // MARK: - AppState wiring

    @MainActor
    func testScanningTheSameQRTwiceKeepsTheFirstRequestAndOpensTheUrgentWindow() throws {
        let a = try makeApp("dblA", name: "Ana")
        let b = try makeApp("dblB", name: "Bea")
        b.refreshPairingV2Token()
        let uri = b.ownPairingV2URI

        guard case .success(.pairingRequested) = a.handleScannedQRURI(uri) else { return XCTFail("first scan") }
        let first = try XCTUnwrap(a.activeInitiatorPairing)
        XCTAssertTrue(
            a.bleManager.hasUrgentDeliveryForTesting(userId: b.ownUserId),
            "FRIEND_REQ must open the urgent IDENTITY-connect window like FRIEND_ACK does"
        )

        guard case .success(.pairingRequested) = a.handleScannedQRURI(uri) else { return XCTFail("second scan") }
        XCTAssertEqual(a.activeInitiatorPairing?.reqMsgId, first.reqMsgId, "the live request must not be replaced")
        let now = UInt64(Date().timeIntervalSince1970)
        let reqs = a.relayEngine.eligibleFrames(for: b.ownUserId, now: now).filter { $0.type == .friendReq }
        XCTAssertEqual(reqs.map(\.msgId), [first.reqMsgId])
    }

    @MainActor
    func testCancelledRequestIsPurgedFromTheOutbox() throws {
        let a = try makeApp("cancelA", name: "Ana")
        let b = try makeApp("cancelB", name: "Bea")
        b.refreshPairingV2Token()
        _ = a.handleScannedQRURI(b.ownPairingV2URI)
        a.cancelInitiatorPairing()
        let now = UInt64(Date().timeIntervalSince1970)
        XCTAssertTrue(a.relayEngine.eligibleFrames(for: b.ownUserId, now: now).filter { $0.type == .friendReq }.isEmpty)
    }

    @MainActor
    func testAppCrossedScansConvergeOnOneMatchingCode() throws {
        let p = try makeApp("crossP", name: "Pia")
        let q = try makeApp("crossQ", name: "Quin")
        let (low, high) = PairingEngine.initiatorWinsCrossedScan(ownId: p.ownUserId, peerId: q.ownUserId) ? (p, q) : (q, p)
        low.refreshPairingV2Token()
        high.refreshPairingV2Token()
        let lowQR = low.ownPairingV2URI
        let highQR = high.ownPairingV2URI
        _ = low.handleScannedQRURI(highQR)
        _ = high.handleScannedQRURI(lowQR)
        let now = UInt64(Date().timeIntervalSince1970)
        let reqFromLow = try XCTUnwrap(low.relayEngine.eligibleFrames(for: high.ownUserId, now: now).first { $0.type == .friendReq })
        let reqFromHigh = try XCTUnwrap(high.relayEngine.eligibleFrames(for: low.ownUserId, now: now).first { $0.type == .friendReq })

        low.handleIncomingRawFrame(try reqFromHigh.encode(), fromPeerId: high.ownUserId)
        XCTAssertNil(low.activeResponderPrompt, "the lower id keeps its own transcript")

        high.handleIncomingRawFrame(try reqFromLow.encode(), fromPeerId: low.ownUserId)
        let prompt = try XCTUnwrap(high.activeResponderPrompt)
        XCTAssertNil(high.activeInitiatorPairing, "the higher id retires its own transcript")
        XCTAssertTrue(
            high.relayEngine.eligibleFrames(for: low.ownUserId, now: now).filter { $0.type == .friendReq }.isEmpty,
            "the retired FRIEND_REQ must not leave later"
        )

        let ack = try XCTUnwrap(high.relayEngine.eligibleFrames(for: low.ownUserId, now: now).first { $0.type == .friendAck })
        low.handleIncomingRawFrame(try ack.encode(), fromPeerId: high.ownUserId)
        XCTAssertEqual(low.activeInitiatorPairing?.sasCode, prompt.sasCode)

        // The higher id scanning again while answering does not start a second transcript.
        guard case .success(.pairingAlreadyInProgress) = high.handleScannedQRURI(lowQR) else {
            return XCTFail("scan while responding must be a no-op")
        }
    }

    // MARK: - Pure UI helpers

    func testRefusedCodeIsNotReplayedWhileTheCameraStaysOnIt() {
        XCTAssertFalse(QRScanDebounce.isRepeatOfRefusedCode("linkup://pair?v=1", lastFailedPayload: nil))
        XCTAssertTrue(QRScanDebounce.isRepeatOfRefusedCode("linkup://pair?v=1", lastFailedPayload: "linkup://pair?v=1"))
        XCTAssertFalse(QRScanDebounce.isRepeatOfRefusedCode("linkup://pair?v=2", lastFailedPayload: "linkup://pair?v=1"))
    }

    func testQRIsShownLargerAndNeverDimmer() {
        XCTAssertGreaterThan(QRDisplayPolicy.sidePoints, 210)
        XCTAssertEqual(QRDisplayPolicy.boostedBrightness(current: 0.2), QRDisplayPolicy.minBrightness)
        XCTAssertEqual(QRDisplayPolicy.boostedBrightness(current: 1.0), 1.0)
    }
}
