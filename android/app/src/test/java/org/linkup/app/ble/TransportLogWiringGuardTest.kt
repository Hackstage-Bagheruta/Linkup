package org.linkup.app.ble

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * PRIV-ANDROID-RINGLOG wiring guard.
 *
 * `TransportLogRedactionTest` proves the policy itself; it cannot prove the policy is *used*, and a
 * unit test that calls the function directly stays green even if `appendLog()` stops calling it. That
 * is exactly the "test that cannot fail" class this task exists to close, so the call site is pinned
 * here by reading the source, the same way `DesignTokenSourceGuardTest` and
 * `ScanRecoveryTriggerWiringTest` do it.
 */
class TransportLogWiringGuardTest {

    private fun serviceSource(): String {
        var dir = File(System.getProperty("user.dir") ?: ".").absoluteFile
        while (dir.parentFile != null && !File(dir, "src/main/assets/org_keys.json").exists()) {
            dir = dir.parentFile
        }
        val file = File(dir, "src/main/java/org/linkup/app/ble/LinkUpBleService.kt")
        assertTrue("cannot find ${file.path}", file.exists())
        return file.readText()
    }

    @Test
    fun appendLogRunsEveryRingLineThroughTheRedactor() {
        val src = serviceSource()
        val body = src.substringAfter("internal fun appendLog(line: String) {", "")
            .substringBefore("\n    }")
        assertTrue("appendLog has no body", body.isNotBlank())
        assertTrue(
            "appendLog must redact before it stores the line: $body",
            body.contains("ReleaseLogPolicy.redactLine(line)"),
        )
        assertFalse(
            "appendLog must not store the raw line: $body",
            body.contains("transportLogs.addLast(\"[\$ts] \$line\")"),
        )
    }

    @Test
    fun theRedactorRefusesToLeakTheKnownNameAndSasShapes() {
        val src = serviceSource()
        val policy = src.substringAfter("internal object ReleaseLogPolicy {", "")
        assertTrue("SAS redaction rule is missing", policy.contains("SAS=\\\\d+"))
        assertTrue("long-hex masking rule is missing", policy.contains("[0-9a-f]{8,}"))
        assertTrue("display-name rules are missing", policy.contains("Display name updated"))
    }
}
