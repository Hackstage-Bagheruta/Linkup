package org.linkup.app.ble

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.Bytes8
import java.io.File
import kotlin.io.path.createTempDirectory

class Audit5ReleaseLogPrivacyTest {

    @Test
    fun releaseModeSuppressesLogcatAndRedactsUserIdAndDisplayName() {
        val ownId = Bytes8.fromHex("0123456789abcdef")
        val line = ReleaseLogPolicy.formatServiceInitLog(
            ownUserId = ownId,
            displayName = "AliceSecretName",
            isDebug = false,
        )
        assertFalse(line.contains(ownId.toHex()))
        assertFalse(line.contains("AliceSecretName"))
        // BUGHUNT-5 P5: the release line must not carry any id, not even the 8-hex short form.
        assertFalse(line.contains(ownId.shortHex()))

        val emitted = mutableListOf<String>()
        ReleaseLogPolicy.emitLogcat("LinkUpBle", line, isDebug = false) { _, msg -> emitted.add(msg) }
        assertTrue(emitted.isEmpty())

        ReleaseLogPolicy.emitLogcat("LinkUpBle", line, isDebug = true) { _, msg -> emitted.add(msg) }
        assertTrue(emitted.size == 1)
    }

    @Test
    fun releaseModeDoesNotRecordTheInAppTransportRing() {
        // BUGHUNT-5 P5: appendLog() gates the transportLogs ring on this. Debug records; release
        // records nothing, so display names and the pairing SAS never reach the in-app log.
        assertTrue(ReleaseLogPolicy.shouldRecordUiLog(isDebug = true))
        assertFalse(ReleaseLogPolicy.shouldRecordUiLog(isDebug = false))
    }

    @Test
    fun logV1LoggerDisabledInReleaseWritesNothingToDisk() {
        val dir = createTempDirectory("audit5_logv1").toFile()
        try {
            val logFile = File(dir, "linkup.jsonl")
            val store = JsonlRingLogStore(logFile)
            val ownId = Bytes8.fromHex("a1a1a1a1a1a1a1a1")
            val peerId = Bytes8.fromHex("b2b2b2b2b2b2b2b2")

            val releaseLogger = LogV1Logger(ownUserId = ownId, store = store, enabled = false)
            releaseLogger.advStart()
            releaseLogger.peerSeen(peerId, -65)
            assertFalse(logFile.exists())

            val debugLogger = LogV1Logger(ownUserId = ownId, store = store, enabled = true)
            debugLogger.peerSeen(peerId, -65)
            assertTrue(logFile.exists())
            assertTrue(logFile.length() > 0L)
        } finally {
            dir.deleteRecursively()
        }
    }
}
