package org.linkup.app.radar

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.net.wifi.rtt.WifiRttManager
import android.os.Build

/**
 * RADAR-CAPABILITY-GATE (task `7043b388`): the only place that reads the platform, so
 * [RangingCapabilityProbe] stays a pure JVM class.
 *
 * It answers "what can THIS phone range with" once per process and never prompts: no permission
 * dialog, no UWB session, no Wi-Fi scan, and nothing device-identifying is logged or rendered — the
 * Settings text built from this answer is the same on every phone of the same capability class.
 */
internal fun androidRangingCapability(context: Context): RangingCapability {
    val app = context.applicationContext
    val packageManager = app.packageManager
    return RangingCapabilityProbe(
        apiLevel = Build.VERSION.SDK_INT,
        hasSystemFeature = { feature -> packageManager.hasSystemFeature(feature) },
        wifiRttAvailable = { wifiRttAvailable(app) },
        uwbPermission = { uwbPermissionState(app) },
    ).probe()
}

/**
 * `android.hardware.wifi.rtt` can be advertised while the service is missing or switched off, and
 * `getSystemService` returns null on ROMs that never shipped `WifiRttManager`. Only a live service
 * counts as a source (`docs/research/RANGING-SOURCES.md` §3.1).
 */
private fun wifiRttAvailable(context: Context): Boolean {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return false
    val manager = context.getSystemService(Context.WIFI_RTT_RANGING_SERVICE) as? WifiRttManager
        ?: return false
    return runCatching { manager.isAvailable }.getOrDefault(false)
}

/**
 * Reported only when the phone has the UWB radio; the OS dialog itself is raised elsewhere, from an
 * explicit tap (`PrecisionRanging.canRequestPermission`), never from a probe. "Not granted" is
 * [RangingPermission.Unknown] rather than `denied`: nothing here can tell a refusal from a
 * never-asked state, and the contract keeps the two apart.
 */
private fun uwbPermissionState(context: Context): RangingPermission {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) return RangingPermission.Unknown
    val granted = context.checkSelfPermission(Manifest.permission.UWB_RANGING) ==
        PackageManager.PERMISSION_GRANTED
    return if (granted) RangingPermission.Granted else RangingPermission.Unknown
}
