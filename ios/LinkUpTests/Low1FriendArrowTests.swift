import CryptoKit
import Foundation
import XCTest
@testable import LinkUp

final class Low1FriendArrowTests: XCTestCase {
    // MARK: - Helpers

    private func loadV13FixtureRoot() throws -> [String: Any] {
        // #filePath = <repo>/ios/LinkUpTests/Low1FriendArrowTests.swift
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LinkUpTests
            .deletingLastPathComponent() // ios
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("fixtures", isDirectory: true)
            .appendingPathComponent("ble-v1.3.json")
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func makeTestPair() throws -> (
        idA: Data,
        idB: Data,
        keysA: DeviceKeyStore,
        keysB: DeviceKeyStore
    ) {
        let idA = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let idB = try XCTUnwrap(Data(hexString: "b2b2b2b2b2b2b2b2"))
        return (idA, idB, DeviceKeyStore(), DeviceKeyStore())
    }

    // MARK: - 1. Bearing & Haversine Math Vectors (fixtures/ble-v1.3.json)

    func testBearingMathVectors() throws {
        let root = try loadV13FixtureRoot()
        let vectors = try XCTUnwrap(root["bearing_math_vectors"] as? [[String: Any]])
        XCTAssertEqual(vectors.count, 3)

        for vec in vectors {
            let id = try XCTUnwrap(vec["id"] as? String)
            let fromLat = try XCTUnwrap(vec["from_lat"] as? Double)
            let fromLon = try XCTUnwrap(vec["from_lon"] as? Double)
            let toLat = try XCTUnwrap(vec["to_lat"] as? Double)
            let toLon = try XCTUnwrap(vec["to_lon"] as? Double)
            let heading = try XCTUnwrap(vec["compass_heading_deg"] as? Double)
            let expectedBearing = try XCTUnwrap(vec["bearing_deg"] as? Double)
            let expectedRelative = try XCTUnwrap(vec["relative_arrow_deg"] as? Double)
            let expectedDistance = try XCTUnwrap(vec["distance_m"] as? Double)

            let bearing = FriendDirectionMath.greatCircleBearingDegrees(
                fromLat: fromLat,
                fromLon: fromLon,
                toLat: toLat,
                toLon: toLon
            )
            let relative = FriendDirectionMath.relativeArrowDegrees(
                bearingDegrees: bearing,
                compassHeadingDegrees: heading
            )
            let distance = FriendDirectionMath.haversineDistanceMeters(
                fromLat: fromLat,
                fromLon: fromLon,
                toLat: toLat,
                toLon: toLon
            )

            XCTAssertEqual(bearing, expectedBearing, accuracy: 1e-4, "bearing mismatch for \(id)")
            XCTAssertEqual(relative, expectedRelative, accuracy: 1e-4, "relative arrow mismatch for \(id)")
            XCTAssertEqual(distance, expectedDistance, accuracy: 0.01, "distance mismatch for \(id)")
        }

        // Quantization to nearest 100 (≈ 1.1 m)
        XCTAssertEqual(FriendDirectionMath.quantizeCoordE7(43.9421049), 439_421_000)
        XCTAssertEqual(FriendDirectionMath.quantizeCoordE7(-33.8688249), -338_688_200)
    }

    // MARK: - 2. Default OFF & Keyless / Non-Friend Rejection

    func testDefaultOffAndKeylessPeerRejection() throws {
        let (idA, idB, keysA, keysB) = try makeTestPair()
        let engineA = LocationSharingEngine(ownId: idA, deviceKeys: keysA)
        let engineB = LocationSharingEngine(ownId: idB, deviceKeys: keysB)
        let now: UInt32 = 1_797_064_800

        // Default OFF must refuse to emit any LOC frame
        XCTAssertNil(engineA.activeSharingPeerId)
        XCTAssertNil(engineA.produceLocationFrameIfDue(latitude: 43.9421, longitude: 28.63145, accuracyMeters: 5.0, now: now))

        // Invalid key length refused by enableSharing
        XCTAssertFalse(engineA.enableSharing(with: idB, peerX25519PublicKey: Data([0x01, 0x02]), now: now))
        XCTAssertNil(engineA.activeSharingPeerId)

        // Enable with valid key and produce frame
        XCTAssertTrue(engineA.enableSharing(with: idB, peerX25519PublicKey: keysB.x25519PublicKeyData, now: now))
        let frame = try XCTUnwrap(engineA.produceLocationFrameIfDue(latitude: 43.9421, longitude: 28.63145, accuracyMeters: 8.5, now: now))

        // Receiver rejects when sender has nil X25519 key (non-friend or legacy v1 keyless friend)
        XCTAssertEqual(
            engineB.handleIncomingLocFrame(frame, senderX25519PublicKey: nil, now: now + 1),
            .drop(.unauthorizedPeer)
        )
        XCTAssertEqual(engineB.freshness(for: idA, now: now + 1).state, .unknown)
    }

    // MARK: - 3. Opt-In Sharing, 82 B Wire Frame & Freshness States

    func testOptInSharingProduces82ByteFrameAndFreshFix() throws {
        let (idA, idB, keysA, keysB) = try makeTestPair()
        let engineA = LocationSharingEngine(ownId: idA, deviceKeys: keysA)
        let engineB = LocationSharingEngine(ownId: idB, deviceKeys: keysB)
        let now: UInt32 = 1_797_064_800

        XCTAssertTrue(engineA.enableSharing(with: idB, peerX25519PublicKey: keysB.x25519PublicKeyData, now: now))
        let frame = try XCTUnwrap(
            engineA.produceLocationFrameIfDue(latitude: 43.942103, longitude: 28.631454, accuracyMeters: 8.5, now: now)
        )
        let wire = try frame.encode()
        XCTAssertEqual(wire.count, 82)
        XCTAssertEqual(frame.type, .loc)
        XCTAssertEqual(frame.maxHops, 0)
        XCTAssertEqual(frame.ttlSec, 30)

        // Cadence gate: < 3 s refused
        XCTAssertNil(engineA.produceLocationFrameIfDue(latitude: 43.9430, longitude: 28.6320, accuracyMeters: 5.0, now: now + 2))
        // < 10 s and moved < 2 m refused
        XCTAssertNil(engineA.produceLocationFrameIfDue(latitude: 43.942104, longitude: 28.631455, accuracyMeters: 5.0, now: now + 5))
        // >= 10 s heartbeat allowed even without movement
        XCTAssertNotNil(engineA.produceLocationFrameIfDue(latitude: 43.942104, longitude: 28.631455, accuracyMeters: 5.0, now: now + 10))

        let decodedWire = try LinkUpFrame.decode(wire)
        let rxOutcome = engineB.handleIncomingLocFrame(
            decodedWire,
            senderX25519PublicKey: keysA.x25519PublicKeyData,
            now: now + 1
        )
        guard case let .updated(fix) = rxOutcome else {
            return XCTFail("Expected .updated(fix), got \(rxOutcome)")
        }
        XCTAssertEqual(fix.peerId, idA)
        XCTAssertEqual(fix.latitude, 43.9421, accuracy: 1e-6)
        XCTAssertEqual(fix.longitude, 28.63145, accuracy: 1e-6)
        XCTAssertEqual(fix.accuracyMeters, 8.5, accuracy: 0.1)

        // Fresh (0...15 s), Aging (16...60 s), Unknown (> 60 s purged from RAM)
        XCTAssertEqual(engineB.freshness(for: idA, now: now + 10).state, .fresh(ageSeconds: 9))
        XCTAssertEqual(engineB.freshness(for: idA, now: now + 25).state, .aging(ageSeconds: 24))
        let purged = engineB.freshness(for: idA, now: now + 62)
        XCTAssertNil(purged.fix)
        XCTAssertEqual(purged.state, .unknown)
    }

    // MARK: - 4. Persisted Sequence Replay Protection Across Restart & Key Rotation

    func testPersistedSequenceReplayAcrossRestartAndKeyRotation() throws {
        let seqURLA = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-loc-seq-a-\(UUID().uuidString).json")
        let seqURLB = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-loc-seq-b-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: seqURLA)
            try? FileManager.default.removeItem(at: seqURLB)
        }

        let (idA, idB, keysA, keysB) = try makeTestPair()
        let now: UInt32 = 1_797_064_800

        let frame1: LinkUpFrame
        do {
            let engineA1 = LocationSharingEngine(ownId: idA, deviceKeys: keysA, sequenceStorageURL: seqURLA)
            let engineB1 = LocationSharingEngine(ownId: idB, deviceKeys: keysB, sequenceStorageURL: seqURLB)

            XCTAssertTrue(engineA1.enableSharing(with: idB, peerX25519PublicKey: keysB.x25519PublicKeyData, now: now))
            frame1 = try XCTUnwrap(engineA1.produceLocationFrameIfDue(latitude: 43.9421, longitude: 28.63145, accuracyMeters: 5.0, now: now))

            guard case .updated = engineB1.handleIncomingLocFrame(frame1, senderX25519PublicKey: keysA.x25519PublicKeyData, now: now + 1) else {
                return XCTFail("Expected first frame to succeed")
            }
        }

        // Restart B -> replaying frame1 (seq == 1 <= persisted last_rx_seq 1) MUST drop as replay_seq
        let engineB2 = LocationSharingEngine(ownId: idB, deviceKeys: keysB, sequenceStorageURL: seqURLB)
        XCTAssertEqual(
            engineB2.handleIncomingLocFrame(frame1, senderX25519PublicKey: keysA.x25519PublicKeyData, now: now + 2),
            .drop(.replaySeq)
        )

        // Restart A -> next_tx_seq continues monotonically at seq 2 -> B2 accepts!
        let engineA2 = LocationSharingEngine(ownId: idA, deviceKeys: keysA, sequenceStorageURL: seqURLA)
        XCTAssertTrue(engineA2.enableSharing(with: idB, peerX25519PublicKey: keysB.x25519PublicKeyData, now: now + 5))
        let frame2 = try XCTUnwrap(engineA2.produceLocationFrameIfDue(latitude: 43.9425, longitude: 28.6318, accuracyMeters: 5.0, now: now + 5))
        guard case .updated = engineB2.handleIncomingLocFrame(frame2, senderX25519PublicKey: keysA.x25519PublicKeyData, now: now + 6) else {
            return XCTFail("Expected post-restart seq 2 frame to be accepted")
        }

        // Rotate A's X25519 key -> new key fingerprint resets seq to 1 cleanly on both sides
        let rotatedKeysA = DeviceKeyStore()
        let engineARotated = LocationSharingEngine(ownId: idA, deviceKeys: rotatedKeysA, sequenceStorageURL: seqURLA)
        XCTAssertTrue(engineARotated.enableSharing(with: idB, peerX25519PublicKey: keysB.x25519PublicKeyData, now: now + 10))
        let frameRotated = try XCTUnwrap(engineARotated.produceLocationFrameIfDue(latitude: 43.9430, longitude: 28.6320, accuracyMeters: 5.0, now: now + 10))
        guard case .updated = engineB2.handleIncomingLocFrame(frameRotated, senderX25519PublicKey: rotatedKeysA.x25519PublicKeyData, now: now + 11) else {
            return XCTFail("Expected rotated-key seq 1 frame to be accepted under new fingerprint")
        }
    }

    // MARK: - 5. FLAG_STOP Revocation Immediately Erases Receiver RAM Cache

    func testFlagStopErasesReceiverRAMCache() throws {
        let (idA, idB, keysA, keysB) = try makeTestPair()
        let engineA = LocationSharingEngine(ownId: idA, deviceKeys: keysA)
        let engineB = LocationSharingEngine(ownId: idB, deviceKeys: keysB)
        let now: UInt32 = 1_797_064_800

        XCTAssertTrue(engineA.enableSharing(with: idB, peerX25519PublicKey: keysB.x25519PublicKeyData, now: now))
        let fixFrame = try XCTUnwrap(engineA.produceLocationFrameIfDue(latitude: 43.9421, longitude: 28.63145, accuracyMeters: 5.0, now: now))
        guard case .updated = engineB.handleIncomingLocFrame(fixFrame, senderX25519PublicKey: keysA.x25519PublicKeyData, now: now + 1) else {
            return XCTFail("Expected fix update")
        }
        XCTAssertNotNil(engineB.freshness(for: idA, now: now + 2).fix)

        // Disable sharing -> emits encrypted FLAG_STOP
        let stopFrame = try XCTUnwrap(engineA.disableSharing(now: now + 3))
        XCTAssertNil(engineA.activeSharingPeerId)
        XCTAssertEqual(
            engineB.handleIncomingLocFrame(stopFrame, senderX25519PublicKey: keysA.x25519PublicKeyData, now: now + 4),
            .stopped(peerId: idA)
        )
        let afterStop = engineB.freshness(for: idA, now: now + 4)
        XCTAssertNil(afterStop.fix)
        XCTAssertEqual(afterStop.state, .unknown)
    }

    // MARK: - 6. 15-Min Auto-Expiry & > 25 m Accuracy Gate

    func testFifteenMinuteAutoExpiryAndAccuracyGate() throws {
        let (idA, idB, keysA, keysB) = try makeTestPair()
        let engineA = LocationSharingEngine(ownId: idA, deviceKeys: keysA)
        let engineB = LocationSharingEngine(ownId: idB, deviceKeys: keysB)
        let start: UInt32 = 1_797_064_800

        XCTAssertTrue(engineA.enableSharing(with: idB, peerX25519PublicKey: keysB.x25519PublicKeyData, now: start))

        // Accuracy > 25 m or < 0 refused
        XCTAssertNil(engineA.produceLocationFrameIfDue(latitude: 43.9421, longitude: 28.63145, accuracyMeters: 25.1, now: start))
        XCTAssertNil(engineA.produceLocationFrameIfDue(latitude: 43.9421, longitude: 28.63145, accuracyMeters: -1.0, now: start))

        // Before 15 min: tickExpiry returns nil
        XCTAssertNil(engineA.tickExpiry(now: start + 899))
        XCTAssertNotNil(engineA.activeSharingPeerId)

        // At 15 min (900 s): tickExpiry stops sharing & emits FLAG_STOP
        let expiryStop = try XCTUnwrap(engineA.tickExpiry(now: start + 900))
        XCTAssertNil(engineA.activeSharingPeerId)
        XCTAssertEqual(
            engineB.handleIncomingLocFrame(expiryStop, senderX25519PublicKey: keysA.x25519PublicKeyData, now: start + 901),
            .stopped(peerId: idA)
        )
    }

    // MARK: - 7. Zero Coordinate Leakage in LOG-v1 JSONL

    func testZeroCoordinateLeakageInEventLogger() throws {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-low1-redaction-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let (idA, idB, keysA, keysB) = try makeTestPair()
        let logger = EventLogger(deviceId: idB, fileURL: logURL)
        let relayB = RelayEngine(ownId: idB, keyStore: try OrganizerKeyStore(), eventLogger: logger)
        let locA = LocationSharingEngine(ownId: idA, deviceKeys: keysA)
        let locB = LocationSharingEngine(ownId: idB, deviceKeys: keysB)

        let now: UInt32 = 1_797_064_800
        XCTAssertTrue(locA.enableSharing(with: idB, peerX25519PublicKey: keysB.x25519PublicKeyData, now: now))

        // Sentinel coordinates: 44.426800, 26.102500
        let locFrame = try XCTUnwrap(
            locA.produceLocationFrameIfDue(latitude: 44.426800, longitude: 26.102500, accuracyMeters: 7.5, now: now)
        )
        let wire = try locFrame.encode()

        // Log TX & RX metadata through EventLogger + RelayEngine (explicit UInt64 `now`)
        logger.logTxFrame(
            msgId: locFrame.msgId,
            type: EventLogger.frameTypeName(locFrame.type),
            hop: 0,
            srcId: locFrame.srcId,
            dstId: locFrame.dstId,
            peerId: idB,
            chunks: 1,
            maxHops: 0
        )
        logger.logRxFrame(byteCount: wire.count, frame: locFrame, peerId: idA)
        let relayOutcome = relayB.receive(rawFrame: wire, now: UInt64(now + 1), peerId: idA)
        let delivered = try XCTUnwrap(relayOutcome.deliveredFrame)
        guard case .updated = locB.handleIncomingLocFrame(delivered, senderX25519PublicKey: keysA.x25519PublicKeyData, now: now + 1) else {
            return XCTFail("Expected LOC fix delivery")
        }
        logger.flush()

        let logText = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertFalse(logText.isEmpty)
        XCTAssertFalse(logText.contains("44.42"), "LOG-v1 MUST NOT contain latitude")
        XCTAssertFalse(logText.contains("26.10"), "LOG-v1 MUST NOT contain longitude")
        XCTAssertFalse(logText.contains("444268"), "LOG-v1 MUST NOT contain quantized lat_e7")
        XCTAssertFalse(logText.contains("261025"), "LOG-v1 MUST NOT contain quantized lon_e7")
    }

    // MARK: - 8. rx_seq persistence is throttled to one write per 10 s

    func testRxSequencePersistIsThrottledToTenSeconds() throws {
        let seqURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-loc-seq-throttle-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: seqURL) }

        let (idA, idB, keysA, keysB) = try makeTestPair()
        let now: UInt32 = 1_797_064_800
        let engineA = LocationSharingEngine(ownId: idA, deviceKeys: keysA)
        let engineB = LocationSharingEngine(ownId: idB, deviceKeys: keysB, sequenceStorageURL: seqURL)

        func persistedRxSeqs() -> [String: UInt32] {
            guard let data = try? Data(contentsOf: seqURL),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let seqs = root["rxSeqByKeyFp"] as? [String: NSNumber] else {
                return [:]
            }
            return seqs.mapValues { $0.uint32Value }
        }

        XCTAssertTrue(engineA.enableSharing(with: idB, peerX25519PublicKey: keysB.x25519PublicKeyData, now: now))

        let frame1 = try XCTUnwrap(engineA.produceLocationFrameIfDue(latitude: 43.94210, longitude: 28.63145, accuracyMeters: 5.0, now: now))
        guard case .updated = engineB.handleIncomingLocFrame(frame1, senderX25519PublicKey: keysA.x25519PublicKeyData, now: now + 1) else {
            return XCTFail("Expected first fix")
        }
        XCTAssertEqual(persistedRxSeqs().values.max(), 1, "first frame must persist immediately")

        // A second accepted frame 3 s later is kept in memory but throttled on disk.
        let frame2 = try XCTUnwrap(engineA.produceLocationFrameIfDue(latitude: 43.94215, longitude: 28.63145, accuracyMeters: 5.0, now: now + 3))
        guard case .updated = engineB.handleIncomingLocFrame(frame2, senderX25519PublicKey: keysA.x25519PublicKeyData, now: now + 4) else {
            return XCTFail("Expected second fix")
        }
        XCTAssertEqual(persistedRxSeqs().values.max(), 1, "rx_seq write within 10 s must be throttled")

        // >= 10 s after the last persisted write the next accepted frame flushes.
        let frame3 = try XCTUnwrap(engineA.produceLocationFrameIfDue(latitude: 43.94220, longitude: 28.63145, accuracyMeters: 5.0, now: now + 13))
        guard case .updated = engineB.handleIncomingLocFrame(frame3, senderX25519PublicKey: keysA.x25519PublicKeyData, now: now + 14) else {
            return XCTFail("Expected third fix")
        }
        XCTAssertEqual(persistedRxSeqs().values.max(), 3, "throttle window elapsed, latest seq flushed")
    }
}
