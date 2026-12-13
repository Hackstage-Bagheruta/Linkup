package org.linkup.app.protocol

import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * HEAT-GRID v2 uplink (`POST /grid`, HEAT-GRID §4.1): the same crowd level/bucket as v1 but for a global
 * ~50 m cell. Domain-separated from v1 so a v1 signature can never be replayed as a v2 one.
 *
 *   "linkup-heat-up-v2" (17 B ASCII)
 *   || cell_id      u64 BE (8 B)
 *   || level        u8 (1 B, 0..4)
 *   || people_bucket u8 (1 B, 0..4 or 255 unknown)
 *   || window_end   u32 BE (4 B)
 *   || install_pubkey (32 B)
 *   = 63 B
 *
 * The signing key is the PRIV-KEYLINK crowd key (HKDF from the anonymous report seed), not the report key.
 */
data class GridUplink(
    val cellId: Long,
    val level: Int,
    val peopleBucket: Int,
    val windowEnd: Long,
    val publicKey: ByteArray,
    val signature: ByteArray,
)

object HeatGridUplink {
    const val DOMAIN = "linkup-heat-up-v2"
    const val SIGNED_BYTES = 63
    const val UNKNOWN_BUCKET = 255

    fun signedBytes(
        cellId: Long,
        level: Int,
        peopleBucket: Int,
        windowEnd: Long,
        publicKey: ByteArray,
    ): ByteArray {
        require(cellId in 0L until (1L shl 40)) { "cell_id $cellId not a u40 grid cell" }
        require(level in 0..HeatGrid.MAX_LEVEL) { "level $level not in 0..${HeatGrid.MAX_LEVEL}" }
        require(peopleBucket in 0..4 || peopleBucket == UNKNOWN_BUCKET) {
            "people_bucket $peopleBucket not 0..4 or $UNKNOWN_BUCKET"
        }
        require(windowEnd in 0L..0xffffffffL) { "window_end $windowEnd not a u32" }
        require(publicKey.size == 32) { "install_pubkey must be 32 bytes" }
        return ByteBuffer.allocate(SIGNED_BYTES).order(ByteOrder.BIG_ENDIAN)
            .put(DOMAIN.toByteArray(Charsets.US_ASCII))
            .putLong(cellId)
            .put(level.toByte())
            .put(peopleBucket.toByte())
            .putInt(windowEnd.toInt())
            .put(publicKey)
            .array()
    }

    /** Signs with the crowd seed (already HKDF-derived); the caller must not pass the report seed. */
    fun sign(
        cellId: Long,
        level: Int,
        peopleBucket: Int,
        windowEnd: Long,
        crowdSeed: ByteArray,
    ): GridUplink {
        val publicKey = Ed25519Crypto.publicKeyFromSeed(crowdSeed)
        val signature = Ed25519Crypto.sign(
            crowdSeed,
            signedBytes(cellId, level, peopleBucket, windowEnd, publicKey),
        )
        return GridUplink(cellId, level, peopleBucket, windowEnd, publicKey, signature)
    }

    /**
     * Same upload gate as v1 (opt-in, >=30 s active scan, >=5 devices, fresh <=120 s fix, accuracy <=30 m),
     * plus a 60 s floor per install; a cell id replaces the Nibiru zone.
     */
    fun canUpload(
        sharing: Boolean,
        scanSeconds: Double,
        devices: Int,
        fixAge: Double,
        accuracyM: Double,
        lastUpload: Long?,
        now: Long,
    ): Boolean = HeatmapUplink.canUpload(sharing, scanSeconds, devices, fixAge, accuracyM, lastUpload, now)
}
