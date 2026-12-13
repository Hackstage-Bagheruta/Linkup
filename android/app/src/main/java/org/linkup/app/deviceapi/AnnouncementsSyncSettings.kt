package org.linkup.app.deviceapi

import android.content.Context
import org.linkup.app.uplink.UplinkConfig
import org.linkup.app.uplink.UplinkOptIn

/**
 * ANNOUNCE-SYNC-ANDROID: the consent gate for `GET /device/v1/announcements` (§5.3), kept separate from
 * [ReportSyncSettings].
 *
 * This is the port of iOS `AnnouncementsSyncSettings` (the "ON unless the user turned the organizer
 * announcements fetch off" rule) and it exists because of a concrete field failure: on Android the
 * announcement fetch used to ride on "Share my reports with organizers" ([ReportSyncSettings]), which is
 * **OFF by default**. A fresh install therefore polled nothing and the Announcements screen stayed empty
 * forever — not a broken verifier, a poll that never started. The two directions are not the same consent:
 *
 *  - *receiving* an announcement is a read-only GET of rows that are already signed BCAST frames, and every
 *    row is refused unless the organizer key verifies it ([org.linkup.app.protocol.OrgKeyStore]);
 *  - *sharing reports* uploads the issue the user filed, with this phone's own fix.
 *
 * Liking one does not imply consenting to the other, so they are two switches, and only the sharing one is
 * off by default. Like every other cloud path, a build with no usable HTTPS origin offers neither.
 */
object AnnouncementsSyncSettings {

    /**
     * Cadence of the announcement fetch, in seconds — the same 60 s as iOS `fetchIntervalSec`.
     *
     * The desk emits announcements at human pace and the server answers its newest rows, so a minute is
     * both the iOS value and the interval the report/active feed already uses
     * (`LinkUpBleService.REPORT_PULL_INTERVAL_SEC`), which keeps one shared pull clock instead of two.
     */
    const val FETCH_INTERVAL_SEC: Long = 60L

    /**
     * The pure decision, spelled exactly like iOS `AnnouncementsSyncSettings.isEnabled(fetchOnline:isConfigured:)`:
     * the user's switch **and** a build with an organizer host. Either missing → no request at all.
     */
    fun isEnabled(fetchEnabled: Boolean, isConfigured: Boolean): Boolean = fetchEnabled && isConfigured

    /** The stored switch, with the build gate applied. */
    fun isEnabled(context: Context): Boolean =
        isEnabled(
            fetchEnabled = UplinkOptIn.isAnnouncementsFetchEnabled(context),
            isConfigured = UplinkConfig.isConfigured,
        )

    /** True when the switch should be shown at all: a build with no backend has nothing to offer. */
    val isOffered: Boolean get() = UplinkConfig.isConfigured
}
