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
