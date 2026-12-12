package org.linkup.app.protocol

import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction

/**
 * §3.2 IDENTITY characteristic encoder/decoder (10..41 bytes) + GATT read offset slicing.
 */
data class PeerIdentity(
    val userId: Bytes8,
    val displayName: String,
)

object IdentityCodec {
    const val MIN_NAME_BYTES = 1
    const val MAX_NAME_BYTES = 32
    const val MIN_IDENTITY_BYTES = 10
    const val MAX_IDENTITY_BYTES = 41

    /**
     * Truncates a UTF-8 display name to at most [maxBytes] at a Unicode code-point boundary (§2).
     */
    fun truncateUtf8AtCodePoint(name: String, maxBytes: Int = MAX_NAME_BYTES): String {
        val full = name.toByteArray(Charsets.UTF_8)
        if (full.size <= maxBytes) return name
        val sb = StringBuilder()
        var used = 0
        var i = 0
        while (i < name.length) {
            val cp = name.codePointAt(i)
            val charCount = Character.charCount(cp)
            val cpBytes = utf8ByteLength(cp)
            if (used + cpBytes > maxBytes) break
            sb.appendCodePoint(cp)
            used += cpBytes
            i += charCount
        }
        return sb.toString()
    }

    private fun utf8ByteLength(codePoint: Int): Int = when {
        codePoint <= 0x7F -> 1
        codePoint <= 0x7FF -> 2
        codePoint <= 0xFFFF -> 3
        else -> 4
    }

    fun encode(userId: Bytes8, displayName: String): ByteArray {
        require(userId.isValidUserId()) { "Invalid user_id: $userId" }
        val truncated = truncateUtf8AtCodePoint(displayName.trim(), MAX_NAME_BYTES)
        val nameBytes = truncated.toByteArray(Charsets.UTF_8)
        require(nameBytes.size in MIN_NAME_BYTES..MAX_NAME_BYTES) {
            "Display name UTF-8 length must be 1..32, got ${nameBytes.size}"
        }
        val out = ByteArray(BleSpec.ID_SIZE + 1 + nameBytes.size)
        System.arraycopy(userId.bytes, 0, out, 0, BleSpec.ID_SIZE)
        out[BleSpec.ID_SIZE] = nameBytes.size.toByte()
        System.arraycopy(nameBytes, 0, out, BleSpec.ID_SIZE + 1, nameBytes.size)
        return out
    }

    fun decode(raw: ByteArray): PeerIdentity? {
        if (raw.size !in MIN_IDENTITY_BYTES..MAX_IDENTITY_BYTES) return null
        val userId = Bytes8(raw.copyOfRange(0, BleSpec.ID_SIZE))
        if (!userId.isValidUserId()) return null
        val nameLen = raw[BleSpec.ID_SIZE].toInt() and 0xFF
        if (nameLen !in MIN_NAME_BYTES..MAX_NAME_BYTES) return null
        if (raw.size != BleSpec.ID_SIZE + 1 + nameLen) return null
        val name = decodeStrictUtf8(raw, BleSpec.ID_SIZE + 1, nameLen) ?: return null
        return PeerIdentity(userId, name)
    }

    /**
     * §3.2 Android BluetoothGattServer onCharacteristicReadRequest MUST slice from offset
     * so IDENTITY values up to 41 B still work over ATT Read Blob at MTU 23.
     * Returns null when offset is out of range (caller responds with GATT_INVALID_OFFSET).
     */
    fun sliceForRead(fullValue: ByteArray, offset: Int): ByteArray? {
        if (offset < 0 || offset > fullValue.size) return null
        return fullValue.copyOfRange(offset, fullValue.size)
    }

    internal fun decodeStrictUtf8(bytes: ByteArray, offset: Int, length: Int): String? {
        val decoder = Charsets.UTF_8.newDecoder()
            .onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT)
        return try {
            decoder.decode(ByteBuffer.wrap(bytes, offset, length)).toString()
        } catch (_: CharacterCodingException) {
            null
        }
    }
}
