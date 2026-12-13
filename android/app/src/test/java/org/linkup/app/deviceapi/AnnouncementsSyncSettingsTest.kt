package org.linkup.app.deviceapi

import android.content.Context
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.linkup.app.uplink.UplinkConfig
import org.linkup.app.uplink.UplinkOptIn
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment

/**
 * ANNOUNCE-SYNC-ANDROID: the announcement fetch has its OWN consent, and it is ON by default.
 *
 * The bug this pins is not in any verifier — it is that the poll never ran. `GET /device/v1/announcements`
 * used to be gated on [ReportSyncSettings] ("Share my reports with organizers"), which
 * [UplinkOptIn.isReportSyncEnabled] answers `false` for on a fresh install, so a default build fetched
 * nothing and the Announcements screen could only ever say "no announcements". With the old gating the
 * first case below fails: the store says "do not fetch", which is the whole field failure.
 */
@RunWith(RobolectricTestRunner::class)
class AnnouncementsSyncSettingsTest {

    private fun freshContext(): Context = RuntimeEnvironment.getApplication()

    @Test
    fun aFreshInstallFetchesAnnouncementsEvenThoughItSharesNoReports() {
        val context = freshContext()
        // Exactly what a never-touched install looks like: both pref files empty.
        assertTrue(
            "the announcements switch must default ON — otherwise the feed is dead on a default build",
            UplinkOptIn.isAnnouncementsFetchEnabled(context),
        )
        assertFalse(
            "sharing reports must stay OFF by default (it uploads what the user filed)",
            UplinkOptIn.isReportSyncEnabled(context),
        )
        assertTrue(
            "and the shipping build carries the desk origin, so the gate is open",
            UplinkConfig.isConfigured,
        )
        assertTrue(
            "=> a fresh install polls the announcement feed",
            AnnouncementsSyncSettings.isEnabled(context),
        )
    }

    @Test
    fun theTwoSwitchesAreIndependent() {
        val context = freshContext()
        // Consent to share reports must not be required to receive announcements...
        UplinkOptIn.setReportSyncEnabled(context, false)
        assertTrue(AnnouncementsSyncSettings.isEnabled(context))
        // ...and it must not silently turn the fetch on either: the user can turn announcements off.
        UplinkOptIn.setAnnouncementsFetchEnabled(context, false)
        assertFalse(AnnouncementsSyncSettings.isEnabled(context))
        UplinkOptIn.setReportSyncEnabled(context, true)
        assertFalse("sharing reports does not re-enable the announcement fetch", AnnouncementsSyncSettings.isEnabled(context))
        // Turning it back on restores the fetch without touching the report switch.
        UplinkOptIn.setAnnouncementsFetchEnabled(context, true)
        assertTrue(AnnouncementsSyncSettings.isEnabled(context))
    }

    @Test
    fun theSwitchIsSeparateFromTheReportSwitchInStorage() {
        val context = freshContext()
        UplinkOptIn.setAnnouncementsFetchEnabled(context, false)
        assertFalse(UplinkOptIn.isAnnouncementsFetchEnabled(context))
        assertFalse(
            "flipping announcements must not flip report sharing",
            UplinkOptIn.isReportSyncEnabled(context),
        )
        UplinkOptIn.setReportSyncEnabled(context, true)
        assertTrue(UplinkOptIn.isReportSyncEnabled(context))
        assertFalse(UplinkOptIn.isAnnouncementsFetchEnabled(context))
    }

    @Test
    fun thePureDecisionMatchesTheStoredOne() {
        // The decision is the iOS one: the user's switch AND a build with an organizer host.
        assertTrue(AnnouncementsSyncSettings.isEnabled(fetchEnabled = true, isConfigured = true))
        assertFalse(AnnouncementsSyncSettings.isEnabled(fetchEnabled = false, isConfigured = true))
        assertFalse(AnnouncementsSyncSettings.isEnabled(fetchEnabled = true, isConfigured = false))
        assertFalse(AnnouncementsSyncSettings.isEnabled(fetchEnabled = false, isConfigured = false))
    }

    @Test
    fun theCadenceIsTheSameMinuteIosUses() {
        // iOS `AnnouncementsSyncSettings.fetchIntervalSec`; the service reuses one shared pull clock.
        assertTrue(AnnouncementsSyncSettings.FETCH_INTERVAL_SEC == 60L)
    }
}
