package org.linkup.app.protocol

import kotlin.math.abs

/**
 * AUDIT-7 (1a72fe0d): moved out of `src/main` (was the tail of `HeatmapSync.kt`) so the release build carries
 * no mock sync implementation. Test sourceset only; the production contract is `HeatmapSyncService`.
 */
class MockHeatmapSyncService(private val zoneCount: Int = 32) : HeatmapSyncService {
    var frame: ByteArray? = null
    private val lastAccepted = mutableMapOf<String, Long>()
    override fun fetchHeatmap(): ByteArray? = frame?.copyOf()
    override fun postCrowd(uplink: CrowdUplink, nowSec: Long): Boolean {
        if (uplink.zoneId !in 0 until zoneCount || uplink.level !in 0..4 ||
            (uplink.peopleRangeBucket !in 0..4 && uplink.peopleRangeBucket != 255) ||
            uplink.windowEnd !in (nowSec - 180)..(nowSec + 60) || uplink.publicKey.size != 32 ||
            uplink.signature.size != 64 || !Ed25519Crypto.orgSrcId(uplink.publicKey).isValidUserId()) return false
        val key = uplink.publicKey.toLowerHex()
        if (lastAccepted[key]?.let { abs(nowSec - it) < 60 } == true) return false
        val preimage = HeatmapUplink.signedBytes(uplink.zoneId, uplink.level, uplink.peopleRangeBucket, uplink.windowEnd, uplink.publicKey)
        if (!Ed25519Crypto.verify(uplink.publicKey, preimage, uplink.signature)) return false
        lastAccepted[key] = nowSec
        return true
    }
}
