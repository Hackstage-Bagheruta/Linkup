import CryptoKit
import Foundation
import XCTest
@testable import LinkUp

final class Low2PairingV13Tests: XCTestCase {
    // MARK: - Fixture Loading

    private func loadV13FixtureRoot() throws -> [String: Any] {
        // #filePath = <repo>/ios/LinkUpTests/Low2PairingV13Tests.swift
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LinkUpTests
            .deletingLastPathComponent() // ios
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("fixtures", isDirectory: true)
            .appendingPathComponent("ble-v1.3.json")
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func makeTestKeys(from root: [String: Any]) throws -> (
        keysA: DeviceKeyStore,
        keysB: DeviceKeyStore,
        keysAttacker: DeviceKeyStore,
        idA: Data,
        idB: Data,
        tokenB: Data,
        tokenExpiresB: UInt32,
        nonceB: Data
    ) {
        let tk = try XCTUnwrap(root["test_keys"] as? [String: Any])
        let xA = try XCTUnwrap(Data(hexString: try XCTUnwrap((tk["x25519_a"] as? [String: Any])?["private_hex"] as? String)))
        let xB = try XCTUnwrap(Data(hexString: try XCTUnwrap((tk["x25519_b"] as? [String: Any])?["private_hex"] as? String)))
        let xM = try XCTUnwrap(Data(hexString: try XCTUnwrap((tk["x25519_attacker"] as? [String: Any])?["private_hex"] as? String)))
        let edA = try XCTUnwrap(Data(hexString: try XCTUnwrap((tk["ed25519_a"] as? [String: Any])?["seed_hex"] as? String)))
        let edB = try XCTUnwrap(Data(hexString: try XCTUnwrap((tk["ed25519_b"] as? [String: Any])?["seed_hex"] as? String)))
        let edM = try XCTUnwrap(Data(hexString: try XCTUnwrap((tk["ed25519_attacker"] as? [String: Any])?["seed_hex"] as? String)))

        let qrB = try XCTUnwrap(tk["qr_token_b"] as? [String: Any])
        let tokenB = try XCTUnwrap(Data(hexString: try XCTUnwrap(qrB["token_hex"] as? String)))
        let tokenExpiresB = UInt32(try XCTUnwrap(qrB["expires_unix_sec"] as? Int))
        let nonceB = try XCTUnwrap(Data(hexString: try XCTUnwrap(tk["nonce_b_hex"] as? String)))

        let keysA = try DeviceKeyStore(ed25519SeedData: edA, x25519PrivateData: xA)
        let keysB = try DeviceKeyStore(ed25519SeedData: edB, x25519PrivateData: xB)
        let keysM = try DeviceKeyStore(ed25519SeedData: edM, x25519PrivateData: xM)
        let idA = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let idB = try XCTUnwrap(Data(hexString: "b2b2b2b2b2b2b2b2"))

        return (keysA, keysB, keysM, idA, idB, tokenB, tokenExpiresB, nonceB)
    }

    // MARK: - 1. QR URIs (v=1 legacy, v=2 v1.3, negative)

    func testQRURIsV13() throws {
        let root = try loadV13FixtureRoot()
        let (_, keysB, _, _, idB, tokenB, _, _) = try makeTestKeys(from: root)
        let uris = try XCTUnwrap(root["qr_uris"] as? [String: String])

        // valid_v2_b round-trip
        let validV2 = try XCTUnwrap(uris["valid_v2_b"])
        let decodedV2 = try QRPayload.decodeURI(validV2)
        guard case let .pairV2(uid, name, xpk, ik, token) = decodedV2 else {
            return XCTFail("Expected .pairV2")
        }
        XCTAssertEqual(uid, idB)
        XCTAssertEqual(name, "Bella")
        XCTAssertEqual(xpk, keysB.x25519PublicKeyData)
        XCTAssertEqual(ik, keysB.ed25519PublicKeyData)
        XCTAssertEqual(token, tokenB)
        XCTAssertEqual(
            QRPayload.encodePairV2URI(
                userId: uid,
                displayName: name,
                x25519PublicKey: xpk,
                ed25519PublicKey: ik,
                token: token
            ),
            validV2
        )

        // valid_v1_legacy
        let validV1 = try XCTUnwrap(uris["valid_v1_legacy"])
        let decodedV1 = try QRPayload.decodeURI(validV1)
        XCTAssertEqual(decodedV1, .pair(userId: try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1")), displayName: "Alex!"))

        // invalid_v2_missing_t
        XCTAssertThrowsError(try QRPayload.decodeURI(try XCTUnwrap(uris["invalid_v2_missing_t"]))) { error in
            XCTAssertEqual(error as? QRPayloadError, .missingParameter("t"))
        }

        // invalid_v2_short_pk
        XCTAssertThrowsError(try QRPayload.decodeURI(try XCTUnwrap(uris["invalid_v2_short_pk"]))) { error in
            XCTAssertEqual(error as? QRPayloadError, .invalidParameter("pk"))
        }

        // invalid_v3_unknown
        XCTAssertThrowsError(try QRPayload.decodeURI(try XCTUnwrap(uris["invalid_v3_unknown"]))) { error in
            XCTAssertEqual(error as? QRPayloadError, .unsupportedVersion("3"))
        }

        // Padded base64url MUST be rejected
        XCTAssertNil(Data(base64URLUnpadded: "8OHSw7Sllod4aVpLPC0eDw=="))
    }

    // MARK: - 2. SAS Vectors & Fingerprints (§7.4)

    func testSASVectorsLegitimateAndMITM() throws {
        let root = try loadV13FixtureRoot()
        let (keysA, keysB, keysM, idA, idB, tokenB, _, nonceB) = try makeTestKeys(from: root)

        let tk = try XCTUnwrap(root["test_keys"] as? [String: Any])
        XCTAssertEqual(keysA.ed25519FingerprintHex, (tk["ed25519_a"] as? [String: Any])?["fp8"] as? String)
        XCTAssertEqual(keysB.ed25519FingerprintHex, (tk["ed25519_b"] as? [String: Any])?["fp8"] as? String)

        let sasVectors = try XCTUnwrap(root["sas_vectors"] as? [String: Any])
        let legitExpected = try XCTUnwrap((sasVectors["legitimate_a_b"] as? [String: Any])?["sas_code"] as? String)
        let mitmExpected = try XCTUnwrap((sasVectors["mitm_attacker_keys_same_token_and_nonce"] as? [String: Any])?["sas_code"] as? String)

        let sasLegit = PairingCrypto.deriveSAS(
            token: tokenB,
            idA: idA,
            idB: idB,
            ikA: keysA.ed25519PublicKeyData,
            ikB: keysB.ed25519PublicKeyData,
            xpkA: keysA.x25519PublicKeyData,
            xpkB: keysB.x25519PublicKeyData,
            nonceB: nonceB
        )
        XCTAssertEqual(sasLegit, legitExpected)

        let sasMitm = PairingCrypto.deriveSAS(
            token: tokenB,
            idA: idA,
            idB: idB,
            ikA: keysM.ed25519PublicKeyData,
            ikB: keysB.ed25519PublicKeyData,
            xpkA: keysM.x25519PublicKeyData,
            xpkB: keysB.x25519PublicKeyData,
            nonceB: nonceB
        )
        XCTAssertEqual(sasMitm, mitmExpected)
        XCTAssertNotEqual(sasLegit, sasMitm)
    }

    // MARK: - 3. LOC AEAD Positive Vectors & Key Fingerprints (§7.3)

    func testLocAEADPositiveVectors() throws {
        let root = try loadV13FixtureRoot()
        let (keysA, keysB, _, idA, _, _, _, _) = try makeTestKeys(from: root)
        let vectors = try XCTUnwrap(root["loc_aead_vectors"] as? [[String: Any]])
        XCTAssertEqual(vectors.count, 3)

        for vec in vectors {
            let id = try XCTUnwrap(vec["id"] as? String)
            let frameHex = try XCTUnwrap(vec["frame_hex"] as? String)
            let derivedKeyHex = try XCTUnwrap(vec["derived_key_hex"] as? String)
            let fpHex = try XCTUnwrap(vec["key_fingerprint_hex"] as? String)
            let aadHex = try XCTUnwrap(vec["aad_header_hex"] as? String)
            let plaintextHex = try XCTUnwrap(vec["plaintext_hex"] as? String)
            let nonceHex = try XCTUnwrap(vec["nonce_hex"] as? String)
            let fields = try XCTUnwrap(vec["fields"] as? [String: Any])

            let rawFrame = try XCTUnwrap(Data(hexString: frameHex))
            let frame = try LinkUpFrame.decode(rawFrame)
            XCTAssertEqual(frame.type, .loc, id)
            XCTAssertEqual(frame.headerBytes.hexString, aadHex, id)

            let senderIsA = (frame.srcId == idA)
            let receiverPriv = senderIsA ? keysB.x25519PrivateKey : keysA.x25519PrivateKey
            let senderPub = senderIsA ? keysA.x25519PrivateKey.publicKey : keysB.x25519PrivateKey.publicKey

            let (key, fp) = try PairingCrypto.deriveLocKey(
                myPrivateKey: receiverPriv,
                peerPublicKey: senderPub,
                srcId: frame.srcId,
                dstId: frame.dstId
            )
            let keyHex = key.withUnsafeBytes { Data($0).hexString }
            XCTAssertEqual(keyHex, derivedKeyHex, id)
            XCTAssertEqual(fp.hexString, fpHex, id)

            let pt = try PairingCrypto.decryptLocPayload(
                frame: frame,
                myPrivateKey: receiverPriv,
                peerPublicKey: senderPub
            )
            XCTAssertEqual(pt.encode().hexString, plaintextHex, id)
            XCTAssertEqual(pt.latE7, Int32(try XCTUnwrap(fields["lat_e7"] as? Int)), id)
            XCTAssertEqual(pt.lonE7, Int32(try XCTUnwrap(fields["lon_e7"] as? Int)), id)
            XCTAssertEqual(pt.accuracyDm, UInt16(try XCTUnwrap(fields["accuracy_dm"] as? Int)), id)
            XCTAssertEqual(pt.seq, UInt32(try XCTUnwrap(fields["seq"] as? Int)), id)
            XCTAssertEqual(pt.locFlags, UInt8(try XCTUnwrap(fields["loc_flags"] as? Int)), id)

            // Re-encrypt deterministically with fixture nonce -> exact wire frame match
            let reEncryptedPayload = try PairingCrypto.encryptLocPayload(
                plaintext: pt,
                headerBytes: frame.headerBytes,
                key: key,
                nonce: try XCTUnwrap(Data(hexString: nonceHex))
            )
            XCTAssertEqual(frame.headerBytes + reEncryptedPayload, rawFrame, id)
        }
    }

    // MARK: - 4. LOC Negative Frames (§10)

    func testLocNegativeFrames() throws {
        let root = try loadV13FixtureRoot()
        let (keysA, keysB, _, _, _, _, _, _) = try makeTestKeys(from: root)
        let negatives = try XCTUnwrap(root["loc_negative_frames"] as? [[String: Any]])
        XCTAssertEqual(negatives.count, 7)

        for item in negatives {
            let id = try XCTUnwrap(item["id"] as? String)
            let hex = try XCTUnwrap(item["hex"] as? String)
            let now = UInt64(try XCTUnwrap(item["now_unix_sec"] as? Int))
            let receiverId = try XCTUnwrap(Data(hexString: try XCTUnwrap(item["receiver_id"] as? String)))
            let expected = try XCTUnwrap(item["expected"] as? String)
            let persistedLastSeq = item["persisted_last_rx_seq"] as? Int

            let raw = try XCTUnwrap(Data(hexString: hex))
            let engine = RelayEngine(ownId: receiverId, keyStore: try OrganizerKeyStore())
            let relayOutcome = engine.receive(rawFrame: raw, now: now)

            if expected == "drop:max_hops" || expected == "drop:ttl" || expected == "drop:destination" || expected == "drop:expired" {
                XCTAssertEqual(relayOutcome.fixtureExpectedString, expected, id)
            } else if expected == "drop:bad_aead" {
                let frame = try XCTUnwrap(relayOutcome.deliveredFrame, id)
                XCTAssertThrowsError(
                    try PairingCrypto.decryptLocPayload(
                        frame: frame,
                        myPrivateKey: keysB.x25519PrivateKey,
                        peerPublicKey: keysA.x25519PrivateKey.publicKey
                    ),
                    id
                )
            } else if expected == "drop:replay_seq" {
                let frame = try XCTUnwrap(relayOutcome.deliveredFrame, id)
                let pt = try PairingCrypto.decryptLocPayload(
                    frame: frame,
                    myPrivateKey: keysB.x25519PrivateKey,
                    peerPublicKey: keysA.x25519PrivateKey.publicKey
                )
                let lastSeq = UInt32(try XCTUnwrap(persistedLastSeq))
                XCTAssertLessThanOrEqual(pt.seq, lastSeq, id)
            } else {
                XCTFail("Unhandled negative case: \(id) -> \(expected)")
            }
        }
    }

    // MARK: - 5. FRIEND_REQ Vectors (all 11)

    func testFriendReqVectors() throws {
        let root = try loadV13FixtureRoot()
        let (_, keysB, _, _, idB, tokenB, tokenExpiresB, nonceB) = try makeTestKeys(from: root)
        let vectors = try XCTUnwrap(root["friend_req_vectors"] as? [[String: Any]])
        XCTAssertEqual(vectors.count, 11)

        for vec in vectors {
            let id = try XCTUnwrap(vec["id"] as? String)
            let now = UInt32(try XCTUnwrap(vec["now_unix_sec"] as? Int))
            let receiverId = try XCTUnwrap(Data(hexString: try XCTUnwrap(vec["receiver_id"] as? String)))
            let frameHex = try XCTUnwrap(vec["frame_hex"] as? String)
            let expected = try XCTUnwrap(vec["expected"] as? String)
            let raw = try XCTUnwrap(Data(hexString: frameHex))

            // First pass through RelayEngine (validates wire header, max_hops, dst, expiry, Ed25519 sig before dedup)
            let relay = RelayEngine(ownId: receiverId, keyStore: try OrganizerKeyStore())
            let relayOutcome = relay.receive(rawFrame: raw, now: UInt64(now))

            if case let .drop(reason) = relayOutcome {
                XCTAssertEqual("drop:\(reason.rawValue)", expected, id)
                if id == "friend_req_bad_signature" {
                    XCTAssertEqual(relay.dedupCount, 0, "Bad FRIEND_REQ signature must NOT poison dedup")
                }
                continue
            }

            let frame = try XCTUnwrap(relayOutcome.deliveredFrame, id)

            // Configure PairingEngine on B
            let pairingB = PairingEngine(
                ownId: idB,
                deviceKeys: keysB,
                randomBytesProvider: { count in count == 16 ? nonceB : PairingEngine.defaultRandomBytes(count) }
            )
            let effectiveTokenExpiry = UInt32((vec["token_expires_unix_sec"] as? Int) ?? Int(tokenExpiresB))
            pairingB.setActiveQRToken(token: tokenB, expiresAt: effectiveTokenExpiry, issuedAt: 1_797_064_800)

            if (vec["token_already_used"] as? Bool) == true {
                pairingB.markTokenConsumed(tokenB, expiresAt: effectiveTokenExpiry)
                // Re-attach token so we specifically test used_token detection
                pairingB.setActiveQRToken(token: tokenB, expiresAt: effectiveTokenExpiry, issuedAt: 1_797_064_800)
            }

            if (vec["prompt_already_active"] as? Bool) == true {
                // Open an active prompt first using the valid frame at a valid time
                let _ = pairingB.handleIncomingFriendReq(frame, now: 1_797_064_800)
                XCTAssertNotNil(pairingB.activeInboundPrompt)
            }

            var existingKeys: (ik: Data?, xpk: Data?)? = nil
            if let existingIkHex = vec["existing_friend_ik_hex"] as? String,
               let existingXpkHex = vec["existing_friend_xpk_hex"] as? String {
                existingKeys = (
                    ik: try XCTUnwrap(Data(hexString: existingIkHex)),
                    xpk: try XCTUnwrap(Data(hexString: existingXpkHex))
                )
            }

            let outcome = pairingB.handleIncomingFriendReq(frame, existingFriendKeys: existingKeys, now: now)
            XCTAssertEqual(outcome.fixtureExpectedString, expected, id)

            if id == "friend_req_valid_direct" {
                XCTAssertEqual(frame.signedBytes().hexString, vec["signed_bytes_hex"] as? String)
                XCTAssertEqual(frame.friendReqPayload?.displayName, "Alex!")
                if case let .promptAndSendAck(prompt, ackFrame) = outcome {
                    XCTAssertEqual(prompt.peerFingerprint8, vec["sender_ik_fp8"] as? String)
                    XCTAssertEqual(prompt.sasCode, "247822")
                    XCTAssertEqual(ackFrame.type, .friendAck)
                    XCTAssertEqual(ackFrame.maxHops, 0)
                } else {
                    XCTFail("Expected .promptAndSendAck for \(id)")
                }
            }
        }
    }

    // MARK: - 6. FRIEND_ACK Vectors (all 5)

    func testFriendAckVectors() throws {
        let root = try loadV13FixtureRoot()
        let (keysA, keysB, _, idA, idB, tokenB, _, _) = try makeTestKeys(from: root)
        let vectors = try XCTUnwrap(root["friend_ack_vectors"] as? [[String: Any]])
        XCTAssertEqual(vectors.count, 5)

        for vec in vectors {
            let id = try XCTUnwrap(vec["id"] as? String)
            let now = UInt32(try XCTUnwrap(vec["now_unix_sec"] as? Int))
            let pendingReqId = try XCTUnwrap(Data(hexString: try XCTUnwrap(vec["pending_req_msg_id"] as? String)))
            let raw = try XCTUnwrap(Data(hexString: try XCTUnwrap(vec["frame_hex"] as? String)))
            let expected = try XCTUnwrap(vec["expected"] as? String)

            // Decode wire frame
            let frame: LinkUpFrame
            do {
                frame = try LinkUpFrame.decode(raw)
            } catch let error as FrameValidationError {
                let relay = RelayEngine(ownId: idA, keyStore: try OrganizerKeyStore())
                XCTAssertEqual(relay.receive(rawFrame: raw, now: UInt64(now)).fixtureExpectedString, expected, id)
                _ = error
                continue
            }

            let pairingA = PairingEngine(
                ownId: idA,
                deviceKeys: keysA,
                randomBytesProvider: { count in count == 8 ? pendingReqId : PairingEngine.defaultRandomBytes(count) }
            )
            _ = try pairingA.startOutboundPairing(
                peerUserId: idB,
                peerDisplayName: "Bella",
                peerX25519PublicKey: keysB.x25519PublicKeyData,
                peerEd25519PublicKey: keysB.ed25519PublicKeyData,
                token: tokenB,
                ownName: "Alex!",
                now: 1_797_064_800
            )

            let outcome = pairingA.handleIncomingFriendAck(frame, now: now)
            XCTAssertEqual(outcome.fixtureExpectedString, expected, id)

            if id == "friend_ack_valid_direct" {
                XCTAssertEqual(frame.signedBytes().hexString, vec["signed_bytes_hex"] as? String)
                if case let .showSAS(session) = outcome {
                    XCTAssertEqual(session.sasCode, "247822")
                } else {
                    XCTFail("Expected .showSAS for \(id)")
                }
            }
        }
    }

    // MARK: - 7. FRIEND_CONFIRM Vectors (all 5, incl. hold:pending_confirm)

    func testFriendConfirmVectors() throws {
        let root = try loadV13FixtureRoot()
        let (_, keysB, _, _, idB, tokenB, tokenExpiresB, nonceB) = try makeTestKeys(from: root)
        let reqVectors = try XCTUnwrap(root["friend_req_vectors"] as? [[String: Any]])
        let validReqHex = try XCTUnwrap(reqVectors.first { ($0["id"] as? String) == "friend_req_valid_direct" }?["frame_hex"] as? String)
        let validReqFrame = try LinkUpFrame.decode(try XCTUnwrap(Data(hexString: validReqHex)))

        let vectors = try XCTUnwrap(root["friend_confirm_vectors"] as? [[String: Any]])
        XCTAssertEqual(vectors.count, 5)

        for vec in vectors {
            let id = try XCTUnwrap(vec["id"] as? String)
            let now = UInt32(try XCTUnwrap(vec["now_unix_sec"] as? Int))
            let bConfirmed = try XCTUnwrap(vec["b_user_confirmed"] as? Bool)
            let raw = try XCTUnwrap(Data(hexString: try XCTUnwrap(vec["frame_hex"] as? String)))
            let expected = try XCTUnwrap(vec["expected"] as? String)

            let frame: LinkUpFrame
            do {
                frame = try LinkUpFrame.decode(raw)
            } catch {
                let relay = RelayEngine(ownId: idB, keyStore: try OrganizerKeyStore())
                XCTAssertEqual(relay.receive(rawFrame: raw, now: UInt64(now)).fixtureExpectedString, expected, id)
                continue
            }

            let pairingB = PairingEngine(
                ownId: idB,
                deviceKeys: keysB,
                randomBytesProvider: { count in count == 16 ? nonceB : PairingEngine.defaultRandomBytes(count) }
            )
            pairingB.setActiveQRToken(token: tokenB, expiresAt: tokenExpiresB, issuedAt: 1_797_064_800)
            let reqOutcome = pairingB.handleIncomingFriendReq(validReqFrame, now: 1_797_064_800)
            XCTAssertEqual(reqOutcome.fixtureExpectedString, "deliver", id)

            if bConfirmed {
                XCTAssertEqual(pairingB.confirmOnResponder(now: 1_797_064_803), .waitingForInitiatorConfirm)
            }

            let outcome = pairingB.handleIncomingFriendConfirm(frame, now: now)
            XCTAssertEqual(outcome.fixtureExpectedString, expected, id)

            if id == "friend_confirm_valid_direct" {
                XCTAssertEqual(frame.signedBytes().hexString, vec["signed_bytes_hex"] as? String)
                if case let .completed(peer, receipt) = outcome {
                    XCTAssertEqual(peer.displayName, "Alex!")
                    XCTAssertEqual(receipt.type, .receipt)
                    XCTAssertEqual(receipt.maxHops, 0)
                    XCTAssertEqual(receipt.receiptAcknowledgedMsgId, frame.msgId)
                } else {
                    XCTFail("Expected .completed for \(id)")
                }
            }
        }
    }

    // MARK: - 8. End-to-End A <-> B Pairing State Machine Tests

    func testEndToEndNormalBConfirmsFirstFlow() throws {
        let root = try loadV13FixtureRoot()
        let (keysA, keysB, _, idA, idB, _, _, _) = try makeTestKeys(from: root)

        let pairingA = PairingEngine(ownId: idA, deviceKeys: keysA)
        let pairingB = PairingEngine(ownId: idB, deviceKeys: keysB)

        // B displays v=2 QR; A scans it
        let qrURI = pairingB.buildPairV2URI(displayName: "Bella", now: 1_000)
        let scanned = try QRPayload.decodeURI(qrURI)

        // A sends FRIEND_REQ
        let (reqFrame, _) = try pairingA.startOutboundPairing(scannedV2: scanned, ownName: "Alex", now: 1_001)
        let reqWire = try reqFrame.encode()

        // B receives FRIEND_REQ -> opens SAS prompt + emits FRIEND_ACK
        let reqOutcome = pairingB.handleIncomingFriendReq(try LinkUpFrame.decode(reqWire), now: 1_002)
        guard case let .promptAndSendAck(promptB, ackFrame) = reqOutcome else {
            return XCTFail("Expected .promptAndSendAck")
        }

        // A receives FRIEND_ACK -> computes identical 6-digit SAS
        let ackOutcome = pairingA.handleIncomingFriendAck(try LinkUpFrame.decode(try ackFrame.encode()), now: 1_003)
        guard case let .showSAS(sessionA) = ackOutcome else {
            return XCTFail("Expected .showSAS")
        }
        XCTAssertEqual(sessionA.sasCode, promptB.sasCode)

        // B confirms first -> waiting for A's FRIEND_CONFIRM
        XCTAssertEqual(pairingB.confirmOnResponder(now: 1_004), .waitingForInitiatorConfirm)

        // A confirms -> sends FRIEND_CONFIRM (A is still Pending, not persisted yet)
        let confirmFrame = try XCTUnwrap(try pairingA.confirmOnInitiator(now: 1_005))
        XCTAssertNotNil(pairingA.outboundSession)

        // B receives FRIEND_CONFIRM -> completes + emits direct RECEIPT (max_hops == 0)
        let confirmOutcome = pairingB.handleIncomingFriendConfirm(try LinkUpFrame.decode(try confirmFrame.encode()), now: 1_006)
        guard case let .completed(peerOnB, receiptFrame) = confirmOutcome else {
            return XCTFail("Expected B to complete")
        }
        XCTAssertEqual(peerOnB.userId, idA)
        XCTAssertEqual(peerOnB.ed25519PublicKey, keysA.ed25519PublicKeyData)
        XCTAssertEqual(receiptFrame.maxHops, 0)

        // A receives direct RECEIPT -> completes pairing
        let relayA = RelayEngine(ownId: idA, keyStore: try OrganizerKeyStore())
        let relayReceipt = relayA.receive(rawFrame: try receiptFrame.encode(), now: UInt32(1_007))
        let deliveredReceipt = try XCTUnwrap(relayReceipt.deliveredFrame)
        let receiptOutcome = pairingA.handleIncomingReceipt(deliveredReceipt)
        guard case let .completed(peerOnA) = receiptOutcome else {
            return XCTFail("Expected A to complete on RECEIPT")
        }
        XCTAssertEqual(peerOnA.userId, idB)
        XCTAssertEqual(peerOnA.ed25519PublicKey, keysB.ed25519PublicKeyData)
        XCTAssertNil(pairingA.outboundSession)
    }

    func testEndToEndAConfirmsBeforeBOutOfOrderHoldAndReceipt() throws {
        let root = try loadV13FixtureRoot()
        let (keysA, keysB, _, idA, idB, _, _, _) = try makeTestKeys(from: root)

        let pairingA = PairingEngine(ownId: idA, deviceKeys: keysA)
        let pairingB = PairingEngine(ownId: idB, deviceKeys: keysB)

        let qrURI = pairingB.buildPairV2URI(displayName: "Bella", now: 2_000)
        let (reqFrame, _) = try pairingA.startOutboundPairing(scannedV2: try QRPayload.decodeURI(qrURI), ownName: "Alex", now: 2_001)
        guard case let .promptAndSendAck(_, ackFrame) = pairingB.handleIncomingFriendReq(reqFrame, now: 2_002) else {
            return XCTFail("Expected promptAndSendAck")
        }
        guard case .showSAS = pairingA.handleIncomingFriendAck(ackFrame, now: 2_003) else {
            return XCTFail("Expected showSAS")
        }

        // A confirms BEFORE B taps Confirm
        let confirmFrame = try XCTUnwrap(try pairingA.confirmOnInitiator(now: 2_004))
        let holdOutcome = pairingB.handleIncomingFriendConfirm(confirmFrame, now: 2_005)
        XCTAssertEqual(holdOutcome, .heldPendingConfirm)
        XCTAssertNotNil(pairingB.activeInboundPrompt?.pendingConfirm)

        // Now B taps Confirm -> immediately completes and emits RECEIPT
        let bOutcome = pairingB.confirmOnResponder(now: 2_008)
        guard case let .completed(peerOnB, receiptFrame) = bOutcome else {
            return XCTFail("Expected immediate completion when B confirms with pendingConfirm held")
        }
        XCTAssertEqual(peerOnB.userId, idA)
        XCTAssertEqual(receiptFrame.receiptAcknowledgedMsgId, confirmFrame.msgId)

        // A receives RECEIPT -> completes
        guard case let .completed(peerOnA) = pairingA.handleIncomingReceipt(receiptFrame) else {
            return XCTFail("Expected A to complete on RECEIPT")
        }
        XCTAssertEqual(peerOnA.userId, idB)
    }

    func testEndToEndConfirmRetryEvery2Seconds() throws {
        let root = try loadV13FixtureRoot()
        let (keysA, keysB, _, idA, idB, _, _, _) = try makeTestKeys(from: root)

        let pairingA = PairingEngine(ownId: idA, deviceKeys: keysA)
        let pairingB = PairingEngine(ownId: idB, deviceKeys: keysB)

        let qrURI = pairingB.buildPairV2URI(displayName: "Bella", now: 3_000)
        let (reqFrame, _) = try pairingA.startOutboundPairing(scannedV2: try QRPayload.decodeURI(qrURI), ownName: "Alex", now: 3_001)
        guard case let .promptAndSendAck(_, ackFrame) = pairingB.handleIncomingFriendReq(reqFrame, now: 3_002) else {
            return XCTFail("Expected promptAndSendAck")
        }
        guard case .showSAS = pairingA.handleIncomingFriendAck(ackFrame, now: 3_003) else {
            return XCTFail("Expected showSAS")
        }

        _ = pairingB.confirmOnResponder(now: 3_004)
        let confirm1 = try XCTUnwrap(try pairingA.confirmOnInitiator(now: 3_005))

        // First confirm reaches B (receipt lost in transit)
        guard case .completed = pairingB.handleIncomingFriendConfirm(confirm1, now: 3_006) else {
            return XCTFail("Expected B to complete on confirm1")
        }

        // At t+1 (3_006), retry is NOT due yet
        XCTAssertNil(try pairingA.buildRetryConfirmIfDue(now: 3_006))

        // At t+2 (3_007), retry emits fresh FRIEND_CONFIRM with new msg_id
        let confirm2 = try XCTUnwrap(try pairingA.buildRetryConfirmIfDue(now: 3_007))
        XCTAssertNotEqual(confirm2.msgId, confirm1.msgId)

        // B re-emits direct RECEIPT within 60 s window
        guard case let .completed(_, receipt2) = pairingB.handleIncomingFriendConfirm(confirm2, now: 3_008) else {
            return XCTFail("Expected B to re-emit RECEIPT on confirm2 retry")
        }
        XCTAssertEqual(receipt2.receiptAcknowledgedMsgId, confirm2.msgId)

        // A completes on receipt2
        guard case .completed = pairingA.handleIncomingReceipt(receipt2) else {
            return XCTFail("Expected A to complete on retried RECEIPT")
        }
    }

    func testDeclineAndTimeoutConsumeTokenAcrossRestart() throws {
        let root = try loadV13FixtureRoot()
        let (keysA, keysB, _, idA, idB, _, _, _) = try makeTestKeys(from: root)

        let tokenCacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-pairing-tokens-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tokenCacheURL) }

        let pairingA = PairingEngine(ownId: idA, deviceKeys: keysA)

        // Case (a): Decline consumes token and persists across restart
        let qrURI: String
        let tokenBytes: Data
        let tokenExpiry: UInt32
        let reqFrame: LinkUpFrame
        do {
            let pairingB1 = PairingEngine(
                ownId: idB,
                deviceKeys: keysB,
                consumedTokensStorageURL: tokenCacheURL
            )
            qrURI = pairingB1.buildPairV2URI(displayName: "Bella", now: 4_000)
            let active = try XCTUnwrap(pairingB1.activeQRToken)
            tokenBytes = active.token
            tokenExpiry = active.expiresAt

            (reqFrame, _) = try pairingA.startOutboundPairing(
                scannedV2: try QRPayload.decodeURI(qrURI),
                ownName: "Alex",
                now: 4_001
            )
            guard case .promptAndSendAck = pairingB1.handleIncomingFriendReq(reqFrame, now: 4_002) else {
                return XCTFail("Expected promptAndSendAck")
            }
            pairingB1.declineOnResponder(now: 4_003)
            XCTAssertNil(pairingB1.activeInboundPrompt)
            pairingB1.flushPersistence()
        }

        // Restart B with same persisted replay cache URL -> replayed token MUST be dropped as used_token
        let pairingB2 = PairingEngine(
            ownId: idB,
            deviceKeys: keysB,
            consumedTokensStorageURL: tokenCacheURL,
            initialNow: 4_004
        )
        pairingB2.setActiveQRToken(token: tokenBytes, expiresAt: tokenExpiry, issuedAt: 4_000)
        XCTAssertEqual(pairingB2.handleIncomingFriendReq(reqFrame, now: 4_005), .drop(.usedToken))

        // Case (b): 60 s timeout consumes token and clears prompt
        let qrURI2 = pairingB2.buildPairV2URI(displayName: "Bella", now: 4_010)
        let token2 = try XCTUnwrap(pairingB2.activeQRToken)
        let (reqFrame2, _) = try pairingA.startOutboundPairing(
            scannedV2: try QRPayload.decodeURI(qrURI2),
            ownName: "Alex",
            now: 4_011
        )
        guard case .promptAndSendAck = pairingB2.handleIncomingFriendReq(reqFrame2, now: 4_012) else {
            return XCTFail("Expected promptAndSendAck")
        }
        let timeoutEvents = pairingB2.tickTimeouts(now: 4_073) // > 4_012 + 60
        XCTAssertEqual(timeoutEvents, [.inboundPromptTimeout(peerDisplayName: "Alex")])
        XCTAssertNil(pairingB2.activeInboundPrompt)
        XCTAssertTrue(pairingB2.isTokenConsumed(token2.token, now: 4_073))
    }

    func testLegacyV1KeylessFriendUpgradesViaFullSAS() throws {
        let root = try loadV13FixtureRoot()
        let (keysA, keysB, _, idA, idB, _, _, _) = try makeTestKeys(from: root)

        let pairingA = PairingEngine(ownId: idA, deviceKeys: keysA)
        let pairingB = PairingEngine(ownId: idB, deviceKeys: keysB)

        let qrURI = pairingB.buildPairV2URI(displayName: "Bella", now: 5_000)
        let (reqFrame, _) = try pairingA.startOutboundPairing(
            scannedV2: try QRPayload.decodeURI(qrURI),
            ownName: "Alex",
            now: 5_001
        )

        // Legacy v=1 friend stored on B with nil ik & nil xpk -> allowed to upgrade via full SAS
        let reqOutcome = pairingB.handleIncomingFriendReq(
            reqFrame,
            existingFriendKeys: (ik: nil, xpk: nil),
            now: 5_002
        )
        guard case let .promptAndSendAck(promptB, ackFrame) = reqOutcome else {
            return XCTFail("Legacy keyless v=1 friend should be allowed to upgrade via SAS")
        }

        guard case let .showSAS(sessionA) = pairingA.handleIncomingFriendAck(ackFrame, now: 5_003) else {
            return XCTFail("Expected showSAS")
        }
        XCTAssertEqual(sessionA.sasCode, promptB.sasCode)

        _ = pairingB.confirmOnResponder(now: 5_004)
        let confirmFrame = try XCTUnwrap(try pairingA.confirmOnInitiator(now: 5_005))
        guard case let .completed(upgradedOnB, receipt) = pairingB.handleIncomingFriendConfirm(confirmFrame, now: 5_006) else {
            return XCTFail("Expected legacy upgrade completion on B")
        }
        XCTAssertEqual(upgradedOnB.ed25519PublicKey, keysA.ed25519PublicKeyData)
        XCTAssertEqual(upgradedOnB.x25519PublicKey, keysA.x25519PublicKeyData)

        guard case let .completed(upgradedOnA) = pairingA.handleIncomingReceipt(receipt) else {
            return XCTFail("Expected legacy upgrade completion on A")
        }
        XCTAssertEqual(upgradedOnA.ed25519PublicKey, keysB.ed25519PublicKeyData)
    }

    // MARK: - 9. End-to-End AppState LOW-2 Integration Tests (Workstream B)

    @MainActor
    func testAppStateEndToEndMutualPairingV2WithSASAndKeyPersistence() throws {
        let suiteA = "org.linkup.tests.low2.appA.\(UUID().uuidString)"
        let suiteB = "org.linkup.tests.low2.appB.\(UUID().uuidString)"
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

        // 1. B shows v=2 QR, A scans it -> sends FRIEND_REQ (0x05)
        appB.refreshPairingV2Token()
        let qrV2 = appB.ownPairingV2URI
        let scanResult = appA.handleScannedQRURI(qrV2)
        guard case .success(.pairingRequested(let peerName)) = scanResult else {
            return XCTFail("Expected .pairingRequested, got \(scanResult)")
        }
        XCTAssertEqual(peerName, "Bella")
        XCTAssertNotNil(appA.activeInitiatorPairing)
        XCTAssertFalse(appA.isPaired(appB.ownUserId), "A must not persist B before mutual confirmation")

        let reqFrame = try XCTUnwrap(
            appA.relayEngine.eligibleFrames(for: appB.ownUserId, now: now).first { $0.type == .friendReq }
        )

        // 2. B receives FRIEND_REQ -> opens SAS prompt & queues FRIEND_ACK (0x06)
        appB.handleIncomingRawFrame(try reqFrame.encode(), fromPeerId: appA.ownUserId)
        let promptB = try XCTUnwrap(appB.activeResponderPrompt)
        XCTAssertEqual(promptB.peerDisplayName, "Alex")

        let ackFrame = try XCTUnwrap(
            appB.relayEngine.eligibleFrames(for: appA.ownUserId, now: now).first { $0.type == .friendAck }
        )

        // 3. A receives FRIEND_ACK -> displays matching 6-digit SAS
        appA.handleIncomingRawFrame(try ackFrame.encode(), fromPeerId: appB.ownUserId)
        let sessionA = try XCTUnwrap(appA.activeInitiatorPairing)
        XCTAssertEqual(sessionA.sasCode, promptB.sasCode)

        // 4. A confirms FIRST (out-of-order) -> sends FRIEND_CONFIRM (0x07), held on B until B confirms
        appA.confirmInitiatorSAS()
        XCTAssertEqual(appA.activeInitiatorPairing?.userConfirmed, true)
        let confirmFrame = try XCTUnwrap(
            appA.relayEngine.eligibleFrames(for: appB.ownUserId, now: now).first { $0.type == .friendConfirm }
        )
        appB.handleIncomingRawFrame(try confirmFrame.encode(), fromPeerId: appA.ownUserId)
        XCTAssertNotNil(appB.activeResponderPrompt, "B must hold FRIEND_CONFIRM until user taps Confirm")
        XCTAssertFalse(appB.isPaired(appA.ownUserId))

        // 5. B confirms -> persists A with keys & emits direct RECEIPT (0x02)
        appB.confirmResponderSAS()
        XCTAssertNil(appB.activeResponderPrompt)
        let friendAOnB = try XCTUnwrap(appB.pairedFriends.first { $0.id == appA.ownUserId })
        XCTAssertEqual(friendAOnB.displayName, "Alex")
        XCTAssertEqual(friendAOnB.ed25519PublicKey, appA.pairingEngine.deviceKeys.ed25519PublicKeyData)
        XCTAssertEqual(friendAOnB.x25519PublicKey, appA.pairingEngine.deviceKeys.x25519PublicKeyData)

        let receiptFrame = try XCTUnwrap(
            appB.relayEngine.eligibleFrames(for: appA.ownUserId, now: now).first { $0.type == .receipt }
        )

        // 6. A receives RECEIPT -> persists B with keys & clears pending state
        appA.handleIncomingRawFrame(try receiptFrame.encode(), fromPeerId: appB.ownUserId)
        XCTAssertNil(appA.activeInitiatorPairing)
        XCTAssertEqual(appA.pairingStatusBanner, "Added Bella")
        let friendBOnA = try XCTUnwrap(appA.pairedFriends.first { $0.id == appB.ownUserId })
        XCTAssertEqual(friendBOnA.displayName, "Bella")
        XCTAssertEqual(friendBOnA.ed25519PublicKey, appB.pairingEngine.deviceKeys.ed25519PublicKeyData)
        XCTAssertEqual(friendBOnA.x25519PublicKey, appB.pairingEngine.deviceKeys.x25519PublicKeyData)
    }

    @MainActor
    func testAppStateOutboundAckTimeoutSetsUpdateHintBanner() throws {
        let suiteA = "org.linkup.tests.low2.timeoutA.\(UUID().uuidString)"
        let suiteB = "org.linkup.tests.low2.timeoutB.\(UUID().uuidString)"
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

        let qrV2 = appB.ownPairingV2URI
        _ = appA.handleScannedQRURI(qrV2)
        let createdAt = try XCTUnwrap(appA.activeInitiatorPairing?.createdAt)

        // Advance past 30 s FRIEND_ACK timeout
        appA.tickPairing(now: createdAt &+ 31)
        XCTAssertNil(appA.activeInitiatorPairing)
        XCTAssertEqual(appA.pairingStatusBanner, "The other person needs to update or scan your QR.")
    }
}
