package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.BuildConfig
import org.linkup.app.protocol.Bytes8
import java.io.File
import kotlin.io.path.createTempDirectory

/**
 * AUDIT-5 acceptance, evaluated against the REAL release variant.
 *
 * `Audit5ReleaseLogPrivacyTest` (src/test) verifies the same policy, but it runs in the debug
 * variant and has to pass `isDebug = false` by hand, so a wrong default (for example
 * `emitLogcat(..., isDebug = true)` or `LogV1Logger(... enabled = true)` wired into the service)
 * would still keep it green. This suite runs only as `:app:testReleaseUnitTest`, where
 * `BuildConfig.DEBUG` is false, and never overrides the production defaults.
 */
class Audit5ReleaseVariantLogPrivacyTest {

    @Test
    fun releaseVariantIsNotDebug() {
        assertFalse("testReleaseUnitTest must compile against the release BuildConfig", BuildConfig.DEBUG)
    }

    @Test
    fun serviceInitLogIsRedactedWithProductionDefaults() {
        val ownId = Bytes8.fromHex("0123456789abcdef")
        val line = ReleaseLogPolicy.formatServiceInitLog(ownId, "AliceSecretName")

        assertFalse("full user_id must not appear in release: $line", line.contains(ownId.toHex()))
        assertFalse("display name must not appear in release: $line", line.contains("AliceSecretName"))
        // BUGHUNT-5 P5: the 8-hex short id is still an install-linked value; release carries none.
        assertFalse("short user_id must not appear in release: $line", line.contains(ownId.shortHex()))
        assertEquals("Service initialized", line)
    }

    @Test
    fun transportRingIsOffWithProductionDefaults() {
        // BUGHUNT-5 P5: appendLog() must not populate the in-app ring in release.
        assertFalse("the release transport ring must stay empty", ReleaseLogPolicy.shouldRecordUiLog())
    }

    @Test
    fun logcatSinkStaysSilentWithProductionDefaults() {
        val ownId = Bytes8.fromHex("0123456789abcdef")
        val emitted = mutableListOf<String>()

        // Redacted line produced by the service.
        ReleaseLogPolicy.emitLogcat("LinkUpBle", ReleaseLogPolicy.formatServiceInitLog(ownId, "AliceSecretName")) { _, msg ->
            emitted.add(msg)
        }
        // Worst case: a raw line that still carries a full id and a name must not reach logcat either.
        ReleaseLogPolicy.emitLogcat("LinkUpBle", "Peer identified: AliceSecretName (${ownId.toHex()}) rssi=-55") { _, msg ->
            emitted.add(msg)
        }

        assertTrue("release logcat must stay empty, got $emitted", emitted.isEmpty())
    }

    @Test
    fun logV1StaysOffWhenBuiltTheWayTheServiceBuildsIt() {
        val dir = createTempDirectory("audit5_release_logv1").toFile()
        try {
            val logFile = File(dir, "linkup.jsonl")
            val store = JsonlRingLogStore(logFile)
            // Mirrors LinkUpBleService.init: enabled = BuildConfig.DEBUG.
            val logger = LogV1Logger(
                ownUserId = Bytes8.fromHex("a1a1a1a1a1a1a1a1"),
                store = store,
                enabled = BuildConfig.DEBUG,
            )
            logger.advStart()
            logger.scanStart()
            logger.peerSeen(Bytes8.fromHex("b2b2b2b2b2b2b2b2"), -65)

            assertFalse("release must not write the LogV1 peer log", logFile.exists())
        } finally {
            dir.deleteRecursively()
        }
    }
}
