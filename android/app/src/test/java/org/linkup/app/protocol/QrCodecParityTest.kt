package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * QR-DEVICE-PASS (task 46ddc776): two Android-only QR codec defects that the shared fixture suite
 * still pins as *divergences* (`F-07`, `F-08` in `docs/ops/QR-PAIRING-AUDIT-*.md`). Both are pure —
 * no phone, no BLE, no camera. Each case is the smallest input that shows the defect.
 *
 * F-08 — `linkup://org?v=1&kid=+5` was ACCEPTED and stored `key_id = 5`. SPEC §8.2 says
 * `kid=<key_id decimal>`, so a signed `+5` is not a key id; iOS already refuses it.
 *
 * F-07 — a display name carrying a raw (unescaped) non-BMP scalar was silently rewritten to `?` per
 * UTF-16 code unit, so `n=🎵Rave` became the friend name `??Rave` with `ok`. iOS keeps the scalar.
 * This is silent corruption of a name the user then sees in the friend list and on the SAS prompt.
 */
class QrCodecParityTest {

    private val pk64 = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
    private val v2Tail = "&pk=hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo" +
        "&ik=11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo&t=7VfBmVGeBzGQYP8xECmtfQ"

    // ---------------------------------------------------------------- F-08 (org kid sign)

    @Test
    fun orgKidWithSignIsRefused() {
        val res = QrPayloadCodec.parse("linkup://org?v=1&kid=+5&pk=$pk64&l=Curator")
        assertTrue("kid=+5 must be refused as a non-decimal key_id, got $res", res is QrParseResult.Error)
        assertEquals("Invalid 'kid' (expected decimal 0..255)", (res as QrParseResult.Error).message)
    }

    @Test
    fun orgKidStaysAcceptedWhenItIsDecimal() {
        val ok = QrPayloadCodec.parse("linkup://org?v=1&kid=5&pk=$pk64&l=Curator") as QrParseResult.Ok
        assertEquals(5, (ok.payload as QrPayload.OrgKey).keyId)
    }

    // ---------------------------------------------------------------- F-07 (raw non-BMP name)

    @Test
    fun rawAstralNameSurvivesTheDecoder() {
        // U+1D11E-adjacent case used by the fixtures: U+1F3B5 MUSICAL NOTE, then ASCII.
        val uri = "linkup://pair?v=2&id=a1a1a1a1a1a1a1a1&n=\uD83C\uDFB5Rave$v2Tail"
        val pair = (QrPayloadCodec.parse(uri) as QrParseResult.Ok).payload as QrPayload.FriendPair
        assertEquals("\uD83C\uDFB5Rave", pair.displayName)
    }

    @Test
    fun percentEncodedAstralNameStillSurvives() {
        // The form both encoders actually emit; it must keep working (no regression from the fix).
        val uri = "linkup://pair?v=2&id=a1a1a1a1a1a1a1a1&n=%F0%9F%8E%B5Rave$v2Tail"
        val pair = (QrPayloadCodec.parse(uri) as QrParseResult.Ok).payload as QrPayload.FriendPair
        assertEquals("\uD83C\uDFB5Rave", pair.displayName)
    }

    @Test
    fun encodedNameRoundTripsThroughTheEncoder() {
        val id = Bytes8.fromHex("a1a1a1a1a1a1a1a1")
        val uri = QrPayloadCodec.encodeFriendPairV2(
            id,
            "\uD83C\uDFB5 Rave \u0218",
            ByteArray(32) { 0x11 },
            ByteArray(32) { 0x22 },
            ByteArray(16) { 0x33 },
        )
        val pair = (QrPayloadCodec.parse(uri) as QrParseResult.Ok).payload as QrPayload.FriendPair
        assertEquals("\uD83C\uDFB5 Rave \u0218", pair.displayName)
    }
}
