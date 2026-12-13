package org.linkup.app.signal

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.ble.PeerSessionRegistry
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.PeerIdentity
import java.io.File
import kotlin.math.abs

/**
 * CAL-2 Android unit & cross-platform parity tests (63ec22e0):
 * - Reads `core/signal/traces/cal2_rssi_vectors.json` directly (single source of truth).
 * - Verifies all hysteresis vectors (3 dB exit guard at -62/-65 and -78/-81 dBm).
 * - Verifies meter hiding on non-IMMEDIATE bands ("Nearby", "Far", "Not nearby").
 * - Replays all 4 shared step-response / dtSec / body-dip / 30s-timeout scenarios within 1e-5 dB.
 * - Verifies PeerSessionRegistry 30s timeout -> OUT_OF_RANGE and band label integration.
 */
class Cal2RssiPipelineTest {

    private fun loadVectors(): JSONObject {
        val candidates = listOf(
            File("../../core/signal/traces/cal2_rssi_vectors.json"),
            File("../core/signal/traces/cal2_rssi_vectors.json"),
            File("core/signal/traces/cal2_rssi_vectors.json"),
        )
        val file = candidates.firstOrNull { it.exists() }
            ?: error("Missing core/signal/traces/cal2_rssi_vectors.json")
        return JSONObject(file.readText(Charsets.UTF_8))
    }

    @Test
    fun hysteresisAndDisplayVectorsMatchCoreReferenceExactly() {
        val root = loadVectors()
        val hyst = root.getJSONArray("hysteresis_vectors")
        assertTrue(hyst.length() >= 11)
        for (i in 0 until hyst.length()) {
            val v = hyst.getJSONObject(i)
            val cur = ProximityBucket.valueOf(v.getString("current"))
            val rssi = v.getDouble("rssi")
            val exp = ProximityBucket.valueOf(v.getString("expected"))
            assertEquals("hysteresis[$i] cur=$cur rssi=$rssi", exp, RssiBandClassifier.classify(rssi, cur))
        }

        val disp = root.getJSONArray("display_vectors")
        assertTrue(disp.length() >= 5)
        for (i in 0 until disp.length()) {
            val v = disp.getJSONObject(i)
            val band = ProximityBucket.valueOf(v.getString("band"))
            val dist = v.getDouble("distance_m")
            val expected = v.getString("expected")
            val actual = RssiBandClassifier.formatDisplay(band, dist)
            assertEquals("display[$i]", expected, actual)
            if (band != ProximityBucket.IMMEDIATE) {
                assertFalse("Meters must be hidden for $band: $actual", actual.contains(" m"))
            }
        }
    }

    @Test
    fun allFourSharedScenariosReplayWithin1e5DbOfCoreReference() {
        val root = loadVectors()
        val scenarios = root.getJSONArray("scenarios")
        assertEquals(4, scenarios.length())

        for (sIdx in 0 until scenarios.length()) {
            val sc = scenarios.getJSONObject(sIdx)
            val id = sc.getString("id")
            val txPower = sc.getDouble("tx_power_dbm")
            val tracker = Cal2RssiTracker(txPowerDbm = txPower)
            val steps = sc.getJSONArray("steps")

            for (i in 0 until steps.length()) {
                val st = steps.getJSONObject(i)
                when (val op = st.getString("op")) {
                    "sample" -> {
                        val out = tracker.update(st.getDouble("rssi"), st.getDouble("t"))
                        val exp = st.getJSONObject("expected")
                        assertTrue(
                            "$id[$i] p75 mismatch: exp=${exp.getDouble("prefiltered_rssi")} act=${out.prefilteredRssiDbm}",
                            abs(out.prefilteredRssiDbm - exp.getDouble("prefiltered_rssi")) <= 1e-5,
                        )
                        assertTrue(
                            "$id[$i] filtered mismatch: exp=${exp.getDouble("filtered_rssi")} act=${out.filteredRssiDbm}",
                            abs(out.filteredRssiDbm - exp.getDouble("filtered_rssi")) <= 1e-5,
                        )
                        assertEquals("$id[$i] band", ProximityBucket.valueOf(exp.getString("band")), out.band)
                        assertEquals("$id[$i] display", exp.getString("display_text"), out.displayText)
                        if (exp.has("distance_m")) {
                            assertTrue(
                                "$id[$i] distance_m mismatch: exp=${exp.getDouble("distance_m")} act=${out.distanceM}",
                                abs(out.distanceM - exp.getDouble("distance_m")) <= 1e-5,
                            )
                        }
                    }
                    "check_timeout" -> {
                        val expBand = ProximityBucket.valueOf(st.getJSONObject("expected").getString("band"))
                        assertEquals("$id[$i] timeout band", expBand, tracker.bandAt(st.getDouble("now")))
                    }
                    else -> throw AssertionError("Unknown op $op")
                }
            }
        }
    }

    @Test
    fun peerSessionRegistryUsesCal2BandsAnd30sTimeout() {
        var nowMs = 100_000L
        val reg = PeerSessionRegistry(clockMs = { nowMs })
        val alice = Bytes8.fromHex("a1a1a1a1a1a1a1a1")
        reg.pairFriend(alice, "Alice")

        // Very close advert (-58 dBm) -> IMMEDIATE with "Very close · About ... m"
        reg.onIdentityResolved("AA:BB:CC:DD:EE:01", PeerIdentity(alice, "Alice"), rssi = -58)
        val snap1 = reg.snapshots().single()
        assertEquals(ProximityBucket.IMMEDIATE, snap1.proximity)
        assertTrue(snap1.proximityLabel.startsWith("Very close \u00B7 About "))

        // Oscillating to -64 dBm stays IMMEDIATE due to 3 dB exit hysteresis (exit < -65)
        nowMs += 3_000L
        reg.onScanSeen("AA:BB:CC:DD:EE:01", rssi = -64)
        assertEquals(ProximityBucket.IMMEDIATE, reg.snapshots().single().proximity)

        // Advance 31 seconds without adverts -> OUT_OF_RANGE ("Not nearby")
        nowMs += 31_000L
        val stale = reg.snapshots().single()
        assertEquals(ProximityBucket.OUT_OF_RANGE, stale.proximity)
        assertEquals("Not nearby", stale.proximityLabel)
    }

    @Test
    fun radarCal1DistanceIsStrictlyMonotonicAndRespectsPlatformTxPower() {
        val root = loadVectors()
        val platformTx = root.getJSONArray("platform_tx_vectors")
        for (i in 0 until platformTx.length()) {
            val v = platformTx.getJSONObject(i)
            assertEquals(
                v.getDouble("expected_tx_power_dbm"),
                Cal2Calibration.txPowerForPlatform(v.getString("peer_platform")),
                1e-9,
            )
        }

        val mono = root.getJSONArray("distance_monotonicity_vectors")
        val byPlatform = HashMap<String, MutableList<Pair<Double, Double>>>()
        for (i in 0 until mono.length()) {
            val row = mono.getJSONObject(i)
            val platform = row.getString("peer_platform")
            val tx = row.getDouble("tx_power_dbm")
            val rssi = row.getDouble("filtered_rssi")
            val expDist = row.getDouble("expected_distance_m")
            val actual = Cal2Calibration.rssiToDistanceMeters(rssi, tx)
            assertTrue(
                "monotonicity[$i] $platform@$rssi: exp=$expDist act=$actual",
                abs(actual - expDist) <= 1e-5,
            )
            byPlatform.getOrPut(platform) { ArrayList() }.add(rssi to actual)
        }
        assertEquals(setOf("android", "ios"), byPlatform.keys)
        for ((platform, pairs) in byPlatform) {
            var prev = 0.0
            for ((rssi, dist) in pairs) {
                assertTrue("distanceM must strictly increase as RSSI drops ($platform@$rssi: $dist <= $prev)", dist > prev)
                prev = dist
            }
        }
    }
}
