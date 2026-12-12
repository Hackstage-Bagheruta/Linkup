package org.linkup.app.ble

import android.content.pm.ServiceInfo
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * RADAR-3 §3.1 / review #5450: the location FGS type may ONLY be requested while the UI is in
 * the foreground AND sharing is ON AND FINE_LOCATION is granted. A START_STICKY restart in the
 * background must stay connectedDevice-only, otherwise Android 14 throws SecurityException.
 */
class ForegroundServiceTypeTest {
    private val connected = ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
    private val location = ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION

    @Test
    fun locationOnlyWhenSharingFineAndForeground() {
        assertEquals(
            connected or location,
            LinkUpBleService.resolveForegroundServiceTypes(
                sharingEnabled = true,
                fineLocationGranted = true,
                appForeground = true,
            ),
        )
    }

    @Test
    fun backgroundRestartNeverRequestsLocation() {
        assertEquals(
            connected,
            LinkUpBleService.resolveForegroundServiceTypes(
                sharingEnabled = true,
                fineLocationGranted = true,
                appForeground = false,
            ),
        )
    }

    @Test
    fun noFinePermissionOrSharingOffStaysConnectedDevice() {
        assertEquals(
            connected,
            LinkUpBleService.resolveForegroundServiceTypes(
                sharingEnabled = true,
                fineLocationGranted = false,
                appForeground = true,
            ),
        )
        assertEquals(
            connected,
            LinkUpBleService.resolveForegroundServiceTypes(
                sharingEnabled = false,
                fineLocationGranted = true,
                appForeground = true,
            ),
        )
    }
}
