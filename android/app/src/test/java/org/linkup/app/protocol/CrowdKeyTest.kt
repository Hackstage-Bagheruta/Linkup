package org.linkup.app.protocol

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File

/**
 * PRIV-KEYLINK (task 4087ee3d): replays 100% of `core/heatmap/traces/crowd_key_vectors.json`
 * and guards that `LinkUpBleService` signs crowd uplinks with the derived crowd seed rather than
 * the raw LOW-6 anonymous report seed.
 */
class CrowdKeyTest {

    private fun repoRoot(): File {
        var dir = File(System.getProperty("user.dir") ?: ".").absoluteFile
        while (dir.parentFile != null && !File(dir, "core/heatmap/traces/crowd_key_vectors.json").isFile) {
            dir = dir.parentFile
        }
        val f = File(dir, "core/heatmap/traces/crowd_key_vectors.json")
        assertTrue("crowd_key_vectors.json not found from ${System.getProperty("user.dir")}", f.isFile)
        return dir
    }

    private fun vectors(): JSONObject =
        JSONObject(File(repoRoot(), "core/heatmap/traces/crowd_key_vectors.json").readText(Charsets.UTF_8))

    private fun hexToBytes(hex: String): ByteArray {
        val out = ByteArray(hex.length / 2)
        for (i in out.indices) out[i] = hex.substring(i * 2, i * 2 + 2).toInt(16).toByte()
        return out
    }

    private fun bytesToHex(bytes: ByteArray): String =
        bytes.joinToString("") { "%02x".format(it.toInt() and 0xFF) }

    @Test
    fun constantsMatchVectors() {
        val c = vectors().getJSONObject("constants")
        assertEquals(c.getString("hkdf_hash"), CrowdKey.HKDF_HASH)
        assertEquals("00".repeat(32), c.getString("hkdf_salt"))
        assertEquals(c.getString("hkdf_info_ascii"), CrowdKey.HKDF_INFO)
        assertEquals(c.getInt("seed_bytes"), CrowdKey.SEED_BYTES)
    }

    @Test
    fun replaysAllDeriveVectorsAndCrowdUplinkSignatures() {
        val derive = vectors().getJSONArray("derive")
        assertTrue("expected >= 9 derive vectors, got ${derive.length()}", derive.length() >= 9)
        for (i in 0 until derive.length()) {
            val v = derive.getJSONObject(i)
            val id = v.getString("id")
            val reportSeedHex = v.getJSONObject("input").getString("report_seed")
            val reportSeed = hexToBytes(reportSeedHex)
            val exp = v.getJSONObject("expected")

            val reportPkHex = bytesToHex(Ed25519Crypto.publicKeyFromSeed(reportSeed))
            assertEquals("$id: report_pubkey", exp.getString("report_pubkey"), reportPkHex)

            val derivedSeedHex = CrowdKey.deriveCrowdSeedHex(reportSeedHex)
            assertEquals("$id: crowd_seed (hex)", exp.getString("crowd_seed"), derivedSeedHex)

            val kp = CrowdKey.crowdKeyFromReportSeed(reportSeed)
            val crowdSeedHex = bytesToHex(kp.seed)
            val crowdPkHex = bytesToHex(kp.publicKey)
            assertEquals("$id: crowd_seed (bytes)", exp.getString("crowd_seed"), crowdSeedHex)
            assertEquals("$id: crowd_pubkey", exp.getString("crowd_pubkey"), crowdPkHex)
            assertNotEquals("$id: crowd_pubkey must differ from report_pubkey", reportPkHex, crowdPkHex)
            assertNotEquals("$id: crowd_seed must differ from report_seed", reportSeedHex, crowdSeedHex)
            assertTrue("$id: crowd_pubkey must be usable", CrowdKey.isUsableInstallPubkey(kp.publicKey))

            val uplinkObj = exp.getJSONObject("crowd_uplink")
            val body = uplinkObj.getJSONObject("body")
            assertEquals("$id: install_pubkey", crowdPkHex, body.getString("install_pubkey"))

            val preimage = HeatmapUplink.signedBytes(
                zoneId = body.getInt("zone_id"),
                level = body.getInt("level"),
                bucket = body.getInt("people_range_bucket"),
                windowEnd = body.getLong("window_end"),
                publicKey = kp.publicKey,
            )
            assertEquals("$id: preimage", uplinkObj.getString("preimage"), bytesToHex(preimage))

            val signed = HeatmapUplink.sign(
                zoneId = body.getInt("zone_id"),
                level = body.getInt("level"),
                bucket = body.getInt("people_range_bucket"),
                windowEnd = body.getLong("window_end"),
                seed = kp.seed,
            )
            assertEquals("$id: signed publicKey", crowdPkHex, bytesToHex(signed.publicKey))
            assertEquals("$id: deterministic Ed25519 sig", body.getString("sig"), bytesToHex(signed.signature))
        }
    }

    @Test
    fun replaysAllErrorVectors() {
        val errors = vectors().getJSONArray("errors")
        assertTrue("expected error vectors", errors.length() >= 3)
        for (i in 0 until errors.length()) {
            val e = errors.getJSONObject(i)
            val id = e.getString("id")
            val badSeed = e.getJSONObject("input").getString("report_seed")
            try {
                CrowdKey.deriveCrowdSeedHex(badSeed)
                fail("$id: expected IllegalArgumentException for '$badSeed'")
            } catch (_: IllegalArgumentException) {
                // expected
            }
        }
    }

    @Test
    fun linkUpBleServiceSignsCrowdUplinkWithDerivedCrowdSeed() {
        val src = File(repoRoot(), "android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt")
            .readText(Charsets.UTF_8)
        assertTrue(
            "LinkUpBleService must derive crowdSeed via CrowdKey.deriveCrowdSeed(reportKeyStore.getOrCreateSeed32())",
            src.contains("CrowdKey.deriveCrowdSeed(reportKeyStore.getOrCreateSeed32())"),
        )
        assertFalse(
            "LinkUpBleService must not pass reportKeyStore.getOrCreateSeed32() directly into HeatmapUplink.sign",
            src.contains("HeatmapUplink.sign(zone!!, level!!, bucket, now, reportKeyStore.getOrCreateSeed32())"),
        )
    }
}
