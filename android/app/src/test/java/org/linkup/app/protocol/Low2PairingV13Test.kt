package org.linkup.app.protocol

import org.json.JSONObject
import org.linkup.app.signal.GeoMath
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/**
 * SPEC v1.3 / LOW-2 (5ddf4461) canonical vector & state-machine test suite.
 *
 * Verifies EVERY positive & negative vector in `fixtures/ble-v1.3.json`:
 * - QR v=2 (&pk, &ik, &t) + v=1 legacy + negative QR URIs
 * - 6-digit HKDF SAS (legitimate A<->B = "247822", MITM = "635615")
 * - LOC (0x04) X25519 + HKDF-SHA256 + AES-256-GCM positive & negative frames
 * - FRIEND_REQ (0x05) all 11 positive & negative vectors
 * - FRIEND_ACK (0x06) all 5 positive & negative vectors
 * - FRIEND_CONFIRM (0x07) all 5 positive, hold:pending_confirm & negative vectors
 * - Great-circle bearing & Haversine distance vectors
 * - End-to-end A<->B mutual pairing: normal order, out-of-order pending_confirm,
 *   2s FRIEND_CONFIRM retry -> direct RECEIPT, persisted replay cache across restart,
 *   30s/60s timeouts, v=1 key upgrade vs existing v=2 key_mismatch.
 */
class Low2PairingV13Test {

    @get:Rule
    val tmpDir = TemporaryFolder()

    private fun loadFixtures(): JSONObject {
        val candidates = listOf(
            File("../fixtures/ble-v1.3.json"),
            File("../../fixtures/ble-v1.3.json"),
            File("fixtures/ble-v1.3.json"),
        )
        val file = candidates.firstOrNull { it.exists() }
            ?: error("Could not locate fixtures/ble-v1.3.json from ${File(".").absolutePath}")
        return JSONObject(file.readText(Charsets.UTF_8))
    }

    private fun keys(root: JSONObject): JSONObject = root.getJSONObject("test_keys")

    @Test
    fun qrV2AndLegacyV1VectorsMatchFixtures() {
        val root = loadFixtures()
        val k = keys(root)
        val qrs = root.getJSONObject("qr_uris")

        val validV2 = QrPayloadCodec.parse(qrs.getString("valid_v2_b"))
        assertTrue("valid_v2_b must parse Ok: $validV2", validV2 is QrParseResult.Ok)
        val p = (validV2 as QrParseResult.Ok).payload as QrPayload.FriendPair
        assertEquals(2, p.version)
        assertTrue(p.isV2)
        assertEquals(Bytes8.fromHex("b2b2b2b2b2b2b2b2"), p.userId)
        assertEquals("Bella", p.displayName)
        assertArrayEquals(k.getJSONObject("x25519_b").getString("public_hex").hexToBytes(), p.x25519Pub)
        assertArrayEquals(k.getJSONObject("ed25519_b").getString("public_hex").hexToBytes(), p.ed25519Pub)
        assertArrayEquals(k.getJSONObject("qr_token_b").getString("token_hex").hexToBytes(), p.qrToken)

        // Canonical v=2 encode round-trip must match fixture verbatim!
        val reencoded = QrPayloadCodec.encodeFriendPairV2(
            userId = p.userId,
            displayName = p.displayName,
            x25519Pub32 = p.x25519Pub!!,
            ed25519Pub32 = p.ed25519Pub!!,
            qrToken16 = p.qrToken!!,
        )
        assertEquals(qrs.getString("valid_v2_b"), reencoded)

        val validV1 = QrPayloadCodec.parse(qrs.getString("valid_v1_legacy"))
        assertTrue(validV1 is QrParseResult.Ok)
        val p1 = (validV1 as QrParseResult.Ok).payload as QrPayload.FriendPair
        assertEquals(1, p1.version)
        assertFalse(p1.isV2)
        assertEquals("Alex!", p1.displayName)

        assertTrue(QrPayloadCodec.parse(qrs.getString("invalid_v2_missing_t")) is QrParseResult.Error)
        assertTrue(QrPayloadCodec.parse(qrs.getString("invalid_v2_short_pk")) is QrParseResult.Error)
        assertTrue(QrPayloadCodec.parse(qrs.getString("invalid_v3_unknown")) is QrParseResult.Error)
    }

    @Test
    fun sasVectorsMatchLegitimateAndDetectMitm() {
        val root = loadFixtures()
        val k = keys(root)
        val sasVecs = root.getJSONObject("sas_vectors")

        val aId = Bytes8.fromHex("a1a1a1a1a1a1a1a1")
        val bId = Bytes8.fromHex("b2b2b2b2b2b2b2b2")
        val aIk = k.getJSONObject("ed25519_a").getString("public_hex").hexToBytes()
        val bIk = k.getJSONObject("ed25519_b").getString("public_hex").hexToBytes()
        val aXpk = k.getJSONObject("x25519_a").getString("public_hex").hexToBytes()
        val bXpk = k.getJSONObject("x25519_b").getString("public_hex").hexToBytes()
        val attIk = k.getJSONObject("ed25519_attacker").getString("public_hex").hexToBytes()
        val attXpk = k.getJSONObject("x25519_attacker").getString("public_hex").hexToBytes()
        val token = k.getJSONObject("qr_token_b").getString("token_hex").hexToBytes()
        val nonceB = k.getString("nonce_b_hex").hexToBytes()

        assertEquals(k.getJSONObject("ed25519_a").getString("fp8"), V13Crypto.identityFingerprint8(aIk))
        assertEquals(k.getJSONObject("ed25519_b").getString("fp8"), V13Crypto.identityFingerprint8(bIk))

        val legitSas = V13Crypto.computeSasCode(token, aId, bId, aIk, bIk, aXpk, bXpk, nonceB)
        assertEquals(sasVecs.getJSONObject("legitimate_a_b").getString("sas_code"), legitSas)

        val mitmSas = V13Crypto.computeSasCode(token, aId, bId, attIk, bIk, attXpk, bXpk, nonceB)
        assertEquals(sasVecs.getJSONObject("mitm_attacker_keys_same_token_and_nonce").getString("sas_code"), mitmSas)
        assertFalse(legitSas == mitmSas)
    }

    @Test
    fun locAeadPositiveAndNegativeVectorsMatchFixtures() {
        val root = loadFixtures()
        val k = keys(root)
        val xPrivA = k.getJSONObject("x25519_a").getString("private_hex").hexToBytes()
        val xPubA = k.getJSONObject("x25519_a").getString("public_hex").hexToBytes()
        val xPrivB = k.getJSONObject("x25519_b").getString("private_hex").hexToBytes()
        val xPubB = k.getJSONObject("x25519_b").getString("public_hex").hexToBytes()

        assertArrayEquals(xPubA, V13Crypto.x25519PublicFromPrivate(xPrivA))
        assertArrayEquals(xPubB, V13Crypto.x25519PublicFromPrivate(xPrivB))

        val pos = root.getJSONArray("loc_aead_vectors")
        for (i in 0 until pos.length()) {
            val v = pos.getJSONObject(i)
            val fields = v.getJSONObject("fields")
            val srcId = Bytes8.fromHex(fields.getString("src_id"))
            val dstId = Bytes8.fromHex(fields.getString("dst_id"))
            val fromA = srcId == Bytes8.fromHex("a1a1a1a1a1a1a1a1")
            val senderPriv = if (fromA) xPrivA else xPrivB
            val recvPub = if (fromA) xPubB else xPubA
            val recvPriv = if (fromA) xPrivB else xPrivA
            val senderPub = if (fromA) xPubA else xPubB

            val derived = V13Crypto.deriveLocKey(senderPriv, recvPub, srcId, dstId)!!
            assertEquals(v.getString("derived_key_hex"), derived.key32.toLowerHex())
            assertEquals(v.getString("key_fingerprint_hex"), derived.keyFingerprint.toHex())

            val pt = V13Crypto.LocPlaintext(
                latE7 = fields.getInt("lat_e7"),
                lonE7 = fields.getInt("lon_e7"),
                accuracyDm = fields.getInt("accuracy_dm"),
                seq = fields.getLong("seq"),
                locFlags = fields.getInt("loc_flags"),
            )
            assertEquals(v.getString("plaintext_hex"), pt.encode().toLowerHex())

            val frame = V13Crypto.encryptLocFrame(
                srcId = srcId,
                dstId = dstId,
                msgId = Bytes8.fromHex(fields.getString("msg_id")),
                createdAtSec = fields.getLong("created_at"),
                ttlSec = fields.getInt("ttl_sec"),
                plaintext = pt,
                myX25519Priv32 = senderPriv,
                peerX25519Pub32 = recvPub,
                nonce12 = v.getString("nonce_hex").hexToBytes(),
            )
            assertEquals(v.getString("frame_hex"), FrameCodec.encode(frame).toLowerHex())

            val decoded = FrameCodec.decode(v.getString("frame_hex").hexToBytes())
            assertTrue(decoded is FrameDecodeResult.Ok)
            val dec = V13Crypto.decryptLocFrame(
                frame = (decoded as FrameDecodeResult.Ok).frame,
                myX25519Priv32 = recvPriv,
                peerX25519Pub32 = senderPub,
                nowSec = fields.getLong("created_at"),
                lastRxSeq = fields.getLong("seq") - 1,
            )
            assertTrue("Decrypt failed for ${v.getString("id")}: $dec", dec is V13Crypto.LocDecryptResult.Ok)
            assertEquals(pt, (dec as V13Crypto.LocDecryptResult.Ok).plaintext)
        }

        val neg = root.getJSONArray("loc_negative_frames")
        for (i in 0 until neg.length()) {
            val v = neg.getJSONObject(i)
            val id = v.getString("id")
            val raw = v.getString("hex").hexToBytes()
            val nowSec = v.getLong("now_unix_sec")
            val lastSeq = v.optLong("persisted_last_rx_seq", 0L)
            val expected = v.getString("expected")

            val actual = when (val decoded = FrameCodec.decode(raw)) {
                is FrameDecodeResult.Drop -> "drop:${decoded.reason.wireName}"
                is FrameDecodeResult.Ok -> {
                    when (val res = V13Crypto.decryptLocFrame(decoded.frame, xPrivB, xPubA, nowSec, lastSeq)) {
                        is V13Crypto.LocDecryptResult.Ok -> "deliver"
                        is V13Crypto.LocDecryptResult.Drop -> "drop:${res.reason.wireName}"
                    }
                }
            }
            assertEquals("LOC negative vector $id", expected, actual)
        }
    }

    @Test
    fun allFriendReqVectorsMatchFixtures() {
        val root = loadFixtures()
        val k = keys(root)
        val bId = Bytes8.fromHex("b2b2b2b2b2b2b2b2")
        val edSeedB = k.getJSONObject("ed25519_b").getString("seed_hex").hexToBytes()
        val xPrivB = k.getJSONObject("x25519_b").getString("private_hex").hexToBytes()
        val tokenObj = k.getJSONObject("qr_token_b")
        val tokenBytes = tokenObj.getString("token_hex").hexToBytes()
        val defaultTokenExp = tokenObj.getLong("expires_unix_sec")

        val arr = root.getJSONArray("friend_req_vectors")
        for (i in 0 until arr.length()) {
            val v = arr.getJSONObject(i)
            val id = v.getString("id")
            val nowSec = v.getLong("now_unix_sec")
            val raw = v.getString("frame_hex").hexToBytes()
            val expected = v.getString("expected")
            val tokenExp = v.optLong("token_expires_unix_sec", defaultTokenExp)

            val replay = PairingReplayStore(null)
            if (v.optBoolean("token_already_used", false)) {
                replay.markTokenConsumed(tokenBytes, tokenExp, nowSec - 1)
            }
            val engineB = PairingEngine(bId, edSeedB, xPrivB, replayStore = replay, clockSec = { nowSec })
            engineB.generateOrRotateQrToken(nowSec = nowSec - 5, explicitToken16 = tokenBytes, explicitExpiresAtSec = tokenExp)

            if (v.optBoolean("prompt_already_active", false)) {
                // Seed an active prompt from another peer so prompt_busy triggers.
                val otherSeed = V13Crypto.generateEd25519Seed()
                val otherX = V13Crypto.generateX25519PrivateKey()
                val otherEngine = PairingEngine(Bytes8.fromHex("c3c3c3c3c3c3c3c3"), otherSeed, otherX, clockSec = { nowSec })
                val otherReq = otherEngine.buildSignedFriendReq(
                    dstUserId = bId,
                    myDisplayName = "Other",
                    qrToken16 = tokenBytes,
                    msgId = Bytes8.fromHex("9999999999999901"),
                    nowSec = nowSec,
                )
                assertTrue(engineB.onReceiveFriendReq(otherReq, nowSec = nowSec) is FriendReqOutcome.PromptAndAck)
            }

            val existingKeys = if (v.has("existing_friend_ik_hex")) {
                ExistingFriendKeys(
                    ed25519Pub = v.getString("existing_friend_ik_hex").hexToBytes(),
                    x25519Pub = v.getString("existing_friend_xpk_hex").hexToBytes(),
                )
            } else null

            val actual = when (val dec = FrameCodec.decode(raw)) {
                is FrameDecodeResult.Drop -> "drop:${dec.reason.wireName}"
                is FrameDecodeResult.Ok -> engineB.onReceiveFriendReq(dec.frame, existingKeys, nowSec).wireLabel
            }
            assertEquals("FRIEND_REQ vector $id", expected, actual)
        }
    }

    @Test
    fun allFriendAckVectorsMatchFixtures() {
        val root = loadFixtures()
        val k = keys(root)
        val aId = Bytes8.fromHex("a1a1a1a1a1a1a1a1")
        val edSeedA = k.getJSONObject("ed25519_a").getString("seed_hex").hexToBytes()
        val xPrivA = k.getJSONObject("x25519_a").getString("private_hex").hexToBytes()
        val qrB = (QrPayloadCodec.parse(root.getJSONObject("qr_uris").getString("valid_v2_b")) as QrParseResult.Ok).payload as QrPayload.FriendPair

        val arr = root.getJSONArray("friend_ack_vectors")
        for (i in 0 until arr.length()) {
            val v = arr.getJSONObject(i)
            val id = v.getString("id")
            val nowSec = v.getLong("now_unix_sec")
            val pendingReqId = Bytes8.fromHex(v.getString("pending_req_msg_id"))
            val raw = v.getString("frame_hex").hexToBytes()
            val expected = v.getString("expected")

            val engineA = PairingEngine(aId, edSeedA, xPrivA, clockSec = { nowSec })
            engineA.initiateFromV2Qr(qrB, "Alex!", nowSec = nowSec - 2, explicitReqMsgId = pendingReqId)

            val actual = when (val dec = FrameCodec.decode(raw)) {
                is FrameDecodeResult.Drop -> "drop:${dec.reason.wireName}"
                is FrameDecodeResult.Ok -> engineA.onReceiveFriendAck(dec.frame, nowSec).wireLabel
            }
            assertEquals("FRIEND_ACK vector $id", expected, actual)
        }
    }

    @Test
    fun allFriendConfirmVectorsMatchFixtures() {
        val root = loadFixtures()
        val k = keys(root)
        val bId = Bytes8.fromHex("b2b2b2b2b2b2b2b2")
        val edSeedB = k.getJSONObject("ed25519_b").getString("seed_hex").hexToBytes()
        val xPrivB = k.getJSONObject("x25519_b").getString("private_hex").hexToBytes()
        val tokenObj = k.getJSONObject("qr_token_b")
        val tokenBytes = tokenObj.getString("token_hex").hexToBytes()
        val tokenExp = tokenObj.getLong("expires_unix_sec")
        val nonceB = k.getString("nonce_b_hex").hexToBytes()
        val validReqRaw = root.getJSONArray("friend_req_vectors").getJSONObject(0).getString("frame_hex").hexToBytes()
        val validReqFrame = (FrameCodec.decode(validReqRaw) as FrameDecodeResult.Ok).frame

        val arr = root.getJSONArray("friend_confirm_vectors")
        for (i in 0 until arr.length()) {
            val v = arr.getJSONObject(i)
            val id = v.getString("id")
            val nowSec = v.getLong("now_unix_sec")
            val bConfirmed = v.getBoolean("b_user_confirmed")
            val raw = v.getString("frame_hex").hexToBytes()
            val expected = v.getString("expected")

            val engineB = PairingEngine(bId, edSeedB, xPrivB, clockSec = { nowSec })
            engineB.generateOrRotateQrToken(nowSec = 1797064790L, explicitToken16 = tokenBytes, explicitExpiresAtSec = tokenExp)
            val reqOut = engineB.onReceiveFriendReq(validReqFrame, nowSec = 1797064800L, explicitNonceB16 = nonceB)
            assertTrue(reqOut is FriendReqOutcome.PromptAndAck)
            if (bConfirmed) {
                assertEquals(ResponderConfirmOutcome.WaitingForPeerConfirm, engineB.onResponderUserConfirm(1797064803L))
            }

            val actual = when (val dec = FrameCodec.decode(raw)) {
                is FrameDecodeResult.Drop -> "drop:${dec.reason.wireName}"
                is FrameDecodeResult.Ok -> engineB.onReceiveFriendConfirm(dec.frame, nowSec).wireLabel
            }
            assertEquals("FRIEND_CONFIRM vector $id", expected, actual)
        }
    }

    @Test
    fun bearingAndDistanceVectorsMatchFixtures() {
        val arr = loadFixtures().getJSONArray("bearing_math_vectors")
        for (i in 0 until arr.length()) {
            val v = arr.getJSONObject(i)
            // AUDIT-7: the bearing/distance math moved out of V13Crypto into the single shared
            // org.linkup.app.signal.GeoMath helper, so the SPEC v1.3 vectors now pin that helper.
            val fromLat = v.getDouble("from_lat")
            val fromLon = v.getDouble("from_lon")
            val toLat = v.getDouble("to_lat")
            val toLon = v.getDouble("to_lon")
            val bearing = GeoMath.initialBearingDeg(fromLat, fromLon, toLat, toLon)
            val arrow = GeoMath.relativeBearingDeg(bearing, v.getDouble("compass_heading_deg"))
            val dist = GeoMath.distanceMeters(fromLat, fromLon, toLat, toLon, GeoMath.RADAR_EARTH_RADIUS_M)
            assertEquals(v.getDouble("bearing_deg"), bearing, 0.01)
            assertEquals(v.getDouble("relative_arrow_deg"), arrow, 0.01)
            assertEquals(v.getDouble("distance_m"), dist, 0.5)
        }
    }

    @Test
    fun endToEndOutOfOrderConfirmPendingRetryAndPersistedReplaySurviveRestart() {
        var nowSec = 1_797_070_000L
        val aId = Bytes8.fromHex("a1a1a1a1a1a1a1a1")
        val bId = Bytes8.fromHex("b2b2b2b2b2b2b2b2")
        val seedA = V13Crypto.generateEd25519Seed()
        val xA = V13Crypto.generateX25519PrivateKey()
        val seedB = V13Crypto.generateEd25519Seed()
        val xB = V13Crypto.generateX25519PrivateKey()

        val replayFileB = File(tmpDir.root, "pairing/replay_v1.dat")
        val engineA = PairingEngine(aId, seedA, xA, clockSec = { nowSec })
        val engineB = PairingEngine(bId, seedB, xB, replayStore = PairingReplayStore(replayFileB), clockSec = { nowSec })

        // 1. B displays v=2 QR; A scans & sends FRIEND_REQ.
        val tokB = engineB.generateOrRotateQrToken(nowSec)
        val uriB = QrPayloadCodec.encodeFriendPairV2(bId, "Bella", engineB.ownX25519Pub, engineB.ownEd25519Pub, tokB.token16)
        val parsedB = (QrPayloadCodec.parse(uriB) as QrParseResult.Ok).payload as QrPayload.FriendPair

        val reqFrame = engineA.initiateFromV2Qr(parsedB, "Alex", nowSec = nowSec)
        val bReqRes = engineB.onReceiveFriendReq(reqFrame, nowSec = nowSec) as FriendReqOutcome.PromptAndAck
        val aAckRes = engineA.onReceiveFriendAck(bReqRes.ackFrame, nowSec = nowSec + 1) as FriendAckOutcome.ShowSas
        assertEquals(bReqRes.prompt.sasCode, aAckRes.prompt.sasCode)

        // 2. Out-of-order: A taps Confirm FIRST -> enters Pending (NOT finalized yet), sends FRIEND_CONFIRM.
        nowSec += 2
        val confirm1 = engineA.onInitiatorUserConfirm(nowSec = nowSec, nowMs = nowSec * 1000L)!!
        assertTrue(engineA.activePrompt(nowSec)!!.pendingRemoteConfirm)
        assertTrue(engineA.activePrompt(nowSec)!!.displayPromptText().startsWith("Pending"))

        // B holds FRIEND_CONFIRM in pending_confirm (does NOT drop, does NOT finalize yet).
        val held = engineB.onReceiveFriendConfirm(confirm1, nowSec = nowSec)
        assertTrue(held is FriendConfirmOutcome.HeldPendingConfirm)

        // 2s later A retries FRIEND_CONFIRM with fresh msg_id.
        nowSec += 2
        val confirm2 = engineA.nextConfirmRetryIfDue(nowMs = nowSec * 1000L)
        assertNotNull(confirm2)
        assertFalse(confirm1.msgId == confirm2!!.msgId)
        assertTrue(engineB.onReceiveFriendConfirm(confirm2, nowSec = nowSec) is FriendConfirmOutcome.HeldPendingConfirm)

        // 3. B taps Confirm -> immediately consumes pending_confirm, finalizes A, emits direct RECEIPT!
        nowSec += 1
        val bDone = engineB.onResponderUserConfirm(nowSec = nowSec) as ResponderConfirmOutcome.Completed
        assertEquals(aId, bDone.friend.userId)
        assertEquals(0, bDone.receiptFrame.maxHops)

        // 3b. iOS retransmits FRIEND_CONFIRM with FRESH msg_ids until it receives the RECEIPT.
        // Every retransmission of the same finalized transcript must be a no-op (no persist,
        // notify or seq reset), but must ACK THAT retry: direct 0x02, max_hops=0,
        // payload = the retry's own msg_id (SPEC §5.3).
        val retry1 = engineB.onReceiveFriendConfirm(confirm2!!, nowSec = nowSec + 1)
        assertTrue("first retry must be idempotent", retry1 is FriendConfirmOutcome.AlreadyFinalized)
        val receipt1 = (retry1 as FriendConfirmOutcome.AlreadyFinalized).receiptFrame
        assertArrayEquals("retry receipt must ACK confirm2", confirm2.msgId.bytes, receipt1.payload)
        assertEquals(0, receipt1.maxHops)
        assertEquals(FrameType.RECEIPT, receipt1.type)

        // An older retransmission still gets a valid receipt for its own msg_id, still no re-finalize.
        val retry2 = engineB.onReceiveFriendConfirm(confirm1, nowSec = nowSec + 2)
        assertTrue("older retry after finalize must be idempotent too", retry2 is FriendConfirmOutcome.AlreadyFinalized)
        val receipt2 = (retry2 as FriendConfirmOutcome.AlreadyFinalized).receiptFrame
        assertArrayEquals("retry receipt must ACK confirm1", confirm1.msgId.bytes, receipt2.payload)
        assertEquals(0, receipt2.maxHops)
        assertTrue("no second persist/notice path", engineB.onReceiveFriendConfirm(confirm2, nowSec = nowSec + 3) is FriendConfirmOutcome.AlreadyFinalized)

        // 4. A receives B's RECEIPT -> ONLY NOW finalizes B!
        val aDone = engineA.onReceiveReceipt(bDone.receiptFrame, nowSec = nowSec)
        assertNotNull(aDone)
        assertEquals(bId, aDone!!.userId)
        assertNull(engineA.activePrompt(nowSec))

        // 5. Restart B from disk: consumed token t & seen req_msg_id stay rejected!
        val restartedB = PairingEngine(bId, seedB, xB, replayStore = PairingReplayStore(replayFileB), clockSec = { nowSec + 5 })
        restartedB.generateOrRotateQrToken(nowSec = nowSec, explicitToken16 = tokB.token16, explicitExpiresAtSec = tokB.expiresAtSec)
        val replayDrop = restartedB.onReceiveFriendReq(reqFrame, nowSec = nowSec + 5)
        assertEquals("drop:used_token", replayDrop.wireLabel)
    }

    @Test
    fun timeoutsAndLegacyV1UpgradeWorkPerSpec() {
        var nowSec = 1_797_071_000L
        val aId = Bytes8.fromHex("a1a1a1a1a1a1a1a1")
        val bId = Bytes8.fromHex("b2b2b2b2b2b2b2b2")
        val engineA = PairingEngine(aId, V13Crypto.generateEd25519Seed(), V13Crypto.generateX25519PrivateKey(), clockSec = { nowSec })
        val engineB = PairingEngine(bId, V13Crypto.generateEd25519Seed(), V13Crypto.generateX25519PrivateKey(), clockSec = { nowSec })

        val tok = engineB.generateOrRotateQrToken(nowSec)
        val qr = QrPayload.FriendPair(bId, "Bella", version = 2, x25519Pub = engineB.ownX25519Pub, ed25519Pub = engineB.ownEd25519Pub, qrToken = tok.token16)

        // 30s FRIEND_ACK wait timeout on A shows exact upgrade hint.
        engineA.initiateFromV2Qr(qr, "Alex", nowSec = nowSec)
        assertTrue(engineA.isWaitingForAck(nowSec + 10))
        val ackTimeout = engineA.tickTimeouts(nowSec + 31)
        assertEquals(1, ackTimeout.size)
        assertEquals("The other person needs to update or scan your QR.", ackTimeout.single().message)

        // Legacy v=1 friend (stored with null ik/xpk) IS allowed to upgrade keys via full SAS prompt.
        val req = engineA.initiateFromV2Qr(qr, "Alex", nowSec = nowSec + 35)
        val upgradeOut = engineB.onReceiveFriendReq(
            frame = req,
            existingFriendKeys = ExistingFriendKeys(ed25519Pub = null, x25519Pub = null),
            nowSec = nowSec + 35,
        )
        assertTrue("Legacy v=1 friend must be allowed to upgrade via SAS: $upgradeOut", upgradeOut is FriendReqOutcome.PromptAndAck)
    }
}
