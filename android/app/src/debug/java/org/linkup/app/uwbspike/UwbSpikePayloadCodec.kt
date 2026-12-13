package org.linkup.app.uwbspike

import java.util.Base64

/**
 * UWB-SPIKE-ANDROID (task `e05cecdc`): the **debug-only, out-of-band** carrier for an Android UWB
 * session identifier. Sibling of the iOS `UWBSpikeTokenCodec` (task `89220f17`,
 * `docs/ops/IOS-UWB-SPIKE.md` §2), and deliberately the same URI shape.
 *
 * # What crosses the room, and what does not
 *
 * iOS carries an `NIDiscoveryToken` in `c`. **Android cannot mint or read one** — that is the
 * MUST-NOT of `docs/ops/UWB-FIELD-TEST.md` §2 (`uwb-repos-ios.md` §6.1), so on this platform `c`
 * carries a **16-byte session identifier** instead: a value each phone mints locally and shows as a
 * QR. [UwbSpikeSessionPlan] turns the two identifiers into the DS-TWR session id, the two UWB
 * addresses and the key material, so the exchange is symmetric and neither side is special.
 *
 * Nothing here is a LinkUp wire frame: `RANGE 0x08` is parked (`UWBFINDING` §3.2–§3.4), no frame is
 * built, no spec changes, and both ends of this carrier sit in `src/debug/`.
 *
 * # CodecRefusal, never repair
 *
 * A codec that repaired a damaged code would start a session against the wrong peer. Every shape
 * rule is therefore a **named refusal**:
 *
 * | CodecRefusal | What produced it |
 * |---|---|
 * | `empty` | nothing typed, nothing scanned |
 * | `typo` | checksum mismatch — a mistyped payload |
 * | `truncated` | the code was cut short: no `://`, no `?`, a dangling `&`, or `v`/`c`/`k` missing |
 * | `wrong_scheme` / `wrong_host` / `wrong_version` | an older build's code, or a future one |
 * | `unexpected_parameter` | an unknown query key (never silently ignored) |
 * | `not_base64url` / `non_canonical` | `c` is not a canonical base64url payload |
 * | `ios_discovery_token` | **MUST-NOT**: an Apple `NIDiscoveryToken` arrived where an Android id belongs |
 * | `too_large` | payload beyond what this UI will carry |
 * | `bad_session_id` | decodes cleanly but is not a 16-byte Android session identifier |
 *
 * `ios_discovery_token` is checked **before** the checksum and before the length rule, and the codec
 * is the only door into the session, so an Apple token is unreachable for every downstream gate and
 * for `androidx.core.uwb` itself. An iOS archived token happens to satisfy our checksum (same FNV-1a
 * over the same bytes), which is exactly why the check cannot be the checksum.
 */
object UwbSpikePayloadCodec {

    /** The app's existing scheme (`QrPayloadCodec` / `IdentityCodec` use `linkup`). */
    const val SCHEME = "linkup"

    /** A host the shipped parser refuses, so a spike code can never be read as a pairing code. */
    const val HOST = "uwb-spike"

    const val VERSION = 1

    /** Android session identifiers are exactly 16 bytes; an Apple token is hundreds. */
    const val SESSION_ID_BYTES = 16

    /** What this QR/typed form is willing to hold. A shape rule, not a capacity one. */
    const val MAX_CARRIER_BYTES = 1200

    /**
     * `UWB-FINDING` §3.1's parked `token_len <= 420`. Reported by the screen so the field pass can
     * record whether the cap would bind; never a reason to refuse this debug exchange.
     */
    const val RANGE_FRAME_CAP_BYTES = 420

    private const val CHECKSUM_LENGTH = 8

    /** Every refusal the codec can produce, by name. */
    enum class CodecRefusal(val wire: String) {
        EMPTY("empty"),
        TYPO("typo"),
        TRUNCATED("truncated"),
        WRONG_SCHEME("wrong_scheme"),
        WRONG_HOST("wrong_host"),
        WRONG_VERSION("wrong_version"),
        UNEXPECTED_PARAMETER("unexpected_parameter"),
        NOT_BASE64URL("not_base64url"),
        NON_CANONICAL("non_canonical"),
        IOS_DISCOVERY_TOKEN("ios_discovery_token"),
        TOO_LARGE("too_large"),
        BAD_SESSION_ID("bad_session_id"),
    }

    sealed class SpikeDecodeResult {
        /** A code we accept. [fingerprint] is the same 8 hex digits the QR carries in `k`. */
        data class Decoded(val sessionId: ByteArray, val fingerprint: String) : SpikeDecodeResult() {
            override fun equals(other: Any?): Boolean =
                other is Decoded && sessionId.contentEquals(other.sessionId) && fingerprint == other.fingerprint

            override fun hashCode(): Int = 31 * sessionId.contentHashCode() + fingerprint.hashCode()
        }

        /** A code we refuse. [detail] is for the screen's log line, never for a shipped string. */
        data class Refused(val reason: CodecRefusal, val detail: String) : SpikeDecodeResult()
    }

    /** `linkup://uwb-spike?v=1&c=<base64url id>&k=<fnv1a32 hex>` — the string the QR holds. */
    fun encode(sessionId: ByteArray): String {
        require(sessionId.size == SESSION_ID_BYTES) {
            "an Android UWB session identifier is $SESSION_ID_BYTES bytes, got ${sessionId.size}"
        }
        return "$SCHEME://$HOST?v=$VERSION&c=${base64UrlEncode(sessionId)}&k=${checksumHex(sessionId)}"
    }

    /** Strict parse of the same string. Every shape rule is a refusal, never a repair. */
    fun decode(raw: String): SpikeDecodeResult {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return SpikeDecodeResult.Refused(CodecRefusal.EMPTY, "no code")
        // MUST-NOT first: a pasted Apple payload is named before anything else can look at it.
        if (looksLikeIosDiscoveryToken(trimmed.toByteArray(Charsets.ISO_8859_1))) {
            return SpikeDecodeResult.Refused(CodecRefusal.IOS_DISCOVERY_TOKEN, "NIDiscoveryToken is not an Android session id")
        }

        val separator = trimmed.indexOf("://")
        if (separator < 0) return SpikeDecodeResult.Refused(CodecRefusal.TRUNCATED, "no scheme separator")
        val scheme = trimmed.substring(0, separator)
        if (scheme != SCHEME) return SpikeDecodeResult.Refused(CodecRefusal.WRONG_SCHEME, scheme)

        val remainder = trimmed.substring(separator + 3)
        val queryStart = remainder.indexOf('?')
        if (queryStart < 0) return SpikeDecodeResult.Refused(CodecRefusal.TRUNCATED, "no query")
        val host = remainder.substring(0, queryStart)
        if (host != HOST) return SpikeDecodeResult.Refused(CodecRefusal.WRONG_HOST, host)

        val parameters = LinkedHashMap<String, String>()
        for (pair in remainder.substring(queryStart + 1).split("&")) {
            if (pair.isEmpty()) return SpikeDecodeResult.Refused(CodecRefusal.TRUNCATED, "dangling query separator")
            val equals = pair.indexOf('=')
            if (equals < 0) return SpikeDecodeResult.Refused(CodecRefusal.TRUNCATED, "query pair without '='")
            val key = pair.substring(0, equals)
            val value = pair.substring(equals + 1)
            if (key !in ALLOWED_PARAMETERS) return SpikeDecodeResult.Refused(CodecRefusal.UNEXPECTED_PARAMETER, key)
            if (parameters.containsKey(key)) return SpikeDecodeResult.Refused(CodecRefusal.TRUNCATED, "duplicate $key")
            parameters[key] = value
        }

        val version = parameters["v"] ?: return SpikeDecodeResult.Refused(CodecRefusal.TRUNCATED, "v missing")
        val payload = parameters["c"] ?: return SpikeDecodeResult.Refused(CodecRefusal.TRUNCATED, "c missing")
        val checksum = parameters["k"] ?: return SpikeDecodeResult.Refused(CodecRefusal.TRUNCATED, "k missing")
        if (version != VERSION.toString()) return SpikeDecodeResult.Refused(CodecRefusal.WRONG_VERSION, version)

        val decoded = base64UrlDecode(payload)
            ?: return SpikeDecodeResult.Refused(CodecRefusal.NOT_BASE64URL, payload.take(24))
        if (base64UrlEncode(decoded) != payload) {
            return SpikeDecodeResult.Refused(CodecRefusal.NON_CANONICAL, payload.take(24))
        }
        if (decoded.isEmpty()) return SpikeDecodeResult.Refused(CodecRefusal.TRUNCATED, "empty c")
        // Named outright, before the checksum and before the size rule.
        if (looksLikeIosDiscoveryToken(decoded)) {
            return SpikeDecodeResult.Refused(CodecRefusal.IOS_DISCOVERY_TOKEN, "${decoded.size} B Apple token")
        }
        if (decoded.size > MAX_CARRIER_BYTES) return SpikeDecodeResult.Refused(CodecRefusal.TOO_LARGE, "${decoded.size} B")

        val expected = checksumHex(decoded)
        if (checksum.lowercase() != expected) {
            return SpikeDecodeResult.Refused(CodecRefusal.TYPO, "expected $expected read ${checksum.lowercase()}")
        }
        if (decoded.size != SESSION_ID_BYTES) {
            return SpikeDecodeResult.Refused(CodecRefusal.BAD_SESSION_ID, "${decoded.size} B, want $SESSION_ID_BYTES")
        }
        return SpikeDecodeResult.Decoded(decoded, expected)
    }

    /** Would this identifier fit the parked `RANGE` frame cap? Reported on screen; never enforced. */
    fun fitsRangeFrame(sessionId: ByteArray): Boolean = sessionId.size <= RANGE_FRAME_CAP_BYTES

    /**
     * FNV-1a 32-bit, lowercase hex. Not a security primitive and never presented as one: it catches a
     * typo, and a QR that scans at all has already carried the whole string.
     */
    fun checksumHex(data: ByteArray): String {
        var hash = 0x811C9DC5.toInt()
        for (byte in data) {
            hash = hash xor (byte.toInt() and 0xFF)
            hash *= 0x01000193
        }
        return String.format("%08x", hash)
    }

    fun base64UrlEncode(data: ByteArray): String =
        Base64.getUrlEncoder().withoutPadding().encodeToString(data)

    /** Strict: canonical input only, so a damaged payload never decodes into *some* bytes. */
    fun base64UrlDecode(text: String): ByteArray? {
        if (text.isEmpty()) return null
        if (text.length % 4 == 1) return null
        for (character in text) {
            val allowed = character in 'A'..'Z' || character in 'a'..'z' ||
                character in '0'..'9' || character == '-' || character == '_'
            if (!allowed) return null
        }
        return try {
            Base64.getUrlDecoder().decode(text)
        } catch (_: IllegalArgumentException) {
            null
        }
    }

    private val ALLOWED_PARAMETERS = setOf("v", "c", "k")

    /**
     * The MUST-NOT detector. An Apple `NIDiscoveryToken` is an `NSKeyedArchiver` archive, so it
     * starts with the `bplist` magic and carries the archived-token marker. An Android session identifier is 16
     * random bytes: it cannot contain either, at either size.
     */
    fun looksLikeIosDiscoveryToken(bytes: ByteArray): Boolean {
        if (bytes.isEmpty()) return false
        if (bytes.size >= 6 && String(bytes, 0, 6, Charsets.ISO_8859_1) == "bplist") return true
        val ascii = String(bytes, Charsets.ISO_8859_1)
        return IOS_MARKERS.any { ascii.contains(it) }
    }

    private val IOS_MARKERS = listOf("NIDiscoveryToken", "discoveryToken", "NSKeyedArchiver")
}
