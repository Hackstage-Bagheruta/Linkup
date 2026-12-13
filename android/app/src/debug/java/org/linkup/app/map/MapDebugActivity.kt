package org.linkup.app.map

import android.app.Activity
import android.content.pm.PackageManager
import android.graphics.drawable.GradientDrawable
import android.os.Bundle
import android.util.TypedValue
import android.view.Gravity
import android.widget.FrameLayout
import android.widget.TextView
import org.linkup.app.ui.theme.LinkUpTheme

/**
 * Debug-only standalone launcher for verifying FestivalMapView in Airplane Mode:
 *   adb shell am start -n org.linkup.app/.map.MapDebugActivity
 * Not included in release builds (lives under src/debug/).
 */
class MapDebugActivity : Activity() {
    private lateinit var mapView: FestivalMapView
    private lateinit var statusBanner: TextView

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val root = FrameLayout(this)
        mapView = FestivalMapView(this)
        root.addView(
            mapView,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )

        statusBanner = TextView(this).apply {
            val venue = mapView.metadata()?.venue ?: "Nibiru Map"
            text = "$venue \u2022 100% Offline 3D"
            setTextColor(LinkUpTheme.textPrimary)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            setPadding(24, 12, 24, 12)
            background = GradientDrawable().apply {
                cornerRadius = 24f
                setColor(MapPalette.scrimOver(MapPalette.BG_DARK_HEX, 0.843f))
                setStroke(2, MapPalette.scrimOver(MapPalette.OWN_LOCATION_HEX, 0.314f))
            }
        }
        val bannerParams = FrameLayout.LayoutParams(
            FrameLayout.LayoutParams.WRAP_CONTENT,
            FrameLayout.LayoutParams.WRAP_CONTENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            topMargin = 32
            marginStart = 24
        }
        root.addView(statusBanner, bannerParams)

        mapView.onStageTap = { stageName ->
            statusBanner.text = "Stage tapped: $stageName"
            mapView.focusStage(stageName)
        }
        mapView.onPoiTap = { kind, name ->
            val label = name ?: MapPalette.humanKindLabel(kind)
            statusBanner.text = "${MapPalette.humanKindLabel(kind)}: $label"
        }

        setContentView(root)
    }

    override fun onStart() {
        super.onStart()
        mapView.onStart()
    }

    override fun onResume() {
        super.onResume()
        mapView.onResume()
    }

    override fun onPause() {
        mapView.onPause()
        super.onPause()
    }

    override fun onStop() {
        mapView.onStop()
        super.onStop()
    }

    override fun onLowMemory() {
        super.onLowMemory()
        mapView.onLowMemory()
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        mapView.onSaveInstanceState(outState)
    }

    override fun onDestroy() {
        mapView.onDestroy()
        super.onDestroy()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == FestivalMapView.REQ_CODE_MAP_LOCATION &&
            grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        ) {
            mapView.onLocationPermissionGranted()
        }
    }
}
