package org.linkup.app.ble

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * ANNOUNCE-SYNC-ANDROID wiring guard: the announcement poll is *started*, and started on its own consent.
 *
 * The failure this exists to prevent is not a wrong verdict — it is a fetch nobody calls. `GET
 * /device/v1/announcements` was implemented, verified and rendered, and still never ran on a default
 * install, because the only caller sat behind "Share my reports with organizers" (OFF by default) and
 * behind a tick that only runs while the BLE transport is up. [AnnouncementsSyncSettingsTest] proves the
 * gate's decision; this proves the decision is consulted at the call sites, the same way
 * `TransportLogWiringGuardTest` and `ScanRecoveryTriggerWiringTest` pin theirs.
 */
class AnnouncementsSyncWiringTest {

    private fun serviceSource(): String {
        var dir = File(System.getProperty("user.dir") ?: ".").absoluteFile
        while (dir.parentFile != null && !File(dir, "src/main/assets/org_keys.json").exists()) {
            dir = dir.parentFile
        }
        val file = File(dir, "src/main/java/org/linkup/app/ble/LinkUpBleService.kt")
        assertTrue("cannot find ${file.path}", file.exists())
        return file.readText()
    }

    /** The body of `scheduleDeviceSync`, i.e. the function that decides whether a pass happens at all. */
    private fun syncBody(src: String): String {
        val start = src.indexOf("private fun scheduleDeviceSync(")
        assertTrue("scheduleDeviceSync is gone: the sync pass has no single entry point", start >= 0)
        return src.substring(start).substringBefore("\n    /**\n     * ANNOUNCE-SYNC-ANDROID: one `GET")
    }

    @Test
    fun theSyncPassGatesAnnouncementsOnTheirOwnConsentNotTheReportSwitch() {
        val body = syncBody(serviceSource())
        assertTrue(
            "the pass must consult the announcements switch: $body",
            body.contains("AnnouncementsSyncSettings.isEnabled(this)"),
        )
        assertTrue(
            "and it must not be a second mandatory condition on the report switch: $body",
            body.contains("reportsEnabled") && body.contains("announcementsEnabled"),
        )
        assertFalse(
            "the early return must not require BOTH switches — that is the reported bug: $body",
            body.contains("if (!reportsEnabled) return"),
        )
        assertTrue(
            "one or the other is enough to run a pass: $body",
            body.contains("if (!reportsEnabled && !announcementsEnabled) return"),
        )
    }

    @Test
    fun theAnnouncementFetchIsInsideTheAnnouncementsBranchOnly() {
        val body = syncBody(serviceSource())
        assertTrue(
            "the feed pull must exist in the pass: $body",
            body.contains("pullAnnouncementsOnce("),
        )
        val announcementsBranch = body.substringAfter("if (announcementsEnabled)", "")
        assertTrue("no announcements branch", announcementsBranch.isNotBlank())
        val reportsBranch = body.substringAfter("if (reportsEnabled)", "")
        assertFalse(
            "the announcement feed must not be pulled unconditionally (that would ignore the user's switch)",
            body.substringBefore("if (reportsEnabled)").contains("pullAnnouncementsOnce("),
        )
        assertTrue(
            "the org-key refresh still runs before either feed, for both",
            body.indexOf("refreshOrgKeysOnce()") in 0 until body.indexOf("pullAnnouncementsOnce(") + 1,
        )
        assertTrue("reports branch present", reportsBranch.contains("pullActive("))
    }

    @Test
    fun theOrgKeyRoundStaysAheadOfTheAnnouncementRowsItHasToVerify() {
        val src = serviceSource()
        val body = syncBody(src)
        val keyAt = body.indexOf("refreshOrgKeysOnce()")
        val announceAt = body.indexOf("if (announcementsEnabled)")
        assertTrue("no key refresh in the pass", keyAt >= 0)
        assertTrue("no announcements branch in the pass", announceAt >= 0)
        assertTrue(
            "the desk's public key must be fetched BEFORE the rows that need it, or every row is unknown_key",
            keyAt < announceAt,
        )
    }

    @Test
    fun comingBackToTheAppForcesAFetchWithoutNeedingBluetooth() {
        val src = serviceSource()
        val start = src.indexOf("fun setAppForeground(inForeground: Boolean) {")
        assertTrue("setAppForeground is gone", start >= 0)
        val body = src.substring(start).substringBefore("\n    }")
        assertTrue(
            "resume must trigger the sync pass; the 2 s tick only runs while the BLE transport is up: $body",
            body.contains("if (inForeground) scheduleDeviceSync(force = true)"),
        )
    }

    @Test
    fun theAnnouncementRowsGoThroughTheOneReceivePath() {
        val src = serviceSource()
        val start = src.indexOf("private fun pullAnnouncementsOnce(")
        assertTrue("pullAnnouncementsOnce is gone", start >= 0)
        val body = src.substring(start).substringBefore("\n    }\n\n    /**")
        assertTrue(
            "every row must be fed to handleIncomingFrame (decode + verify + dedupe + waitlist), not rendered: $body",
            body.contains("handleIncomingFrame(HTTP_ANNOUNCEMENT_SOURCE, raw)"),
        )
        assertFalse(
            "the desk's unsigned row text must never be rendered (§5.3): $body",
            body.contains(".title") || body.contains(".body"),
        )
    }
}
