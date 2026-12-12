package org.linkup.app.protocol

import java.io.ByteArrayOutputStream

/**
 * §8 QR URI codec: case-sensitive params, lowercase hex, strict RFC 3986 percent-encoding
 * (%20 for space, NEVER '+').
 */
sealed class QrPayload {
    data class FriendPair(val userId: Bytes8, val displayName: String) : QrPayload()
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

    fun encodeFriendPair(userId: Bytes8, displayName: String): String {
        require(userId.isValidUserId()) { "Invalid user_id" }
        val trimmed = IdentityCodec.truncateUtf8AtCodePoint(displayName.trim())
        require(trimmed.isNotEmpty()) { "Display name must not be empty" }
        return "${SCHEME}pair?v=1&id=${userId.toHex()}&n=${rfc3986Encode(trimmed)}"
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
        if (version != "1") {
            return QrParseResult.Error("Unsupported QR version: v=$version")
        }

        return when (host) {
            "pair" -> parsePair(params)
            "org" -> parseOrg(params)
            else -> QrParseResult.Error("Unknown linkup host: $host")
        }
    }

    private fun parsePair(params: Map<String, String>): QrParseResult {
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
        return QrParseResult.Ok(QrPayload.FriendPair(userId, name))
    }

    private fun parseOrg(params: Map<String, String>): QrParseResult {
        val kidStr = params["kid"] ?: return QrParseResult.Error("Missing 'kid'")
        val pkHex = params["pk"] ?: return QrParseResult.Error("Missing 'pk'")
        val rawLabel = params["l"] ?: return QrParseResult.Error("Missing 'l'")
        if (rawLabel.contains('+') || rawLabel.any { it.isWhitespace() }) {
            return QrParseResult.Error("Raw '+' or whitespace not allowed in 'l'; use RFC 3986 %20/%2B")
        }
        val kid = kidStr.toIntOrNull()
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

    /** RFC 3986 percent-decoder: '+' stays literal '+', NEVER converted to space. */
    fun rfc3986Decode(encoded: String): String? {
        val out = ByteArrayOutputStream(encoded.length)
        var i = 0
        while (i < encoded.length) {
            val ch = encoded[i]
            if (ch == '%') {
                if (i + 2 >= encoded.length) return null
                val hi = Character.digit(encoded[i + 1], 16)
                val lo = Character.digit(encoded[i + 2], 16)
                if (hi < 0 || lo < 0) return null
                out.write((hi shl 4) or lo)
                i += 3
            } else {
                val utf8 = ch.toString().toByteArray(Charsets.UTF_8)
                out.write(utf8)
                i += 1
            }
        }
        val bytes = out.toByteArray()
        return IdentityCodec.decodeStrictUtf8(bytes, 0, bytes.size)
    }
}
