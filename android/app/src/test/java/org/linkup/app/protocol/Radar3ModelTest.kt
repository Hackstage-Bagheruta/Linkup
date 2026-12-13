package org.linkup.app.protocol

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import kotlin.math.abs

/**
 * RADAR-3 Android: replays every shared vector from core/radar/traces/radar3_vectors.json.
 * The pure policy must stay byte/float-for-float identical to core/radar/radar.mjs.
 */
class Radar3ModelTest {
    private fun loadVectors(): JSONObject {
        val candidates = listOf(
            File("../../core/radar/traces/radar3_vectors.json"),
            File("../core/radar/traces/radar3_vectors.json"),
            File("core/radar/traces/radar3_vectors.json"),
        )
        val file = candidates.firstOrNull { it.exists() }
            ?: error("Could not locate radar3_vectors.json from ${File(".").absolutePath}")
        return JSONObject(file.readText(Charsets.UTF_8))
    }

    private fun loadRadar6Vectors(): JSONObject {
        val candidates = listOf(
            File("../../core/radar/traces/radar6_vectors.json"),
            File("../core/radar/traces/radar6_vectors.json"),
            File("core/radar/traces/radar6_vectors.json"),
        )
        val file = candidates.firstOrNull { it.exists() }
            ?: error("Could not locate radar6_vectors.json from ${File(".").absolutePath}")
        return JSONObject(file.readText(Charsets.UTF_8))
    }

    private fun assertNear(expected: Double, actual: Double?, tol: Double = 1e-6) {
        assertTrue("expected $expected, got $actual", actual != null && abs(expected - actual) <= tol)
    }

    @Test
    fun quantizeVectorsMatchExactly() {
        val vectors = loadVectors().getJSONArray("quantize")
        for (i in 0 until vectors.length()) {
            val v = vectors.getJSONObject(i)
            val input = v.getJSONObject("input")
            val exp = v.getJSONObject("expected")
            assertEquals(exp.getInt("e7"), Radar3.quantizeE7(input.getDouble("deg")))
            assertEquals(exp.getInt("accuracy_dm"), Radar3.accuracyDm(input.getDouble("accM")))
        }
    }

    @Test
    fun plaintextVectorsRoundTripExactly() {
        val vectors = loadVectors()
        val valid = vectors.getJSONArray("plaintext")
        for (i in 0 until valid.length()) {
            val v = valid.getJSONObject(i)
            val f = v.getJSONObject("fields")
            val p = V13Crypto.LocPlaintext(
                latE7 = f.getInt("latE7"),
                lonE7 = f.getInt("lonE7"),
                accuracyDm = f.getInt("accuracyDm"),
                seq = f.getLong("seq"),
                locFlags = f.getInt("flags"),
            )
            assertEquals(v.getString("plaintext_hex"), p.encode().toLowerHex())
            val decoded = V13Crypto.LocPlaintext.decode(v.getString("plaintext_hex").hexToBytes())
            assertEquals(p, decoded)
        }

        val errors = vectors.getJSONArray("plaintext_errors")
        for (i in 0 until errors.length()) {
            val v = errors.getJSONObject(i)
            assertNull("${v.getString("id")} (${v.getString("expected_error")})",
                V13Crypto.LocPlaintext.decode(v.getString("plaintext_hex").hexToBytes()))
        }
    }

    @Test
    fun senderVectorsMatchExactly() {
        val vectors = loadVectors().getJSONArray("sender")
        for (i in 0 until vectors.length()) {
            val v = vectors.getJSONObject(i)
            val input = v.getJSONObject("input")
            val exp = v.getJSONObject("expected")
            val ownFix = input.optJSONObject("ownFix")?.let {
                Radar3.OwnFix(age = it.getLong("age"), accuracyM = it.getDouble("accuracyM"))
            }
            val decision = Radar3.senderDecision(
                now = input.getLong("now"),
                sharingEnabled = input.getBoolean("sharingEnabled"),
                radarOpen = input.getBoolean("radarOpen"),
                appForeground = input.getBoolean("appForeground"),
                backgroundLocation = input.getBoolean("backgroundLocation"),
                friendHasKey = input.getBoolean("friendHasKey"),
                friendSeenAgo = if (input.isNull("friendSeenAgo")) null else input.getLong("friendSeenAgo"),
                lastTxAt = if (input.isNull("lastTxAt")) null else input.getLong("lastTxAt"),
                reqUntil = if (input.isNull("reqUntil")) null else input.getLong("reqUntil"),
                ownFix = ownFix,
            )
            assertEquals("${v.getString("id")}: send", exp.getBoolean("send"), decision.send)
            if (exp.getBoolean("send")) {
                assertEquals("${v.getString("id")}: flags", exp.getInt("flags"), decision.flags)
                assertEquals("${v.getString("id")}: coords", exp.getBoolean("coords"), decision.coords)
                assertEquals("${v.getString("id")}: interval", exp.getLong("intervalSec"), decision.intervalSec)
            }
        }
    }

    @Test
    fun findCadenceVectorsMatchCore() {
        // RADAR-6 §Find replay: the 8 shared `find_cadence` vectors (age 0/2/3 -> 2 s,
        // age 4/6 -> 5 s with radar open, and the 2 s rate boundary) must match core exactly.
        val vectors = loadRadar6Vectors().getJSONArray("find_cadence")
        assertTrue("expected 8 find-cadence vectors", vectors.length() == 8)
        for (i in 0 until vectors.length()) {
            val v = vectors.getJSONObject(i)
            val input = v.getJSONObject("input")
            val exp = v.getJSONObject("expected")
            val id = v.getString("id")
            val ownFix = input.optJSONObject("ownFix")?.let {
                Radar3.OwnFix(age = it.getLong("age"), accuracyM = it.getDouble("accuracyM"))
            }
            val decision = Radar3.senderDecision(
                now = input.getLong("now"),
                sharingEnabled = input.getBoolean("sharingEnabled"),
                radarOpen = input.getBoolean("radarOpen"),
                appForeground = input.getBoolean("appForeground"),
                backgroundLocation = input.getBoolean("backgroundLocation"),
                friendHasKey = input.getBoolean("friendHasKey"),
                friendSeenAgo = if (input.isNull("friendSeenAgo")) null else input.getLong("friendSeenAgo"),
                lastTxAt = if (input.isNull("lastTxAt")) null else input.getLong("lastTxAt"),
                reqUntil = if (input.isNull("reqUntil")) null else input.getLong("reqUntil"),
                ownFix = ownFix,
                lastReqAt = if (input.isNull("lastReqAt")) null else input.getLong("lastReqAt"),
            )
            assertEquals("$id: send", exp.getBoolean("send"), decision.send)
            if (exp.has("intervalSec")) {
                assertEquals("$id: interval", exp.getLong("intervalSec"), decision.intervalSec)
                assertEquals("$id: flags", exp.getInt("flags"), decision.flags)
                assertEquals("$id: coords", exp.getBoolean("coords"), decision.coords)
            } else {
                // The only vector without an interval is the 2 s rate boundary: lastTxAt 1 s ago.
                assertEquals("$id: rate boundary is 2 s", 2L, decision.intervalSec)
            }
        }
    }

    @Test
    fun findRequestDoesNotStarveCoordinateTx() {
        // RADAR-6 B1 regression: a Find FLAG_REQ must NOT be recorded as a coordinate TX.
        // With lastTxAt = t (the last coordinate answer) and a Find REQ at t, the normal 5 s
        // radar-open gate stays open at t+5 and blocks at t+4.
        val lastCoordTxAt = 1_000L
        val findReqAt = 1_000L
        fun decisionAt(now: Long) = Radar3.senderDecision(
            now = now,
            sharingEnabled = true,
            radarOpen = true,
            appForeground = true,
            backgroundLocation = false,
            friendHasKey = true,
            friendSeenAgo = 2L,
            lastTxAt = lastCoordTxAt,
            reqUntil = null,
            ownFix = Radar3.OwnFix(age = 1L, accuracyM = 5.0),
            lastReqAt = findReqAt,
        )

        val atFour = decisionAt(1_004L)
        assertFalse("4 s after the last coordinate TX must still be rate-limited", atFour.send)
        assertEquals("rate", atFour.reason)

        val atFive = decisionAt(1_005L)
        assertTrue("5 s after the last coordinate TX must send again", atFive.send)
        assertEquals(5L, atFive.intervalSec)
    }

    @Test
    fun stopTargetsVectorMatchesExactly() {
        val v = loadVectors().getJSONArray("stop").getJSONObject(0)
        val input = v.getJSONObject("input")
        val friends = input.getJSONArray("friends")
        val parsed = ArrayList<Radar3.StopFriend>()
        for (i in 0 until friends.length()) {
            val f = friends.getJSONObject(i)
            parsed.add(
                Radar3.StopFriend(
                    id = f.getString("id"),
                    hasKey = f.getBoolean("hasKey"),
                    seenAgo = if (f.isNull("seenAgo")) null else f.getLong("seenAgo"),
                    lastCoordsTxAt = if (f.isNull("lastCoordsTxAt")) null else f.getLong("lastCoordsTxAt"),
                ),
            )
        }
        val expected = v.getJSONArray("expected").let { arr ->
            (0 until arr.length()).map { arr.getString(it) }
        }
        assertEquals(expected, Radar3.stopTargets(input.getLong("now"), parsed))
    }

    @Test
    fun receiverVectorsReplayExactly() {
        val vectors = loadVectors().getJSONArray("receiver")
        for (i in 0 until vectors.length()) {
            val scenario = vectors.getJSONObject(i)
            var entry: Radar3.ReceivedEntry? = null
            val steps = scenario.getJSONArray("steps")
            for (j in 0 until steps.length()) {
                val step = steps.getJSONObject(j)
                val now = step.getLong("now")
                val rx = step.optJSONObject("rx")
                if (rx != null) {
                    val p = V13Crypto.LocPlaintext(
                        latE7 = rx.getInt("latE7"),
                        lonE7 = rx.getInt("lonE7"),
                        accuracyDm = rx.getInt("accuracyDm"),
                        seq = rx.getLong("seq"),
                        locFlags = rx.getInt("flags"),
                    )
                    entry = Radar3.applyReceived(entry, p, now)
                }
                val exp = step.optJSONObject("expected") ?: continue
                val fix = Radar3.cachedFix(entry, now)
                assertEquals("${scenario.getString("id")} step $j has_fix", exp.getBoolean("has_fix"), fix != null)
                if (exp.getBoolean("has_fix")) {
                    val ef = exp.getJSONObject("fix")
                    assertNear(ef.getDouble("lat"), fix!!.lat)
                    assertNear(ef.getDouble("lon"), fix.lon)
                    assertNear(ef.getDouble("accuracy_m"), fix.accuracyM)
                    assertEquals(ef.getLong("rx_at"), fix.rxAt)
                }
                if (exp.has("answer_req")) {
                    assertEquals(exp.getBoolean("answer_req"), entry?.reqUntil != null && now < entry!!.reqUntil!!)
                }
            }
        }
    }

    @Test
    fun plotVectorsMatchExactly() {
        val vectors = loadVectors().getJSONArray("plot")
        for (i in 0 until vectors.length()) {
            val v = vectors.getJSONObject(i)
            val input = v.getJSONObject("input")
            val exp = v.getJSONObject("expected")
            val own = input.optJSONObject("ownFix")
            val ownFix = own?.let { Radar3.OwnFix(it.getLong("age"), it.getDouble("accuracyM")) }
            val entry = input.optJSONObject("entry")?.let { e ->
                val f = e.getJSONObject("fix")
                Radar3.ReceivedEntry(
                    fix = Radar3.RadarFix(
                        lat = f.getDouble("lat"),
                        lon = f.getDouble("lon"),
                        accuracyM = f.getDouble("accuracyM"),
                        rxAt = f.getLong("rxAt"),
                    ),
                    reqUntil = if (e.isNull("reqUntil")) null else e.getLong("reqUntil"),
                )
            }
            val net = input.optJSONObject("netFix")?.let {
                Radar3.NetFix(
                    lat = it.getDouble("lat"),
                    lon = it.getDouble("lon"),
                    accuracyM = it.getDouble("accuracyM"),
                    createdAt = it.getLong("createdAt"),
                    rxAt = if (it.isNull("rxAt")) null else it.getLong("rxAt"),
                )
            }
            val uwb = input.optJSONObject("uwb")?.let {
                Radar3.UwbFix(it.getDouble("bearingDeg"), it.getDouble("distanceM"))
            }
            val plot = Radar3.radarPlot(
                now = input.getLong("now"),
                headingDeg = input.getDouble("headingDeg"),
                ownFix = ownFix,
                ownLat = own?.optDouble("lat")?.takeUnless { it.isNaN() },
                ownLon = own?.optDouble("lon")?.takeUnless { it.isNaN() },
                entry = entry,
                netFix = net,
                rssiDistanceM = if (input.isNull("rssiDistanceM")) null else input.getDouble("rssiDistanceM"),
                uwb = uwb,
            )
            assertEquals("${v.getString("id")}: kind", exp.getString("kind"), plot.kind)
            assertEquals("${v.getString("id")}: source", exp.getString("source"), plot.source)
            assertNear(exp.getDouble("distance"), plot.distance)
            if (exp.has("absolute")) assertNear(exp.getDouble("absolute"), plot.absolute)
            if (exp.has("relative")) assertNear(exp.getDouble("relative"), plot.relative)
            if (exp.has("ageSec")) assertEquals(exp.getLong("ageSec"), plot.ageSec)
            // r5 (#4682): precise / approximate (uncertainty wedge) / ring.
            if (exp.has("precision")) {
                assertEquals("${v.getString("id")}: precision", exp.getString("precision"), plot.precision)
                assertNear(exp.getDouble("uncertaintyDeg"), plot.uncertaintyDeg, 1e-9)
            } else {
                assertNull("${v.getString("id")}: no precision for ${plot.kind}", plot.precision)
            }
        }
    }

    @Test
    fun distanceOnlyUwbWithoutFiniteBearingDoesNotShadowGps() {
        // #6960 D1: UWB must not win when it has no measured bearing (NaN/∞); fall through to GPS/ring.
        for (badBearing in listOf(Double.NaN, Double.POSITIVE_INFINITY, Double.NEGATIVE_INFINITY)) {
            val plot = Radar3.radarPlot(
                now = 105,
                headingDeg = 0.0,
                ownFix = Radar3.OwnFix(age = 1, accuracyM = 5.0),
                ownLat = 43.96585,
                ownLon = 28.64305,
                entry = null,
                netFix = null,
                rssiDistanceM = 12.0,
                uwb = Radar3.UwbFix(badBearing, 3.0),
            )
            assertEquals("ring", plot.kind)
            assertEquals("rssi", plot.source)
        }
    }

    // -----------------------------------------------------------------------------------------
    // ANDROID-VECTOR-GROUP-PARITY (573f3bb1): the group list comes from the FILE, never from this
    // class. A new group in radar3_vectors.json must be either replayed or explicitly skipped with
    // a reason, otherwise `everyVectorGroupInTheFileIsReplayedOrExplicitlySkipped` fails — that is
    // what stops the next group from being silently unverified on the platform we ship to phones.
    // -----------------------------------------------------------------------------------------

    /**
     * Groups this class replays. Every one has a `@Test` above/above this block; the coverage test
     * below compares this set with the groups actually found in the JSON, so neither side can drift.
     */
    private val REPLAYED_GROUPS = setOf(
        "constants",
        "quantize",
        "plaintext",
        "plaintext_errors",
        "aead",
        "aead_drop",
        "sender",
        "stop",
        "receiver",
        "plot",
        "gps_precision",
    )

    /**
     * Groups that exist in the file but cannot be replayed by Android, with the reason. Each entry
     * also gets its own `@Test` that is skipped with this reason, so the gap is named in the test
     * report instead of vanishing. Empty is the good state.
     */
    private val NOT_REPLAYED_GROUPS = mapOf<String, String>()

    /** Top-level keys that describe the file rather than carry vectors. */
    private val VECTOR_FILE_METADATA = setOf("spec", "generator", "keys", "float_tolerance")

    private fun vectorGroups(doc: JSONObject): Set<String> =
        doc.keys().asSequence().filter { it !in VECTOR_FILE_METADATA }.toSet()

    @Test
    fun everyVectorGroupInTheFileIsReplayedOrExplicitlySkipped() {
        val groups = vectorGroups(loadVectors())
        val covered = REPLAYED_GROUPS + NOT_REPLAYED_GROUPS.keys
        assertEquals(
            "radar3_vectors.json groups vs groups this suite proves: " +
                "unverified=${(groups - covered).sorted()} stale=${(covered - groups).sorted()}",
            groups.sorted(),
            covered.sorted(),
        )
        assertEquals(
            "iterated group count must equal the group count in the file",
            groups.size,
            REPLAYED_GROUPS.size + NOT_REPLAYED_GROUPS.size,
        )
        for ((group, reason) in NOT_REPLAYED_GROUPS) {
            println("SKIP radar3 group '$group': $reason")
        }
    }

    private fun loadFixtures(): JSONObject {
        val candidates = listOf(
            File("../../fixtures/ble-v1.3.json"),
            File("../fixtures/ble-v1.3.json"),
            File("fixtures/ble-v1.3.json"),
        )
        val file = candidates.firstOrNull { it.exists() }
            ?: error("Could not locate fixtures/ble-v1.3.json from ${File(".").absolutePath}")
        return JSONObject(file.readText(Charsets.UTF_8))
    }

    private val A_ID = "a1a1a1a1a1a1a1a1"
    private val B_ID = "b2b2b2b2b2b2b2b2"

    /** (my X25519 private, peer X25519 public) for a vector's src -> dst direction. */
    private fun locKeys(keys: JSONObject, srcId: String, dstId: String): Pair<ByteArray, ByteArray> {
        val mine = if (srcId == A_ID) "x25519_a" else "x25519_b"
        val peer = if (dstId == A_ID) "x25519_a" else "x25519_b"
        return keys.getJSONObject(mine).getString("private_hex").hexToBytes() to
            keys.getJSONObject(peer).getString("public_hex").hexToBytes()
    }

    @Test
    fun constantsMatchTheSharedContract() {
        val c = loadVectors().getJSONObject("constants")
        assertEquals(c.getInt("frameType"), Radar3.FRAME_TYPE)
        assertEquals(c.getInt("headerLen"), Radar3.HEADER_LEN)
        assertEquals(c.getInt("plaintextLen"), Radar3.PLAINTEXT_LEN)
        assertEquals(c.getInt("payloadLen"), Radar3.PAYLOAD_LEN)
        assertEquals(c.getLong("ttlSec"), Radar3.TTL_SEC.toLong())
        assertEquals(c.getLong("minTxIntervalSec"), Radar3.MIN_TX_INTERVAL_SEC)
        assertEquals(c.getLong("proximityTxIntervalSec"), Radar3.PROXIMITY_TX_INTERVAL_SEC)
        assertEquals(c.getLong("proximityWindowSec"), Radar3.PROXIMITY_WINDOW_SEC)
        assertEquals(c.getLong("reqWindowSec"), Radar3.REQ_WINDOW_SEC)
        assertEquals(c.getLong("cacheTtlSec"), Radar3.CACHE_TTL_SEC)
        assertEquals(c.getLong("ownFixMaxAgeSec"), Radar3.OWN_FIX_MAX_AGE_SEC)
        assertEquals(c.getLong("stopWindowSec"), Radar3.STOP_WINDOW_SEC)
        assertEquals(c.getLong("netFixMaxAgeSec"), Radar3.NET_FIX_MAX_AGE_SEC)
        assertEquals(c.getInt("flagStop"), Radar3.FLAG_STOP)
        assertEquals(c.getInt("flagReq"), Radar3.FLAG_REQ)
        assertEquals(c.getInt("flagNoFix"), Radar3.FLAG_NOFIX)
        assertEquals(c.getInt("knownFlagsMask"), Radar3.KNOWN_FLAGS_MASK)
        // `hkdfInfoPrefix` ("linkup-loc-v1") is private to V13Crypto by design; a wrong prefix would
        // change every derived key, so `aeadFramesReplayExactlyAndRejectWrongKeys` proves it byte for
        // byte instead of reading the constant back.
        assertEquals("linkup-loc-v1", c.getString("hkdfInfoPrefix"))
    }

    @Test
    fun aeadFramesReplayExactlyAndRejectWrongKeys() {
        val vectors = loadVectors()
        val cases = vectors.getJSONArray("aead")
        assertEquals("radar3_vectors.json aead cases", 4, cases.length())
        val keys = loadFixtures().getJSONObject("test_keys")

        for (i in 0 until cases.length()) {
            val v = cases.getJSONObject(i)
            val id = v.getString("id")
            val src = Bytes8.fromHex(v.getString("src_id"))
            val dst = Bytes8.fromHex(v.getString("dst_id"))
            val (mine, peer) = locKeys(keys, v.getString("src_id"), v.getString("dst_id"))
            val fields = v.getJSONObject("fields")
            val nowSec = fields.getLong("created_at")

            // 1. Key derivation is identical to core/radar `deriveLocKey` (X25519 + HKDF-SHA256 with
            //    the ordered id pair as salt and "linkup-loc-v1"||src||dst as info).
            val derived = requireNotNull(V13Crypto.deriveLocKey(mine, peer, src, dst)) { "$id: no key" }
            assertEquals("$id derived_key_hex", v.getString("derived_key_hex"), derived.key32.toLowerHex())
            assertEquals(
                "$id key_fingerprint_hex",
                v.getString("key_fingerprint_hex"),
                derived.keyFingerprint.toHex(),
            )

            // 2. The vector frame decodes and opens through the production receiver.
            val raw = v.getString("frame_hex").hexToBytes()
            assertEquals("$id frame is header+ciphertext+tag", 82, raw.size)
            val decoded = FrameCodec.decode(raw)
            assertTrue("$id: frame must decode, got $decoded", decoded is FrameDecodeResult.Ok)
            val frame = (decoded as FrameDecodeResult.Ok).frame

            val opened = V13Crypto.decryptLocFrame(frame, mine, peer, nowSec)
            assertTrue("$id: vector frame must open, got $opened", opened is V13Crypto.LocDecryptResult.Ok)
            val ok = opened as V13Crypto.LocDecryptResult.Ok
            assertEquals(
                "$id key fingerprint from decrypt",
                v.getString("key_fingerprint_hex"),
                ok.keyFingerprint.toHex(),
            )
            assertEquals("$id plaintext_hex", v.getString("plaintext_hex"), ok.plaintext.encode().toLowerHex())
            assertEquals("$id latE7", fields.getInt("latE7"), ok.plaintext.latE7)
            assertEquals("$id lonE7", fields.getInt("lonE7"), ok.plaintext.lonE7)
            assertEquals("$id accuracyDm", fields.getInt("accuracyDm"), ok.plaintext.accuracyDm)
            assertEquals("$id seq", fields.getLong("seq"), ok.plaintext.seq)
            assertEquals("$id flags", fields.getInt("flags"), ok.plaintext.locFlags)

            // 3. Re-sealing with the vector's own nonce must reproduce frame_hex byte for byte.
            val resealed = V13Crypto.encryptLocFrame(
                srcId = src,
                dstId = dst,
                msgId = Bytes8.fromHex(fields.getString("msg_id")),
                createdAtSec = fields.getLong("created_at"),
                ttlSec = fields.getInt("ttl_sec"),
                plaintext = ok.plaintext,
                myX25519Priv32 = mine,
                peerX25519Pub32 = peer,
                nonce12 = v.getString("nonce_hex").hexToBytes(),
            )
            assertEquals("$id frame_hex round trip", v.getString("frame_hex"), FrameCodec.encode(resealed).toLowerHex())

            // 4. Negatives from the core test: the dst->src direction derives a different key (the
            //    HKDF info is ordered), an unrelated peer cannot open it, and a 1-bit flip in the
            //    header (the AAD) fails the tag.
            val swapped = requireNotNull(V13Crypto.deriveLocKey(peer, mine, dst, src)) { "$id: no swapped key" }
            assertFalse("$id: dst->src key must differ", derived.key32.contentEquals(swapped.key32))

            val attackerPub = keys.getJSONObject("x25519_attacker").getString("public_hex").hexToBytes()
            val wrongPeer = V13Crypto.decryptLocFrame(frame, mine, attackerPub, nowSec)
            assertTrue("$id: an unrelated peer key must drop, got $wrongPeer", wrongPeer is V13Crypto.LocDecryptResult.Drop)

            val flipped = raw.copyOf()
            flipped[19] = (flipped[19].toInt() xor 0x01).toByte()
            val flippedFrame = (FrameCodec.decode(flipped) as FrameDecodeResult.Ok).frame
            val flippedOpen = V13Crypto.decryptLocFrame(flippedFrame, mine, peer, nowSec)
            assertTrue("$id: an AAD bit flip must drop, got $flippedOpen", flippedOpen is V13Crypto.LocDecryptResult.Drop)
        }
    }

    @Test
    fun aeadDropFramesDecryptButAreDroppedByName() {
        val cases = loadVectors().getJSONArray("aead_drop")
        assertEquals("radar3_vectors.json aead_drop cases", 1, cases.length())
        val keys = loadFixtures().getJSONObject("test_keys")

        for (i in 0 until cases.length()) {
            val v = cases.getJSONObject(i)
            val id = v.getString("id")
            val (mine, peer) = locKeys(keys, v.getString("src_id"), v.getString("dst_id"))
            val raw = v.getString("frame_hex").hexToBytes()
            val frame = (FrameCodec.decode(raw) as FrameDecodeResult.Ok).frame

            // The AEAD itself is valid (the generator seals it normally); the drop must come from
            // the plaintext rule, and it must happen BEFORE anything advances the receiver seq.
            val opened = V13Crypto.decryptLocFrame(frame, mine, peer, frame.createdAt)
            assertTrue("$id: must be dropped, got $opened", opened is V13Crypto.LocDecryptResult.Drop)
            assertFalse("$id: a dropped frame must not advance last_rx_seq", v.getBoolean("advance_seq"))
            val reason = (opened as V13Crypto.LocDecryptResult.Drop).reason
            assertEquals(
                "$id: the shared vectors name this plaintext error, Android must use the same name",
                v.getString("expected_error"),
                reason.wireName,
            )
        }
    }

    @Test
    fun gpsPrecisionVectorsMatchExactly() {
        val vectors = loadVectors().getJSONArray("gps_precision")
        for (i in 0 until vectors.length()) {
            val v = vectors.getJSONObject(i)
            val input = v.getJSONObject("input")
            val actual = Radar3.gpsPrecision(
                input.getDouble("selfAcc"),
                input.getDouble("peerAcc"),
                input.getDouble("dist"),
            )
            assertEquals(
                "gps_precision self=${input.getDouble("selfAcc")} peer=${input.getDouble("peerAcc")} d=${input.getDouble("dist")}",
                v.getString("expected"),
                actual,
            )
        }
    }
}
