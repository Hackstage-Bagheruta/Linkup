package org.linkup.app.protocol

import java.io.ByteArrayOutputStream
import java.util.Base64

/**
 * §8 QR URI codec: case-sensitive params, lowercase hex, strict RFC 3986 percent-encoding
 * (%20 for space, NEVER '+'). Supports v=1 (legacy) and v=2 (SPEC v1.3 with &pk, &ik, &t).
 */
sealed class QrPayload {
    data class FriendPair(
        val userId: Bytes8,
        val displayName: String,
        val version: Int = 1,
        val x25519Pub: ByteArray? = null,
        val ed25519Pub: ByteArray? = null,
        val qrToken: ByteArray? = null,
    ) : QrPayload() {
        val isV2: Boolean get() = version == 2

        override fun equals(other: Any?): Boolean {
            if (this === other) return true
            if (other !is FriendPair) return false
            return userId == other.userId &&
                displayName == other.displayName &&
                version == other.version &&
                (x25519Pub?.contentEquals(other.x25519Pub) ?: (other.x25519Pub == null)) &&
                (ed25519Pub?.contentEquals(other.ed25519Pub) ?: (other.ed25519Pub == null)) &&
                (qrToken?.contentEquals(other.qrToken) ?: (other.qrToken == null))
        }

        override fun hashCode(): Int {
            var r = userId.hashCode()
            r = 31 * r + displayName.hashCode()
            r = 31 * r + version
            r = 31 * r + (x25519Pub?.contentHashCode() ?: 0)
            r = 31 * r + (ed25519Pub?.contentHashCode() ?: 0)
            r = 31 * r + (qrToken?.contentHashCode() ?: 0)
            return r
        }
    }
    data class OrgKey(val keyId: Int, val publicKey: ByteArray, val label: String) : QrPayload() {
        override fun equals(other: Any?): Boolean =
            other is OrgKey && keyId == other.keyId &&
                publicKey.contentEquals(other.publicKey) && label == other.label

        override fun hashCode(): Int =
            31 * (31 * keyId + publicKey.contentHashCode()) + label.hashCode()
    }
}

sealed class QrParseResult {
    data class Ok(val payload: QrPayload) : QrParseResult()
    data class Error(val message: String) : QrParseResult()
}

object QrPayloadCodec {
    private const val SCHEME = "linkup://"
    private val HEX_LOWER_REGEX = Regex("^[0-9a-f]+$")
    private val B64URL_UNPADDED_REGEX = Regex("^[A-Za-z0-9_-]+$")

    fun encodeFriendPair(userId: Bytes8, displayName: String): String {
        require(userId.isValidUserId()) { "Invalid user_id" }
        val trimmed = IdentityCodec.truncateUtf8AtCodePoint(displayName.trim())
        require(trimmed.isNotEmpty()) { "Display name must not be empty" }
        return "${SCHEME}pair?v=1&id=${userId.toHex()}&n=${rfc3986Encode(trimmed)}"
    }

    /** §8.1 v=2 QR URI carrying X25519 pk (32B), Ed25519 ik (32B), and rotating 16B token t. */
    fun encodeFriendPairV2(
        userId: Bytes8,
        displayName: String,
        x25519Pub32: ByteArray,
        ed25519Pub32: ByteArray,
        qrToken16: ByteArray,
    ): String {
        require(userId.isValidUserId()) { "Invalid user_id" }
        require(x25519Pub32.size == 32) { "X25519 pk must be 32 bytes" }
        require(ed25519Pub32.size == 32) { "Ed25519 ik must be 32 bytes" }
        require(qrToken16.size == BleSpec.QR_TOKEN_SIZE) { "QR token t must be 16 bytes" }
        val trimmed = IdentityCodec.truncateUtf8AtCodePoint(displayName.trim())
        require(trimmed.isNotEmpty()) { "Display name must not be empty" }
        val enc = Base64.getUrlEncoder().withoutPadding()
        return "${SCHEME}pair?v=2&id=${userId.toHex()}&n=${rfc3986Encode(trimmed)}" +
            "&pk=${enc.encodeToString(x25519Pub32)}" +
            "&ik=${enc.encodeToString(ed25519Pub32)}" +
            "&t=${enc.encodeToString(qrToken16)}"
    }

    fun encodeOrgKey(keyId: Int, publicKey: ByteArray, label: String): String {
        require(keyId in 0..255) { "key_id out of u8 range" }
        require(publicKey.size == 32) { "Ed25519 pk must be 32 bytes" }
        return "${SCHEME}org?v=1&kid=$keyId&pk=${publicKey.toLowerHex()}&l=${rfc3986Encode(label)}"
    }

    fun parse(uri: String): QrParseResult {
        val trimmed = uri.trim()
        if (!trimmed.startsWith(SCHEME)) {
            return QrParseResult.Error("Unsupported URI scheme (expected linkup://)")
        }
        val rest = trimmed.substring(SCHEME.length)
        val qIdx = rest.indexOf('?')
        if (qIdx <= 0 || qIdx == rest.lastIndex) {
            return QrParseResult.Error("Missing query parameters")
        }
        val host = rest.substring(0, qIdx)
        val query = rest.substring(qIdx + 1)
        val params = parseQuery(query) ?: return QrParseResult.Error("Malformed query parameters")

        val version = params["v"]
            ?: return QrParseResult.Error("Missing version parameter 'v'")

        return when (host) {
            "pair" -> when (version) {
                "1" -> parsePair(params, version = 1)
                "2" -> parsePair(params, version = 2)
                else -> QrParseResult.Error("Unsupported QR version: v=$version")
            }
            "org" -> {
                if (version != "1") {
                    return QrParseResult.Error("Unsupported QR version: v=$version")
                }
                parseOrg(params)
            }
            else -> QrParseResult.Error("Unknown linkup host: $host")
        }
    }

    private fun parsePair(params: Map<String, String>, version: Int): QrParseResult {
        val idHex = params["id"] ?: return QrParseResult.Error("Missing 'id'")
        val rawName = params["n"] ?: return QrParseResult.Error("Missing 'n'")
        if (rawName.contains('+') || rawName.any { it.isWhitespace() }) {
            return QrParseResult.Error("Raw '+' or whitespace not allowed in 'n'; use RFC 3986 %20/%2B")
        }
        if (idHex.length != 16 || !HEX_LOWER_REGEX.matches(idHex)) {
            return QrParseResult.Error("Invalid 'id' (expected 16 lowercase hex chars)")
        }
        val userId = Bytes8.fromHex(idHex)
        if (!userId.isValidUserId()) {
            return QrParseResult.Error("Reserved user_id rejected")
        }
        val name = rfc3986Decode(rawName)
            ?: return QrParseResult.Error("Invalid percent-encoding in 'n'")
        if (name.isBlank()) {
            return QrParseResult.Error("Display name 'n' must not be empty")
        }
        val nameBytes = name.toByteArray(Charsets.UTF_8)
        if (nameBytes.size !in IdentityCodec.MIN_NAME_BYTES..IdentityCodec.MAX_NAME_BYTES) {
            return QrParseResult.Error("Display name UTF-8 length must be 1..32 bytes")
        }
        if (version == 1) {
            return QrParseResult.Ok(QrPayload.FriendPair(userId, name, version = 1))
        }
        val pkRaw = params["pk"] ?: return QrParseResult.Error("Missing 'pk' in v=2 pairing QR")
        val ikRaw = params["ik"] ?: return QrParseResult.Error("Missing 'ik' in v=2 pairing QR")
        val tRaw = params["t"] ?: return QrParseResult.Error("Missing 't' in v=2 pairing QR")
        val pk = decodeStrictBase64Url(pkRaw, expectedChars = 43, expectedBytes = 32)
            ?: return QrParseResult.Error("Invalid 'pk' (expected 43-char unpadded base64url 32B X25519 key)")
        val ik = decodeStrictBase64Url(ikRaw, expectedChars = 43, expectedBytes = 32)
            ?: return QrParseResult.Error("Invalid 'ik' (expected 43-char unpadded base64url 32B Ed25519 key)")
        val token = decodeStrictBase64Url(tRaw, expectedChars = 22, expectedBytes = BleSpec.QR_TOKEN_SIZE)
            ?: return QrParseResult.Error("Invalid 't' (expected 22-char unpadded base64url 16B QR token)")
        return QrParseResult.Ok(
            QrPayload.FriendPair(
                userId = userId,
                displayName = name,
                version = 2,
                x25519Pub = pk,
                ed25519Pub = ik,
                qrToken = token,
            ),
        )
    }

    private fun decodeStrictBase64Url(raw: String, expectedChars: Int, expectedBytes: Int): ByteArray? {
        if (raw.length != expectedChars || !B64URL_UNPADDED_REGEX.matches(raw)) return null
        val decoded = runCatching { Base64.getUrlDecoder().decode(raw) }.getOrNull() ?: return null
        if (decoded.size != expectedBytes) return null
        // Verify canonical re-encoding (rejects non-zero trailing pad bits).
        val canonical = Base64.getUrlEncoder().withoutPadding().encodeToString(decoded)
        return if (canonical == raw) decoded else null
    }

    private fun parseOrg(params: Map<String, String>): QrParseResult {
        val kidStr = params["kid"] ?: return QrParseResult.Error("Missing 'kid'")
        val pkHex = params["pk"] ?: return QrParseResult.Error("Missing 'pk'")
        val rawLabel = params["l"] ?: return QrParseResult.Error("Missing 'l'")
        if (rawLabel.contains('+') || rawLabel.any { it.isWhitespace() }) {
            return QrParseResult.Error("Raw '+' or whitespace not allowed in 'l'; use RFC 3986 %20/%2B")
        }
        // QR-DEVICE-PASS (F-08): SPEC §8.2 says `kid=<key_id decimal>`. Kotlin's toIntOrNull() also
        // accepts a leading sign, so `kid=+5` used to be stored as key_id 5 (a key id that no
        // organizer ever published); iOS already refuses it. Digits only, then the range check.
        val kid = kidStr.takeIf { s -> s.isNotEmpty() && s.all { it in '0'..'9' } }?.toIntOrNull()
        if (kid == null || kid !in 0..255) {
            return QrParseResult.Error("Invalid 'kid' (expected decimal 0..255)")
        }
        if (pkHex.length != 64 || !HEX_LOWER_REGEX.matches(pkHex)) {
            return QrParseResult.Error("Invalid 'pk' (expected 64 lowercase hex chars)")
        }
        val label = rfc3986Decode(rawLabel)
            ?: return QrParseResult.Error("Invalid percent-encoding in 'l'")
        if (label.isBlank()) {
            return QrParseResult.Error("Organizer label 'l' must not be empty")
        }
        return QrParseResult.Ok(QrPayload.OrgKey(kid, pkHex.hexToBytes(), label))
    }

    private fun parseQuery(query: String): Map<String, String>? {
        val map = LinkedHashMap<String, String>()
        for (part in query.split('&')) {
            if (part.isEmpty()) return null
            val eq = part.indexOf('=')
            if (eq <= 0) return null
            val k = part.substring(0, eq)
            val v = part.substring(eq + 1)
            map[k] = v
        }
        return map
    }

    /** RFC 3986 unreserved: ALPHA / DIGIT / "-" / "." / "_" / "~". Space -> %20, never '+'. */
    fun rfc3986Encode(value: String): String {
        val bytes = value.toByteArray(Charsets.UTF_8)
        val sb = StringBuilder(bytes.size)
        val hex = "0123456789ABCDEF"
        for (b in bytes) {
            val c = b.toInt() and 0xFF
            val unreserved = (c in 'A'.code..'Z'.code) ||
                (c in 'a'.code..'z'.code) ||
                (c in '0'.code..'9'.code) ||
                c == '-'.code || c == '.'.code || c == '_'.code || c == '~'.code
            if (unreserved) {
                sb.append(c.toChar())
            } else {
                sb.append('%')
                sb.append(hex[c ushr 4])
                sb.append(hex[c and 0x0F])
            }
        }
        return sb.toString()
    }

    /**
     * RFC 3986 percent-decoder: '+' stays literal '+', NEVER converted to space.
     *
     * QR-DEVICE-PASS (F-07): walks the URI's UTF-8 **bytes**, not UTF-16 code units. Re-encoding
     * `ch.toString()` per unit turns each half of a surrogate pair into '?' (U+FFFD's ASCII cousin),
     * so a raw (unescaped) astral character in `n` came back as `"??"` instead of the scalar — silent
     * corruption of the name the user then sees in the friend list and on the SAS prompt. iOS already
     * walks bytes and keeps the scalar; the two platforms now agree.
     */
    fun rfc3986Decode(encoded: String): String? {
        val utf8 = encoded.toByteArray(Charsets.UTF_8)
        val out = ByteArrayOutputStream(utf8.size)
        var i = 0
        while (i < utf8.size) {
            val b = utf8[i].toInt() and 0xFF
            if (b == '%'.code) {
                if (i + 2 >= utf8.size) return null
                val hi = Character.digit(utf8[i + 1].toInt(), 16)
                val lo = Character.digit(utf8[i + 2].toInt(), 16)
                if (hi < 0 || lo < 0) return null
                out.write((hi shl 4) or lo)
                i += 3
            } else {
                out.write(b)
                i += 1
            }
        }
        val bytes = out.toByteArray()
        return IdentityCodec.decodeStrictUtf8(bytes, 0, bytes.size)
    }
}
