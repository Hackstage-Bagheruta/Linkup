import Foundation
import XCTest
@testable import LinkUp

/// BUG d8aae86b: the responder SAS prompt must be presented app-wide and only end on Decline / Codes Match / timeout.
final class PairingPromptPresentationTests: XCTestCase {
    private func makePrompt(reqByte: UInt8 = 0x01, confirmed: Bool = false) -> InboundPairingPrompt {
        InboundPairingPrompt(
            reqMsgId: Data(repeating: reqByte, count: 8),
            peerUserId: Data(repeating: 0xA1, count: 8),
            peerDisplayName: "Alex",
            peerEd25519PublicKey: Data(repeating: 0x11, count: 32),
            peerX25519PublicKey: Data(repeating: 0x22, count: 32),
            peerFingerprint8: "a1b2c3d4",
            token: Data(repeating: 0x33, count: 16),
            tokenHash: Data(repeating: 0x44, count: 32),
            tokenExpiresAt: 1_797_064_900,
            nonceB: Data(repeating: 0x55, count: 16),
            sasCode: "123456",
            ackSentAt: 1_797_064_800,
            userConfirmed: confirmed,
            pendingConfirm: nil
        )
    }

    private func makeSession() -> OutboundPairingSession {
        OutboundPairingSession(
            reqMsgId: Data(repeating: 0x09, count: 8),
            peerUserId: Data(repeating: 0xB1, count: 8),
            peerDisplayName: "Bella",
            peerEd25519PublicKey: Data(repeating: 0x11, count: 32),
            peerX25519PublicKey: Data(repeating: 0x22, count: 32),
            peerFingerprint8: "b1b2b3b4",
            token: Data(repeating: 0x33, count: 16),
            createdAt: 1_797_064_800,
            ackReceivedAt: nil,
            nonceB: nil,
            sasCode: nil,
            userConfirmed: false,
            lastConfirmSentAt: nil,
            sentConfirmMsgIds: []
        )
    }

    // MARK: - Presentation policy

    func testNoCardWithoutPrompts() {
        XCTAssertNil(PairingPromptPolicy.card(responder: nil, initiator: nil))
    }

    func testUnconfirmedResponderPromptShowsResponderCard() {
        let prompt = makePrompt()
        XCTAssertEqual(PairingPromptPolicy.card(responder: prompt, initiator: nil), .responder(prompt))
    }

    func testConfirmedResponderPromptHidesCard() {
        XCTAssertNil(PairingPromptPolicy.card(responder: makePrompt(confirmed: true), initiator: nil))
    }

    func testInitiatorSessionShowsInitiatorCard() {
        let session = makeSession()
        XCTAssertEqual(PairingPromptPolicy.card(responder: nil, initiator: session), .initiator(session))
    }

    func testResponderCardWinsOverInitiatorCard() {
        let prompt = makePrompt()
        XCTAssertEqual(PairingPromptPolicy.card(responder: prompt, initiator: makeSession()), .responder(prompt))
    }

    func testNewPromptDetectionFiresOncePerRequest() {
        let prompt = makePrompt(reqByte: 0x01)
        XCTAssertTrue(PairingPromptPolicy.isNewResponderPrompt(prompt, previousReqMsgId: nil))
        XCTAssertFalse(PairingPromptPolicy.isNewResponderPrompt(prompt, previousReqMsgId: prompt.reqMsgId))
        XCTAssertTrue(PairingPromptPolicy.isNewResponderPrompt(makePrompt(reqByte: 0x02), previousReqMsgId: prompt.reqMsgId))
        XCTAssertFalse(PairingPromptPolicy.isNewResponderPrompt(makePrompt(confirmed: true), previousReqMsgId: nil))
        XCTAssertFalse(PairingPromptPolicy.isNewResponderPrompt(nil, previousReqMsgId: nil))
    }

    // MARK: - Dismiss != decline

    func testDismissOutcomeKeepsPromptPending() {
        XCTAssertEqual(PairingPromptPolicy.dismissOutcome, .keepPending)
    }

    @MainActor
    func testDismissWithoutChoiceKeepsResponderPromptAndAllowsConfirm() throws {
        let suiteA = "org.linkup.tests.sasprompt.appA.\(UUID().uuidString)"
        let suiteB = "org.linkup.tests.sasprompt.appB.\(UUID().uuidString)"
        let defaultsA = try XCTUnwrap(UserDefaults(suiteName: suiteA))
        let defaultsB = try XCTUnwrap(UserDefaults(suiteName: suiteB))
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        let appA = AppState(userDefaults: defaultsA, deviceKeyStore: DeviceKeyStore())
        let appB = AppState(userDefaults: defaultsB, deviceKeyStore: DeviceKeyStore())
        _ = appA.updateDisplayName("Alex")
        _ = appB.updateDisplayName("Bella")
        let now = UInt64(Date().timeIntervalSince1970)

        appB.refreshPairingV2Token()
        _ = appA.handleScannedQRURI(appB.ownPairingV2URI)
        let reqFrame = try XCTUnwrap(
            appA.relayEngine.eligibleFrames(for: appB.ownUserId, now: now).first { $0.type == .friendReq }
        )
        appB.handleIncomingRawFrame(try reqFrame.encode(), fromPeerId: appA.ownUserId)
        let prompt = try XCTUnwrap(appB.activeResponderPrompt)
        XCTAssertEqual(
            PairingPromptPolicy.card(responder: appB.activeResponderPrompt, initiator: appB.activeInitiatorPairing),
            .responder(prompt)
        )

        // A dismissal that isn't an explicit Decline must leave the prompt (and the engine state) pending.
        appB.responderPromptDismissedWithoutChoice()
        XCTAssertEqual(appB.activeResponderPrompt, prompt)
        XCTAssertEqual(appB.pairingEngine.activeInboundPrompt?.reqMsgId, prompt.reqMsgId)

        // The user can still confirm afterwards.
        appB.confirmResponderSAS()
        XCTAssertEqual(appB.activeResponderPrompt?.userConfirmed, true)
        XCTAssertNil(PairingPromptPolicy.card(responder: appB.activeResponderPrompt, initiator: nil))
    }

    @MainActor
    func testExplicitDeclineClearsResponderPrompt() throws {
        let suiteA = "org.linkup.tests.sasprompt.declineA.\(UUID().uuidString)"
        let suiteB = "org.linkup.tests.sasprompt.declineB.\(UUID().uuidString)"
        let defaultsA = try XCTUnwrap(UserDefaults(suiteName: suiteA))
        let defaultsB = try XCTUnwrap(UserDefaults(suiteName: suiteB))
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        let appA = AppState(userDefaults: defaultsA, deviceKeyStore: DeviceKeyStore())
        let appB = AppState(userDefaults: defaultsB, deviceKeyStore: DeviceKeyStore())
        _ = appA.updateDisplayName("Alex")
        _ = appB.updateDisplayName("Bella")
        let now = UInt64(Date().timeIntervalSince1970)

        appB.refreshPairingV2Token()
        _ = appA.handleScannedQRURI(appB.ownPairingV2URI)
        let reqFrame = try XCTUnwrap(
            appA.relayEngine.eligibleFrames(for: appB.ownUserId, now: now).first { $0.type == .friendReq }
        )
        appB.handleIncomingRawFrame(try reqFrame.encode(), fromPeerId: appA.ownUserId)
        XCTAssertNotNil(appB.activeResponderPrompt)

        appB.declineResponderSAS()
        XCTAssertNil(appB.activeResponderPrompt)
        XCTAssertNil(appB.pairingEngine.activeInboundPrompt)
    }
}
