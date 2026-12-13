package org.linkup.app.uplink

import android.content.Context
import android.content.SharedPreferences

/**
 * UPLINK-ANDROID: the two cloud opt-ins, both **OFF by default** and both user-controlled in
 * Settings (they are transport switches, not feature switches — BLE never needs them).
 *
 * - [isCrowdSharingEnabled] — "Share crowd data" (HEAT-3 `POST /crowd` + `GET /heatmap`). Keeps the
 *   historical storage (`heatmap` / `share_crowd`) so an existing install keeps its choice; nothing
 *   in this change widens what that switch uploads.
 * - [isNetLocationEnabled] — "Friend location over internet" (RADAR-3 §NET blind mailbox PUT/GET).
 *   New in this change: the transport used to be hard-disabled in the build (`netLocEnabled = false`),
 *   so there was no consent to store.
 * - [isReportSyncEnabled] — "Share my reports with organizers" (LOW-6 §6 `POST /device/v1/frames` +
 *   `GET /device/v1/reports/active`). Separate from the crowd switch on purpose: it uploads the report
 *   the user just filed (category + this phone's GPS fix + the anonymous report key) and nothing else.
 *   Also OFF by default, and turning it off never deletes a queued report.
 *
 * Privacy shape of both switches: they only allow *outbound* anonymized or already-encrypted blobs
 * (coarse zone level / opaque mailbox ciphertext) and never gate the BLE path. Turning them off
 * leaves LinkUp fully functional offline, which is the shipping default.
 */
object UplinkOptIn {
    const val PREFS_NAME = "linkup_uplink"
    const val KEY_NET_LOCATION = "net_location_enabled"
    const val KEY_REPORT_SYNC = "report_sync_enabled"

    /**
     * ANNOUNCE-SYNC-ANDROID: "Organizer announcements online". **ON by default**, unlike the three
     * switches above, because it is the one that governs *receiving* — it uploads nothing.
     *
     * iOS draws the same line (`AnnouncementsSyncSettings`, "ON unless the user turned the organizer
     * announcements fetch off"): the desk's announcements are a read-only `GET`, the rows are signed
     * frames that are refused unless the organizer key verifies them, and a phone that cannot read them
     * misses the announcement it walked into range for. Until this key existed the Android fetch rode on
     * [KEY_REPORT_SYNC] ("Share my reports with organizers", OFF by default), so a fresh install polled
     * nothing and never showed a single announcement — the whole feed was dead on a default build.
     */
    const val KEY_ANNOUNCEMENTS_FETCH = "announcements_fetch_enabled"

    /** HEAT-3 prefs file/keys, unchanged from before this change (no migration needed). */
    private const val HEAT_PREFS_NAME = "heatmap"
    private const val KEY_CROWD_SHARING = "share_crowd"

    private fun prefs(context: Context): SharedPreferences =
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    private fun heatPrefs(context: Context): SharedPreferences =
        context.getSharedPreferences(HEAT_PREFS_NAME, Context.MODE_PRIVATE)

    /** The user's stored choice. The build gate ([UplinkConfig.isConfigured]) is applied by the caller. */
    fun isCrowdSharingEnabled(context: Context): Boolean =
        heatPrefs(context).getBoolean(KEY_CROWD_SHARING, false)

    fun setCrowdSharingEnabled(context: Context, enabled: Boolean) {
        heatPrefs(context).edit().putBoolean(KEY_CROWD_SHARING, enabled).apply()
    }

    fun isNetLocationEnabled(context: Context): Boolean =
        prefs(context).getBoolean(KEY_NET_LOCATION, false)

    fun setNetLocationEnabled(context: Context, enabled: Boolean) {
        prefs(context).edit().putBoolean(KEY_NET_LOCATION, enabled).apply()
    }

    /**
     * DEVICE-API (LOW-6 §6): "Share my reports with organizers". OFF by default, like the other two.
     *
     * This is the only switch that lets a report the user filed reach the organizer desk. It gates both
     * directions (posting this phone's frames and reading the active feed), and the build gate
     * ([UplinkConfig.isConfigured]) is applied by the caller — see `ReportSyncSettings.isEnabled`.
     */
    fun isReportSyncEnabled(context: Context): Boolean =
        prefs(context).getBoolean(KEY_REPORT_SYNC, false)

    fun setReportSyncEnabled(context: Context, enabled: Boolean) {
        prefs(context).edit().putBoolean(KEY_REPORT_SYNC, enabled).apply()
    }

    /**
     * ANNOUNCE-SYNC-ANDROID: the stored choice for "Organizer announcements online" — **true** unless the
     * user turned it off. The build gate ([UplinkConfig.isConfigured]) is applied by the caller; see
     * [org.linkup.app.deviceapi.AnnouncementsSyncSettings.isEnabled].
     */
    fun isAnnouncementsFetchEnabled(context: Context): Boolean =
        prefs(context).getBoolean(KEY_ANNOUNCEMENTS_FETCH, true)

    fun setAnnouncementsFetchEnabled(context: Context, enabled: Boolean) {
        prefs(context).edit().putBoolean(KEY_ANNOUNCEMENTS_FETCH, enabled).apply()
    }
}
