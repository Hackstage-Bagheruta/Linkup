package org.linkup.app.protocol

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import kotlin.math.abs

/**
 * LOC-FUSE Android: replays **every** vector from `core/radar/traces/fuse_vectors.json`
 * (12 `fuse` cases + 3 `integration` cases) at the vector's own `float_tolerance` (1e-6).
 *
 * Mirrors `core/radar/fuse.test.mjs`, including the extra behavioural cases from that file
 * (per-method TTL boundaries, first-entry-wins, the `k` parameter, graceful degradation).
 */
class LocFuseTest {
    private fun loadVectors(): JSONObject {
        val candidates = listOf(
            File("../../core/radar/traces/fuse_vectors.json"),
            File("../core/radar/traces/fuse_vectors.json"),
            File("core/radar/traces/fuse_vectors.json"),
        )
        val file = candidates.firstOrNull { it.exists() }
            ?: error("Could not locate fuse_vectors.json from ${File(".").absolutePath}")
        return JSONObject(file.readText(Charsets.UTF_8))
    }

    private fun tol(vectors: JSONObject): Double = vectors.getDouble("float_tolerance")

    private fun assertNear(expected: Double, actual: Double?, message: String, tol: Double) {
        assertNotNull(message, actual)
        assertTrue("$message: $actual != $expected (tol $tol)", abs(expected - actual!!) <= tol)
    }

    /** Numeric field or NaN: the vectors deliberately carry `null` for the "dropped" cases. */
    private fun num(obj: JSONObject, key: String): Double =
        if (!obj.has(key) || obj.isNull(key)) Double.NaN else obj.getDouble(key)

    private fun sources(array: JSONArray?): List<LocFuse.Source> {
        if (array == null) return emptyList()
        return (0 until array.length()).map { i ->
            val s = array.getJSONObject(i)
            LocFuse.Source(
                source = s.getString("source"),
                lat = num(s, "lat"),
                lon = num(s, "lon"),
                accM = num(s, "accM"),
                at = num(s, "at"),
            )
        }
    }

    private fun strings(array: JSONArray?): List<String> {
        if (array == null) return emptyList()
        return (0 until array.length()).map { array.getString(it) }
    }

    @Test
    fun constantsMatchTheSharedContract() {
        val vectors = loadVectors()
        val constants = vectors.getJSONObject("constants")
        assertEquals(constants.getDouble("k"), LocFuse.K, 0.0)
        val ttl = constants.getJSONObject("ttlSec")
        assertEquals(ttl.getLong("ble"), LocFuse.TTL_BLE_SEC)
        assertEquals(ttl.getLong("net"), LocFuse.TTL_NET_SEC)
        assertEquals(ttl.getLong("rssi"), LocFuse.TTL_RSSI_SEC)
        // ... and they are the r6 / RADAR-3 values, not private copies.
        assertEquals(Radar6.PEER_FIX_TTL_SEC, LocFuse.TTL_BLE_SEC)
        assertEquals(Radar3.NET_FIX_MAX_AGE_SEC, LocFuse.TTL_NET_SEC)
        assertEquals(Radar6.SMOOTH_WINDOW_SEC, LocFuse.FUTURE_TOLERANCE_SEC)
    }

    @Test
    fun fuseVectorsReplayExactly() {
        val vectors = loadVectors()
        val t = tol(vectors)
        val cases = vectors.getJSONArray("fuse")
        assertEquals(12, cases.length())
        for (i in 0 until cases.length()) {
            val case = cases.getJSONObject(i)
            val id = case.getString("id")
            val input = case.getJSONObject("input")
            val k = if (input.has("k") && !input.isNull("k")) input.getDouble("k") else null
            val got = LocFuse.fuseLocations(sources(input.getJSONArray("sources")), input.getDouble("now"), k)
            if (case.isNull("expected")) {
                assertNull("$id: expected no fix", got)
                continue
            }
            assertNotNull("$id: expected a fused fix", got)
            val expected = case.getJSONObject("expected")
            assertNear(expected.getDouble("lat"), got!!.lat, "$id lat", t)
            assertNear(expected.getDouble("lon"), got.lon, "$id lon", t)
            assertNear(expected.getDouble("accM"), got.accM, "$id accM", t)
            assertEquals("$id used", strings(expected.getJSONArray("used")), got.used)
            assertEquals("$id rejected", strings(expected.getJSONArray("rejected")), got.rejected)
            assertEquals("$id conflict", expected.getBoolean("conflict"), got.conflict)
        }
    }

    @Test
    fun integrationVectorsReplayExactlyThroughPlotR6() {
        val vectors = loadVectors()
        val t = tol(vectors)
        val cases = vectors.getJSONArray("integration")
        assertEquals(3, cases.length())
        for (i in 0 until cases.length()) {
            val case = cases.getJSONObject(i)
            val id = case.getString("id")
            val input = case.getJSONObject("input")
            val own = input.getJSONObject("own")
            val k = if (input.has("k") && !input.isNull("k")) input.getDouble("k") else null
            val result = LocFuse.plotR6Fused(
                now = input.getLong("now"),
                own = Radar6.OwnFix(
                    lat = own.getDouble("lat"),
                    lon = own.getDouble("lon"),
                    accuracyM = own.getDouble("accuracyM"),
                    age = own.getLong("age"),
                ),
                sources = sources(input.getJSONArray("sources")),
                rssiDistanceM = if (input.has("rssiDistanceM") && !input.isNull("rssiDistanceM")) {
                    input.getDouble("rssiDistanceM")
                } else {
                    null
                },
                rangeM = if (input.has("rangeM") && !input.isNull("rangeM")) input.getInt("rangeM") else null,
                k = k,
            )
            val expectedFused = case.getJSONObject("expected").optJSONObject("fused")
            if (expectedFused == null) {
                assertNull("$id: expected no fused fix", result.fused)
            } else {
                assertNotNull("$id: expected a fused fix", result.fused)
                assertNear(expectedFused.getDouble("lat"), result.fused!!.lat, "$id fused lat", t)
                assertNear(expectedFused.getDouble("lon"), result.fused.lon, "$id fused lon", t)
                assertNear(expectedFused.getDouble("accM"), result.fused.accM, "$id fused accM", t)
            }
            val exp = case.getJSONObject("expected").getJSONObject("plot")
            val kind = exp.getString("kind")
            if (kind != "point") {
                assertTrue("$id: expected a list entry", result.plot is Radar6Plot.ListEntry)
                assertEquals("$id label", exp.getString("label"), (result.plot as Radar6Plot.ListEntry).label)
                continue
            }
            assertTrue("$id: expected a point", result.plot is Radar6Plot.Point)
            val plot = result.plot as Radar6Plot.Point
            assertEquals("$id label", exp.getString("label"), plot.label)
            assertEquals("$id labelKind", exp.getString("labelKind"), plot.labelKind)
            assertEquals("$id clamped", exp.getBoolean("clamped"), plot.clamped)
            assertNear(exp.getDouble("bearingDeg"), plot.bearingDeg, "$id bearingDeg", t)
            assertNear(exp.getDouble("distanceM"), plot.distanceM, "$id distanceM", t)
            assertNear(exp.getDouble("trueDistanceM"), plot.trueDistanceM, "$id trueDistanceM", t)
            assertNear(exp.getDouble("haloM"), plot.haloM, "$id haloM", t)
        }
    }

    @Test
    fun humanLeadExampleRejectsTheLonelyMethod() {
        val sources = listOf(
            LocFuse.Source("ble", 1.0, 2.0, 10.0, 996.0),
            LocFuse.Source("net", 1.0, 2.0, 12.0, 980.0),
            LocFuse.Source("rssi", 4.0, 6.0, 10.0, 998.0),
        )
        val result = LocFuse.fuseLocations(sources, 1000.0)
        assertNotNull(result)
        val got = result!!
        assertEquals(listOf("ble", "net"), got.used)
        assertEquals(listOf("rssi"), got.rejected)
        assertFalse(got.conflict)
        assertNear(1.0, got.lat, "lat", 1e-6)
        assertNear(2.0, got.lon, "lon", 1e-6)
        // accM is 10 m, not 1/sqrt(1/100 + 1/144): A and B are the same GPS reading over two transports.
        assertNear(10.0, got.accM, "accM", 1e-6)
    }

    @Test
    fun wideButHonestSourceCannotMoveTheFusedFix() {
        val ble = LocFuse.Source("ble", 43.96585, 28.64305, 8.0, 998.0)
        val rssi = LocFuse.Source("rssi", 43.96675, 28.64395, 200.0, 995.0)
        val got = LocFuse.fuseLocations(listOf(ble, rssi), 1000.0)!!
        assertEquals(listOf("ble", "rssi"), got.used)
        assertTrue(Radar3.haversineMeters(ble.lat, ble.lon, got.lat, got.lon) < 0.5)
        assertNear(8.0, got.accM, "accuracy floored at the best single method", 1e-6)
    }

    @Test
    fun noUsableMethodReturnsNullInsteadOfAStaleFix() {
        val expired = listOf(
            LocFuse.Source("ble", 43.96585, 28.64305, 8.0, 900.0),
            LocFuse.Source("net", 43.96585, 28.64305, 8.0, 900.0),
        )
        assertNull(LocFuse.fuseLocations(expired, 1000.0))
        assertNull(LocFuse.fuseLocations(emptyList(), 1000.0))
        assertNull(LocFuse.fuseLocations(null, 1000.0))
        // Unknown method, NaN, non-positive accuracy and out-of-range coordinates are all dropped.
        assertNull(
            LocFuse.fuseLocations(
                listOf(
                    LocFuse.Source("uwb", 43.96585, 28.64305, 8.0, 999.0),
                    LocFuse.Source("ble", Double.NaN, 28.64305, 8.0, 999.0),
                    LocFuse.Source("net", 43.96585, 28.64305, 0.0, 999.0),
                    LocFuse.Source("rssi", 91.0, 28.64305, 8.0, 999.0),
                ),
                1000.0,
            ),
        )
    }

    @Test
    fun perMethodTtlBoundariesAndClockSkew() {
        fun at(source: String, ageSec: Double) =
            listOf(LocFuse.Source(source, 43.96585, 28.64305, 8.0, 1000.0 - ageSec))
        for ((source, ttl) in listOf("ble" to 45.0, "net" to 60.0, "rssi" to 10.0)) {
            assertNotNull("$source at exactly $ttl s must survive", LocFuse.fuseLocations(at(source, ttl), 1000.0))
            assertNull("$source at ${ttl + 1} s must expire", LocFuse.fuseLocations(at(source, ttl + 1), 1000.0))
        }
        // A clock a few seconds ahead is skew, not a bad source; a fix from the far future is not a fix.
        assertNotNull(LocFuse.fuseLocations(at("ble", -LocFuse.FUTURE_TOLERANCE_SEC.toDouble()), 1000.0))
        assertNull(LocFuse.fuseLocations(at("ble", -(LocFuse.FUTURE_TOLERANCE_SEC + 1).toDouble()), 1000.0))
    }

    @Test
    fun oneFixPerMethodAndConflictKeepsTheMorePrecise() {
        val twoBle = listOf(
            LocFuse.Source("ble", 43.96585, 28.64305, 8.0, 998.0),
            LocFuse.Source("ble", 43.99, 28.7, 2.0, 999.0),
        )
        val first = LocFuse.fuseLocations(twoBle, 1000.0)!!
        assertNear(43.96585, first.lat, "first ble fix wins", 1e-6)
        assertEquals(listOf("ble"), first.used)

        // Two contradictory methods: keep the more precise, flag the conflict.
        val conflict = LocFuse.fuseLocations(
            listOf(
                LocFuse.Source("ble", 43.96585, 28.64305, 20.0, 999.0),
                LocFuse.Source("rssi", 43.97585, 28.65305, 5.0, 999.0),
            ),
            1000.0,
        )!!
        assertTrue(conflict.conflict)
        assertEquals(listOf("rssi"), conflict.used)
        assertEquals(listOf("ble"), conflict.rejected)
        assertNear(5.0, conflict.accM, "accuracy of the winner, not of the mean", 1e-6)
    }

    @Test
    fun gateIsAParameterAndDegradationKeepsAFix() {
        // Same 10 m-apart pair as the shared `k_param_widens_gate` vector.
        val pair = listOf(
            LocFuse.Source("ble", 43.96585, 28.64305, 8.0, 997.0),
            LocFuse.Source("rssi", 43.96585, 28.644298081340672, 5.0, 998.0),
        )
        assertTrue(LocFuse.fuseLocations(pair, 1000.0, k = LocFuse.K)!!.conflict)
        val wide = LocFuse.fuseLocations(pair, 1000.0, k = 50.0)!!
        assertFalse(wide.conflict)
        assertEquals(listOf("ble", "rssi"), wide.used)

        // A redundant system degrades instead of failing: drop one method, the rest carry the fix.
        val all = listOf(
            LocFuse.Source("ble", 43.96585, 28.64305, 6.0, 998.0),
            LocFuse.Source("net", 43.96587, 28.64307, 10.0, 990.0),
            LocFuse.Source("rssi", 43.96586, 28.64308, 15.0, 996.0),
        )
        val fusedAll = LocFuse.fuseLocations(all, 1000.0)!!
        for (missing in listOf("ble", "net", "rssi")) {
            val got = LocFuse.fuseLocations(all.filter { it.source != missing }, 1000.0)
            assertNotNull("two remaining methods ($missing missing) must still produce a fix", got)
            assertFalse("$missing missing: not a conflict", got!!.conflict)
            assertTrue(
                "$missing missing: fix moves < 5 m",
                Radar3.haversineMeters(fusedAll.lat, fusedAll.lon, got.lat, got.lon) < 5.0,
            )
        }
    }

    @Test
    fun fusedPeerFixIsTheR6HandOff() {
        val fused = LocFuse.Fused(43.96585, 28.64305, 6.0, listOf("ble", "net"), emptyList(), false)
        val peer = LocFuse.fusedPeerFix(fused, 1000)!!
        assertNear(43.96585, peer.lat, "peer lat", 1e-6)
        assertNear(6.0, peer.accuracyM, "peer accuracy", 1e-6)
        assertEquals(1000L, peer.rxAt)
        assertNull(LocFuse.fusedPeerFix(null, 1000))
    }
}
