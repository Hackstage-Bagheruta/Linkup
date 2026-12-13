package org.linkup.app

import android.app.Application
import org.linkup.app.protocol.ReportConstants

/**
 * Process-level initializer so multi-venue report bounds (`assets/map/venues.json`) are loaded
 * before any Activity, MapView, or BLE service runs — including Limited Mode / BT-denied launches.
 */
class LinkUpApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        ReportConstants.ensureLoaded(this)
    }
}
