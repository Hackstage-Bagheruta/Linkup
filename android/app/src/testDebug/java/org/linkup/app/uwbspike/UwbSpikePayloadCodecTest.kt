package org.linkup.app.uwbspike

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * UWB-SPIKE-ANDROID (task `e05cecdc`), deliverable 4: the payload codec.
 *
 * Every case here is a refusal the field rig depends on. The one that matters most is
 * [iosDiscoveryTokenPayloadIsRefusedByName]: an Apple `NIDiscoveryToken` **satisfies our checksum**
 * (same FNV-1a over the same bytes), so if the codec leaned on `k` alone a cross-platform pair would
 * silently open a session that `docs/ops/UWB-FIELD-TEST.md` §2 forbids.
 */
class UwbSpikePayloadCodecTest {

    private fun sessionId(): ByteArray {
        val bytes = ByteArray(UwbSpikePayloadCodec.SESSION_ID_BYTES)
        for (index in bytes.indices) bytes[index] = (index * 17 + 3).toByte()
        return bytes
    }

    /** Builds a URI around arbitrary bytes, with a *correct* checksum, to test the shape rules. */
    private fun uriFor(bytes: ByteArray, version: String = "1"): String =
        "linkup://uwb-spike?v=$version&c=${UwbSpikePayloadCodec.base64UrlEncode(bytes)}" +
            "&k=${UwbSpikePayloadCodec.checksumHex(bytes)}"

    @Test
    fun encodesTheSharedIosShapeAndRoundTrips() {
        val id = sessionId()
        val uri = UwbSpikePayloadCodec.encode(id)

        assertTrue("must keep the shared shape: $uri", uri.startsWith("linkup://uwb-spike?v=1&c="))
        assertTrue("must carry the checksum in k: $uri", uri.contains("&k="))
        val payload = uri.substringAfter("c=").substringBefore("&k=")
        assertFalse("base64url must be unpadded: $payload", payload.contains("="))

        when (val decoded = UwbSpikePayloadCodec.decode(uri)) {
            is UwbSpikePayloadCodec.SpikeDecodeResult.Decoded -> {
                assertTrue("byte-for-byte round trip", decoded.sessionId.contentEquals(id))
                assertEquals(UwbSpikePayloadCodec.checksumHex(id), decoded.fingerprint)
            }

            is UwbSpikePayloadCodec.SpikeDecodeResult.Refused ->
                throw AssertionError("own code refused: ${decoded.reason.wire} ${decoded.detail}")
        }
    }

    @Test
    fun typoIsRefusedByName() {
        val uri = UwbSpikePayloadCodec.encode(sessionId())
        // One character of the checksum mistyped: exactly what a paste or a dictation produces.
        val typo = uri.dropLast(1) + if (uri.last() == 'a') "b" else "a"

        val refused = UwbSpikePayloadCodec.decode(typo)
        assertTrue("expected a refusal, got $refused", refused is UwbSpikePayloadCodec.SpikeDecodeResult.Refused)
        assertEquals(
            UwbSpikePayloadCodec.CodecRefusal.TYPO,
            (refused as UwbSpikePayloadCodec.SpikeDecodeResult.Refused).reason,
        )
    }

    @Test
    fun truncatedCodeIsRefusedByName() {
        val uri = UwbSpikePayloadCodec.encode(sessionId())
        val cases = mapOf(
            "cut before the checksum" to uri.substringBefore("&k="),
            "no query at all" to "linkup://uwb-spike",
            "no scheme separator" to "linkup:uwb-spike?v=1&c=x&k=y",
            "dangling query separator" to "$uri&",
        )

        for ((label, broken) in cases) {
            val refused = UwbSpikePayloadCodec.decode(broken)
            assertTrue("$label must be refused, got $refused", refused is UwbSpikePayloadCodec.SpikeDecodeResult.Refused)
            assertEquals(
                "$label must be reported as truncation",
                UwbSpikePayloadCodec.CodecRefusal.TRUNCATED,
                (refused as UwbSpikePayloadCodec.SpikeDecodeResult.Refused).reason,
            )
        }
    }

    @Test
    fun wrongSchemeIsRefusedByName() {
        val uri = UwbSpikePayloadCodec.encode(sessionId()).replaceFirst("linkup://", "https://")
        assertEquals(UwbSpikePayloadCodec.CodecRefusal.WRONG_SCHEME, refusalOf(uri))
    }

    @Test
    fun wrongHostIsRefusedByName() {
        // The shipped pairing host: a spike code must never be read as a pairing code.
        val uri = UwbSpikePayloadCodec.encode(sessionId()).replaceFirst("uwb-spike", "pair")
        assertEquals(UwbSpikePayloadCodec.CodecRefusal.WRONG_HOST, refusalOf(uri))
    }

    @Test
    fun wrongVersionIsRefusedByName() {
        val uri = UwbSpikePayloadCodec.encode(sessionId()).replaceFirst("v=1", "v=2")
        assertEquals(UwbSpikePayloadCodec.CodecRefusal.WRONG_VERSION, refusalOf(uri))
    }

    @Test
    fun iosDiscoveryTokenPayloadIsRefusedByName() {
        // A faithful stand-in for an NSKeyedArchiver-archived NIDiscoveryToken: the bplist magic and
        // the class name, with a checksum that is *correct* for those bytes.
        val appleToken = "bplist00NIDiscoveryToken".toByteArray(Charsets.ISO_8859_1) +
            ByteArray(96) { (it * 7).toByte() }
        val uri = uriFor(appleToken)

        val refused = UwbSpikePayloadCodec.decode(uri)
        assertTrue("expected a refusal, got $refused", refused is UwbSpikePayloadCodec.SpikeDecodeResult.Refused)
        assertEquals(
            "an Apple token must be named, not merely mistyped or mis-sized",
            UwbSpikePayloadCodec.CodecRefusal.IOS_DISCOVERY_TOKEN,
            (refused as UwbSpikePayloadCodec.SpikeDecodeResult.Refused).reason,
        )
    }

    @Test
    fun iosMarkerInTheRawTextIsRefusedBeforeAnyParsing() {
        val uri = UwbSpikePayloadCodec.encode(sessionId()) + "&NIDiscoveryToken"
        assertEquals(UwbSpikePayloadCodec.CodecRefusal.IOS_DISCOVERY_TOKEN, refusalOf(uri))
    }

    @Test
    fun unexpectedParameterIsRefusedByName() {
        val uri = UwbSpikePayloadCodec.encode(sessionId()) + "&d=8"
        assertEquals(UwbSpikePayloadCodec.CodecRefusal.UNEXPECTED_PARAMETER, refusalOf(uri))
    }

    @Test
    fun nonBase64UrlAndNonCanonicalPayloadsAreRefusedByName() {
        val id = sessionId()
        val checksum = UwbSpikePayloadCodec.checksumHex(id)
        val badAlphabet = uriFor(id).replaceFirst("c=${UwbSpikePayloadCodec.base64UrlEncode(id)}", "c=!!!not base64!!!")
        assertEquals(UwbSpikePayloadCodec.CodecRefusal.NOT_BASE64URL, refusalOf(badAlphabet))

        // A payload whose last character carries information in bits the 16 bytes never use: it
        // decodes to the same identifier but re-encodes to a different string, so it is not canonical.
        val alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
        val canonical = UwbSpikePayloadCodec.base64UrlEncode(id)
        val lastIndex = alphabet.indexOf(canonical.last())
        val mutated = canonical.dropLast(1) + alphabet[lastIndex xor 1]
        assertTrue("the mutation must keep the same bytes", mutated != canonical)
        val nonCanonical = "linkup://uwb-spike?v=1&c=$mutated&k=$checksum"
        assertEquals(UwbSpikePayloadCodec.CodecRefusal.NON_CANONICAL, refusalOf(nonCanonical))
    }

    @Test
    fun cleanPayloadThatIsNotSixteenBytesIsRefusedByName() {
        val eightBytes = ByteArray(8) { (it + 1).toByte() }
        assertEquals(UwbSpikePayloadCodec.CodecRefusal.BAD_SESSION_ID, refusalOf(uriFor(eightBytes)))
    }

    @Test
    fun literalIosSampleTokenFromAppleIsUnreachable() {
        // The exact token bytes shape Apple's sample produces: archived, hundreds of bytes, and it
        // is far beyond the 16-byte Android identifier, so every gate downstream is unreachable.
        val archived = "bplist00".toByteArray(Charsets.ISO_8859_1) +
            ByteArray(300) { ((it % 26) + 'a'.code).toByte() }
        assertTrue(UwbSpikePayloadCodec.looksLikeIosDiscoveryToken(archived))
        assertFalse(
            "a real Android session id must never trip the Apple detector",
            UwbSpikePayloadCodec.looksLikeIosDiscoveryToken(sessionId()),
        )
        assertEquals(UwbSpikePayloadCodec.CodecRefusal.IOS_DISCOVERY_TOKEN, refusalOf(uriFor(archived)))
    }

    private fun refusalOf(code: String): UwbSpikePayloadCodec.CodecRefusal {
        val result = UwbSpikePayloadCodec.decode(code)
        assertTrue("expected a refusal for '$code', got $result", result is UwbSpikePayloadCodec.SpikeDecodeResult.Refused)
        return (result as UwbSpikePayloadCodec.SpikeDecodeResult.Refused).reason
    }
}
