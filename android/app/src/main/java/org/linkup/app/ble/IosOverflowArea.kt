package org.linkup.app.ble

/**
 * iOS "overflow area" advert (cefc2ff4, see docs/notes/ios-overflow-android.md).
 *
 * While LinkUp is backgrounded or the screen is locked, iOS moves the service UUID out of the
 * primary advert. It sends Apple manufacturer data instead: company 0x004C, payload
 * `01 <16-byte bitmask>`. Each advertised service UUID sets one bit, chosen by an undocumented
 * Apple hash. So Android's `ScanFilter.setServiceUuid(SERVICE_LINKUP)` never matches a
 * backgrounded iPhone.
 *
 * Bit numbering (empirical, David G. Young, OverflowAreaUtils.swift): position p is in
 * byte p / 8, bit p % 8, least significant bit first. Position 0 is byte 0 mask 0x01, and
 * position 127 is byte 15 mask 0x80.
 *
 * Pure Kotlin, no Android types, so it can be unit-tested on the JVM.
 */
object IosOverflowArea {
    /** Bluetooth SIG company identifier for Apple (little-endian `4C 00` on air). */
    const val APPLE_COMPANY_ID: Int = 0x004C

    /** First manufacturer-data byte of an overflow-area advert. */
    const val OVERFLOW_TYPE: Byte = 0x01

    const val BITMASK_BYTES: Int = 16
    const val PAYLOAD_BYTES: Int = 1 + BITMASK_BYTES
    const val BIT_COUNT: Int = BITMASK_BYTES * 8

    /**
     * The overflow bit of SERVICE_LINKUP (6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a00).
     *
     * Apple's UUID-to-bit hash is not published, so this cannot be computed. It must be measured
     * once with a real iPhone; the procedure is in the doc. Until then it is `null`, and
     * [scanFilter] matches every overflow advert, so the GATT check decides.
     */
    val LINKUP_BIT: Int? = null

    /** True if [payload] (manufacturer data for [APPLE_COMPANY_ID], without the company id) is an overflow advert. */
    fun isOverflowAdvert(payload: ByteArray?): Boolean =
        payload != null && payload.size >= PAYLOAD_BYTES && payload[0] == OVERFLOW_TYPE

    /** True if [bit] is set in an overflow-advert [payload]; false for anything else. */
    fun isBitSet(payload: ByteArray?, bit: Int): Boolean {
        require(bit in 0 until BIT_COUNT) { "bit must be 0..127, was $bit" }
        if (!isOverflowAdvert(payload)) return false
        val byte = payload!![1 + bit / 8].toInt() and 0xFF
        return (byte and (1 shl (bit % 8))) != 0
    }

    /** All set bit positions in an overflow-advert [payload] (empty for anything else). For logging the measurement. */
    fun bitsOf(payload: ByteArray?): List<Int> {
        if (!isOverflowAdvert(payload)) return emptyList()
        return (0 until BIT_COUNT).filter { isBitSet(payload, it) }
    }

    /** Builds an overflow-advert payload with [bits] set (tests and the measurement doc). */
    fun payloadWithBits(vararg bits: Int): ByteArray {
        val out = ByteArray(PAYLOAD_BYTES)
        out[0] = OVERFLOW_TYPE
        for (bit in bits) {
            require(bit in 0 until BIT_COUNT) { "bit must be 0..127, was $bit" }
            val i = 1 + bit / 8
            out[i] = (out[i].toInt() or (1 shl (bit % 8))).toByte()
        }
        return out
    }

    /** Data and mask for `ScanFilter.Builder().setManufacturerData(APPLE_COMPANY_ID, data, mask)`. */
    class FilterData(val data: ByteArray, val mask: ByteArray)

    /**
     * Manufacturer-data filter for a backgrounded iPhone running LinkUp.
     * - [bit] == null: matches any overflow advert (`data = [0x01]`, `mask = [0xFF]`). Every match
     *   still has to show SERVICE_LINKUP after GATT discovery.
     * - [bit] set: matches only overflow adverts with that bit set. Other apps can share the bit
     *   (128 bits, hash collisions), so the GATT check is still needed.
     */
    fun scanFilter(bit: Int? = LINKUP_BIT): FilterData {
        if (bit == null) return FilterData(byteArrayOf(OVERFLOW_TYPE), byteArrayOf(0xFF.toByte()))
        val data = payloadWithBits(bit)
        val mask = ByteArray(PAYLOAD_BYTES)
        mask[0] = 0xFF.toByte()
        mask[1 + bit / 8] = (1 shl (bit % 8)).toByte()
        return FilterData(data, mask)
    }
}

/**
 * AUDIT-6: bounds GATT probes to unverified Apple overflow-area candidates so rotating iOS RPAs
 * in a crowd cannot exhaust BLE connection slots or identity-connect budget when LINKUP_BIT is null.
 */
class IosOverflowProbeLimiter(
    private val maxProbesPerMinute: Int = DEFAULT_MAX_PROBES_PER_MINUTE,
    private val maxConcurrentProbes: Int = DEFAULT_MAX_CONCURRENT_PROBES,
    private val windowMs: Long = WINDOW_MS,
) {
    private val recentProbeTimestampsMs = ArrayDeque<Long>()

    @Synchronized
    fun tryAcquire(nowMs: Long, activeOverflowCount: Int): Boolean {
        if (activeOverflowCount >= maxConcurrentProbes) return false
        while (recentProbeTimestampsMs.isNotEmpty() && nowMs - recentProbeTimestampsMs.first() >= windowMs) {
            recentProbeTimestampsMs.removeFirst()
        }
        if (recentProbeTimestampsMs.size >= maxProbesPerMinute) return false
        recentProbeTimestampsMs.addLast(nowMs)
        return true
    }

    companion object {
        const val DEFAULT_MAX_PROBES_PER_MINUTE = 6
        const val DEFAULT_MAX_CONCURRENT_PROBES = 1
        const val WINDOW_MS = 60_000L
    }
}
