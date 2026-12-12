package org.linkup.app.protocol

import java.security.SecureRandom
import java.util.UUID

/**
 * Canonical constants from BLE-SPEC v1.2 (docs/SPEC.md).
 * NEVER modify UUIDs or wire offsets without a SPEC_CHANGE.
 */
object BleSpec {
    // §3 GATT UUIDs
    val SERVICE_LINKUP: UUID = UUID.fromString("6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a00")
    val CHAR_IDENTITY: UUID = UUID.fromString("6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a01")
    val CHAR_INBOX: UUID = UUID.fromString("6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a02")

    // §3.3 Connection and MTU
    const val REQUESTED_MTU = 185
    const val MIN_MTU = 23
    const val MAX_GATT_WRITE_BYTES = 512
    const val MAX_OUTBOUND_CONNECTIONS = 4
    const val PEER_COOLDOWN_MS = 10_000L

    // §4 Chunk layer
    const val CHUNK_HEADER_SIZE = 4
    const val MIN_CHUNK_BYTES = 5
    const val MAX_CHUNK_COUNT = 255
    const val REASSEMBLY_TIMEOUT_MS = 10_000L

    // §5 Frame layer
    const val VERSION: Byte = 0x01
    const val TYPE_MSG: Byte = 0x01
    const val TYPE_RECEIPT: Byte = 0x02
    const val TYPE_BCAST: Byte = 0x03
    const val TYPE_LOC: Byte = 0x04
    const val TYPE_FRIEND_REQ: Byte = 0x05
    const val TYPE_FRIEND_ACK: Byte = 0x06
    const val TYPE_FRIEND_CONFIRM: Byte = 0x07

    const val FLAG_NEEDS_RECEIPT: Byte = 0x01

    const val BCAST_KIND_ALERT: Byte = 0x01
    const val BCAST_KIND_STAGE_UPDATE: Byte = 0x02
    const val BCAST_KIND_REPORT: Byte = 0x03
    const val BCAST_KIND_VOTE: Byte = 0x04
    const val BCAST_KIND_RESOLVE: Byte = 0x05
    const val BCAST_KIND_HEATMAP: Byte = 0x06

    const val HEADER_SIZE = 38
    const val ID_SIZE = 8
    const val SIGNATURE_SIZE = 64
    const val MAX_FRAME_SIZE = 512

    const val MAX_HOPS_LIMIT = 2
    const val DEFAULT_MAX_HOPS = 2

    const val MIN_TTL_SEC = 1
    const val MAX_TTL_SEC = 21_600
    const val DEFAULT_MSG_TTL_SEC = 3_600
    const val RECEIPT_TTL_SEC = 3_600
    const val DEFAULT_BCAST_TTL_SEC = 1_800
    const val LOC_TTL_MAX_SEC = 60
    const val DEFAULT_LOC_TTL_SEC = 30
    const val FRIEND_REQ_TTL_MAX_SEC = 600
    const val DEFAULT_FRIEND_REQ_TTL_SEC = 60
    const val FRIEND_ACK_TTL_MAX_SEC = 60
    const val DEFAULT_FRIEND_ACK_TTL_SEC = 30
    const val FRIEND_CONFIRM_TTL_MAX_SEC = 60
    const val DEFAULT_FRIEND_CONFIRM_TTL_SEC = 30

    const val MSG_PAYLOAD_MIN = 1
    const val MSG_PAYLOAD_MAX = 280
    const val RECEIPT_PAYLOAD_LEN = 8
    const val BCAST_PAYLOAD_MIN = 3
    const val BCAST_PAYLOAD_MAX = 394
    const val BCAST_ALERT_BODY_MIN = 1
    const val BCAST_ALERT_BODY_MAX = 200
    const val BCAST_STAGE_JSON_MIN = 1
    const val BCAST_STAGE_JSON_MAX = 392
    const val LOC_PAYLOAD_LEN = 44
    const val FRIEND_REQ_PAYLOAD_MIN = 82
    const val FRIEND_REQ_PAYLOAD_MAX = 113
    const val FRIEND_ACK_PAYLOAD_LEN = 40
    const val FRIEND_CONFIRM_PAYLOAD_LEN = 24

    // §7.4 Mutual pairing v1.3 timers & token limits
    const val QR_TOKEN_SIZE = 16
    const val QR_TOKEN_TTL_SEC = 600L
    const val PAIRING_ACK_WAIT_TIMEOUT_SEC = 30L
    const val PAIRING_SAS_TIMEOUT_SEC = 60L
    const val PAIRING_CONFIRM_RETRY_MS = 2_000L

    // §6 Store-and-forward limits
    const val CLOCK_SKEW_SEC = 300L
    const val SEEN_SET_CAP = 4096
    const val OUTBOUND_QUEUE_CAP = 256

    // §7.2 Key preload
    const val MAX_ORG_KEYS = 8

    // §2 Special IDs
    val ZERO_ID = Bytes8(ByteArray(ID_SIZE) { 0x00 })
    val BROADCAST_ID = Bytes8(ByteArray(ID_SIZE) { 0xFF.toByte() })

    /**
     * §3.3 Android 14+ (API 34+) may negotiate MTU 517 regardless of requestMtu(185),
     * and 517 - 3 = 514 would exceed the 512-byte BLE attribute maximum.
     */
    fun usableWriteSize(negotiatedMtu: Int): Int {
        val safeMtu = maxOf(negotiatedMtu, MIN_MTU)
        return minOf(safeMtu - 3, MAX_GATT_WRITE_BYTES)
    }
}

/**
 * Immutable 8-byte identifier (user_id, msg_id, org_src_id, BROADCAST_ID) with value equality.
 */
class Bytes8(raw: ByteArray) {
    private val data: ByteArray = raw.copyOf()

    init {
        require(data.size == BleSpec.ID_SIZE) { "Bytes8 requires exactly 8 bytes, got ${data.size}" }
    }

    val bytes: ByteArray
        get() = data.copyOf()

    fun isZero(): Boolean = data.all { it == 0x00.toByte() }

    fun isBroadcast(): Boolean = data.all { it == 0xFF.toByte() }

    /** §2: user_id is never all 0x00 and never all 0xff. */
    fun isValidUserId(): Boolean = !isZero() && !isBroadcast()

    fun toHex(): String = data.toLowerHex()

    /** §6.3: fallback Hop Trace display uses first 4 bytes in lowercase hex. */
    fun shortHex(): String = data.copyOfRange(0, 4).toLowerHex()

    override fun equals(other: Any?): Boolean = other is Bytes8 && data.contentEquals(other.data)

    override fun hashCode(): Int = data.contentHashCode()

    override fun toString(): String = toHex()

    companion object {
        private val rng = SecureRandom()

        fun fromHex(hex: String): Bytes8 {
            val bytes = hex.hexToBytes()
            require(bytes.size == BleSpec.ID_SIZE) { "Expected 16 hex chars, got ${hex.length}" }
            return Bytes8(bytes)
        }

        fun randomUserId(random: SecureRandom = rng): Bytes8 {
            val buf = ByteArray(BleSpec.ID_SIZE)
            while (true) {
                random.nextBytes(buf)
                val id = Bytes8(buf)
                if (id.isValidUserId()) return id
            }
        }

        fun randomMsgId(random: SecureRandom = rng): Bytes8 {
            val buf = ByteArray(BleSpec.ID_SIZE)
            random.nextBytes(buf)
            return Bytes8(buf)
        }
    }
}

private val HEX_CHARS = "0123456789abcdef".toCharArray()

fun ByteArray.toLowerHex(): String {
    val out = CharArray(size * 2)
    for (i in indices) {
        val v = this[i].toInt() and 0xFF
        out[i * 2] = HEX_CHARS[v ushr 4]
        out[i * 2 + 1] = HEX_CHARS[v and 0x0F]
    }
    return String(out)
}

fun String.hexToBytes(): ByteArray {
    val clean = replace(" ", "").replace("\n", "").replace("\r", "").replace("\t", "")
    require(clean.length % 2 == 0) { "Odd hex string length: ${clean.length}" }
    val out = ByteArray(clean.length / 2)
    for (i in out.indices) {
        val hi = Character.digit(clean[i * 2], 16)
        val lo = Character.digit(clean[i * 2 + 1], 16)
        require(hi >= 0 && lo >= 0) { "Invalid hex character at index ${i * 2}" }
        out[i] = ((hi shl 4) or lo).toByte()
    }
    return out
}
