package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.Bytes8

/**
 * PRIV-ANDROID-RINGLOG: the 120-line transport ring that feeds the in-app log panel is a separate
 * surface from logcat, so gating logcat alone left names, the pairing SAS and peer ids readable in a
 * release build. These tests pin the redaction in release and the untouched behaviour in debug.
 */
class TransportLogRedactionTest {

    private fun release(line: String) = ReleaseLogPolicy.redactLine(line, isDebug = false)
    private fun debug(line: String) = ReleaseLogPolicy.redactLine(line, isDebug = true)

    private val longHex = Regex("[0-9a-f]{8,}")

    @Test
    fun debugLeavesTheLineExactlyAsWritten() {
        val line = "RX valid FRIEND_REQ from AliceSecretName (SAS=123456)"
        assertEquals(line, debug(line))
        assertTrue(debug(line).contains("AliceSecretName"))
        assertTrue(debug(line).contains("123456"))
    }

    @Test
    fun releaseDropsThePeerDisplayNameAndTheSas() {
        val out = release("RX valid FRIEND_REQ from AliceSecretName (SAS=123456)")
        assertFalse(out.contains("AliceSecretName"))
        assertFalse(out.contains("123456"))
        assertTrue(out.contains("from <friend>"))
        assertTrue(out.contains("SAS=***"))
        assertTrue(out.contains("FRIEND_REQ"))
    }

    @Test
    fun releaseDropsTheNameFromTheAckAndDeclinePathsToo() {
        val ack = release("RX valid FRIEND_ACK from AliceSecretName (SAS=654321)")
        assertFalse(ack.contains("AliceSecretName"))
        assertFalse(ack.contains("654321"))

        val declined = release("Declined pairing with AliceSecretName")
        assertFalse(declined.contains("AliceSecretName"))
        assertTrue(declined.startsWith("Declined pairing with <friend>"))
    }

    @Test
    fun releaseDropsTheOwnDisplayNameFromTheOnboardingLines() {
        val updated = release("Display name updated: AliceSecretName")
        val onboarding = release("Username onboarding complete: AliceSecretName")
        assertFalse(updated.contains("AliceSecretName"))
        assertFalse(onboarding.contains("AliceSecretName"))
        assertTrue(updated.startsWith("Display name updated: <name>"))
        assertTrue(onboarding.startsWith("Username onboarding complete: <name>"))
    }

    @Test
    fun releaseLeavesNoFullLengthHexIdentifierAnywhere() {
        val line = "RX MSG DELIVERED msg=0123456789abcdef from=89abcdef01234567 hop=1"
        val out = release(line)
        assertFalse("still carries a full id: $out", longHex.containsMatchIn(out))
        // The shape survives, so the panel is still a diagnostic and not an empty list.
        assertTrue(out.contains("RX MSG DELIVERED"))
        assertTrue(out.contains("hop=1"))
    }

    @Test
    fun releaseKeepsShortTokensAndCounters() {
        val line = "BLE transport start: srv=true cli=true running=true"
        assertEquals(line, release(line))
        assertEquals("Active HLL stage set: main", release("Active HLL stage set: main"))
    }

    @Test
    fun releaseAlsoReducesTheServiceInitLineItProduces() {
        val ownId = Bytes8.fromHex("0123456789abcdef")
        val init = ReleaseLogPolicy.formatServiceInitLog(ownId, "AliceSecretName", isDebug = false)
        val out = release(init)
        assertFalse(out.contains(ownId.toHex()))
        assertFalse(out.contains("AliceSecretName"))
        assertFalse(longHex.containsMatchIn(out))
    }
}
