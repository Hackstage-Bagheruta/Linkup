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
 *
 * Privacy shape of both switches: they only allow *outbound* anonymized or already-encrypted blobs
 * (coarse zone level / opaque mailbox ciphertext) and never gate the BLE path. Turning them off
 * leaves LinkUp fully functional offline, which is the shipping default.
 */
object UplinkOptIn {
    const val PREFS_NAME = "linkup_uplink"
    const val KEY_NET_LOCATION = "net_location_enabled"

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
}
