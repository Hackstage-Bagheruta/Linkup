package org.linkup.app.ble

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build

/**
 * Runtime permission helper for Airplane-Mode BLE across Android 8..15 (API 26..35).
 * Decouples optional POST_NOTIFICATIONS from required BLE permissions so denying
 * notifications never loops or blocks BLE transport startup (task 8d8abc0c).
 */
object BlePermissions {
    /**
     * Strictly required permissions to advertise, scan, and connect over BLE.
     *
     * P1 `11a6cd45` (audit §4.1.2 + §1.2): on API 31+ the BLE transport needs **no** Location permission —
     * the `BLUETOOTH_*` runtime grants cover scan/advertise/connect and `hasAllBlePermissions()` already
     * reflects that. Asking for `ACCESS_FINE_LOCATION` here was both over-scoped and broken: Android 12+
     * silently ignores a runtime request for FINE that is not accompanied by COARSE, so the request turned
     * into an instant denial. On API 26-30 Location *is* the OS gate for scan results, and it must be
     * requested together with COARSE (`LocationPermissionCompat.MAP_LOCATION_PERMISSIONS`).
     */
    fun requiredBlePermissions(sdkInt: Int = Build.VERSION.SDK_INT): Array<String> {
        return if (sdkInt >= Build.VERSION_CODES.S) {
            arrayOf(
                Manifest.permission.BLUETOOTH_SCAN,
                Manifest.permission.BLUETOOTH_ADVERTISE,
                Manifest.permission.BLUETOOTH_CONNECT,
            )
        } else {
            LocationPermissionCompat.MAP_LOCATION_PERMISSIONS
        }
    }

    /** Full recommended permission set including optional POST_NOTIFICATIONS on API 33+. */
    fun requiredPermissions(sdkInt: Int = Build.VERSION.SDK_INT): Array<String> {
        val list = requiredBlePermissions(sdkInt).toMutableList()
        if (sdkInt >= Build.VERSION_CODES.TIRAMISU) {
            list.add(Manifest.permission.POST_NOTIFICATIONS)
        }
        return list.toTypedArray()
    }

    fun missingBlePermissions(context: Context): List<String> =
        requiredBlePermissions().filter {
            context.checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED
        }

    fun missingPermissions(context: Context, includeOptionalNotifications: Boolean = true): List<String> {
        val perms = if (includeOptionalNotifications) requiredPermissions() else requiredBlePermissions()
        return perms.filter {
            context.checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED
        }
    }

    fun hasAllBlePermissions(context: Context): Boolean {
        val blePerms = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            listOf(
                Manifest.permission.BLUETOOTH_SCAN,
                Manifest.permission.BLUETOOTH_ADVERTISE,
                Manifest.permission.BLUETOOTH_CONNECT,
            )
        } else {
            listOf(Manifest.permission.ACCESS_FINE_LOCATION)
        }
        return blePerms.all {
            context.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED
        }
    }

    fun hasConnect(context: Context): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            context.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) == PackageManager.PERMISSION_GRANTED

    fun hasScan(context: Context): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            context.checkSelfPermission(Manifest.permission.BLUETOOTH_SCAN) == PackageManager.PERMISSION_GRANTED
        } else {
            context.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED
        }

    fun hasAdvertise(context: Context): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            context.checkSelfPermission(Manifest.permission.BLUETOOTH_ADVERTISE) == PackageManager.PERMISSION_GRANTED

    fun hasCamera(context: Context): Boolean =
        context.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED
}
