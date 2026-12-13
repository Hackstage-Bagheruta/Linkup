package org.linkup.app.map

import android.app.Activity
import android.content.Context
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.location.Location
import android.os.Bundle
import android.util.AttributeSet
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.PopupMenu
import android.widget.TextView
import org.json.JSONArray
import org.json.JSONObject
import org.linkup.app.ble.LocationPermissionCompat
import org.linkup.app.ble.SharedLocationController
import org.linkup.app.protocol.ReportCategory
import org.linkup.app.protocol.ReportConstants
import org.linkup.app.protocol.ReportProtocol
import org.linkup.app.protocol.ReportSnapshot
import org.linkup.app.protocol.ReportStatus
import org.linkup.app.protocol.HeatmapSnapshot
import org.linkup.app.protocol.HeatGrid
import org.linkup.app.protocol.HeatGridSnapshot
import org.linkup.app.ui.ReleaseWording
import org.linkup.app.ui.theme.CrowdScale
import org.linkup.app.ui.theme.LinkUpTheme
import org.maplibre.android.MapLibre
import org.maplibre.android.camera.CameraPosition
import org.maplibre.android.camera.CameraUpdateFactory
import org.maplibre.android.geometry.LatLng
import org.maplibre.android.maps.MapLibreMap
import org.maplibre.android.maps.MapView
import org.maplibre.android.maps.Style
import org.maplibre.android.style.expressions.Expression
import org.maplibre.android.style.layers.CircleLayer
import org.maplibre.android.style.layers.FillExtrusionLayer
import org.maplibre.android.style.layers.FillLayer
import org.maplibre.android.style.layers.LineLayer
import org.maplibre.android.style.layers.Property
import org.maplibre.android.style.layers.PropertyFactory
import org.maplibre.android.style.layers.SymbolLayer
import org.maplibre.android.style.sources.GeoJsonSource

/**
 * Isolated offline 3D festival map view (MAP-4 / MAP-v1 contract) for integration into Stages tab (MAP-5).
 *
 * - 100% offline: MapLibre.setConnected(false) + in-code blank Style v8 + bundled assets/map/nibiru.geojson.
 * - 3D fill-extrusion by height_m with iOS-parity palette, lines for path/fence, offline badge/label bitmaps.
 * - Own blue GPS dot via LocationManager (Airplane-Mode safe, works without permission).
 * - Always-visible ODbL attribution bar from metadata.attribution.
 */
class FestivalMapView @JvmOverloads constructor(
    context: Context,
    attrs: AttributeSet? = null,
    defStyleAttr: Int = 0,
) : FrameLayout(context, attrs, defStyleAttr) {

    /** Invoked when the user taps a `kind == "stage"` polygon or label. */
    var onStageTap: ((stageName: String) -> Unit)? = null

    /** Invoked when the user taps any non-stage POI/structure feature. */
    var onPoiTap: ((kind: String, name: String?) -> Unit)? = null

    /** MEET-1: invoked with the full [MapV1Feature] (id + POI anchor coords) when any non-stage POI is tapped. */
    var onPoiFeatureTap: ((feature: MapV1Feature) -> Unit)? = null

    /** LOW-6: invoked when the user taps an active report dot on the map. */
    var onReportTap: ((reportIdHex: String) -> Unit)? = null

    /** LOW-6: invoked when the user taps the floating Report button on the map. */
    var onReportButtonTap: ((freshFix: Pair<Double, Double>?) -> Unit)? = null

    /** LOW-6: invoked whenever a new GPS fix arrives (lat, lon). */
    var onGpsFixChanged: ((lat: Double, lon: Double) -> Unit)? = null

    /** VENUE-HALO / HEAT-3: invoked whenever the active venue or selection mode changes. */
    var onVenueChanged: ((VenueSelection) -> Unit)? = null

    /**
     * Optional callback if the host Activity wants to handle ACCESS_FINE_LOCATION request itself.
     * If unset and context is an Activity, FestivalMapView requests ACCESS_FINE_LOCATION once on open.
     */
    var onLocationPermissionRequest: (() -> Unit)? = null

    private val darkMode: Boolean =
        (context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES

    private val venueCatalog: VenueCatalogDocument = VenueCatalogDocument.loadFromAssets(context).also {
        // 4a5e5911: ensure ReportConstants bounds are loaded from assets even without BLE service.
        ReportConstants.ensureLoaded(context.applicationContext ?: context)
    }
    private var manualVenueId: String? = null
    private var lastGpsFix: Pair<Double, Double>? = null
    private var activeVenueSelection: VenueSelection = VenueSelector.selectVenue(venueCatalog)

    /** VENUE-HALO: currently active venue entry (Nibiru or Sala Halo). */
    val activeVenue: VenueEntry
        get() = activeVenueSelection.venue

    /** VENUE-HALO / HEAT-3: true iff the active venue supports the crowd heatmap layer. */
    val activeVenueHasHeatmap: Boolean
        get() = activeVenueSelection.hasHeatmap

    private var mapView: MapView? = null
    private var mapLibreMap: MapLibreMap? = null
    private var mapStyle: Style? = null
    private var festivalSource: GeoJsonSource? = null
    private var anchorsSource: GeoJsonSource? = null
    private var ownLocationSource: GeoJsonSource? = null
    private var meetPinSource: GeoJsonSource? = null
    private var reportsSource: GeoJsonSource? = null
    private var heatSource: GeoJsonSource? = null
    private var heatSnapshot: HeatmapSnapshot? = null
    private var heatVisible = false
    var heatmapProvider: (() -> HeatmapSnapshot?)? = null

    /** HEAT-GRID v2: global ~50 m cells; drawn for ANY venue, unlike the Nibiru-only v1 zones. */
    private var gridHeatSource: GeoJsonSource? = null
    private var gridHeatSnapshot: HeatGridSnapshot? = null
    var gridHeatProvider: (() -> HeatGridSnapshot?)? = null
    private var lastGridRenderKey: String? = null
    private val heatRefresh = object : Runnable {
        override fun run() {
            setHeatmap(heatmapProvider?.invoke())
            setHeatGrid(gridHeatProvider?.invoke())
            postDelayed(this, 30_000L)
        }
    }
    private var heatZones: JSONArray? = null
    private lateinit var heatButton: TextView
    private lateinit var heatLegend: TextView
    private var lastReports: List<ReportSnapshot> = emptyList()
    private var lastHeatmapRenderKey: MapHeatmapRenderKey? = null
    private var lastReportButtonHasFix: Boolean? = null
    private val locationThrottler = MapLocationUpdateThrottler()
    private var pendingMeetFocus: Triple<Double, Double, String?>? = null
    private var mapDocument: MapV1Document? = null

    private var is3D: Boolean = true
    private var locationPermissionPrompted: Boolean = false
    private var mapCreated: Boolean = false

    private val venueSelectorButton: TextView
    private val toggle3DButton: TextView
    private val recenterButton: TextView
    private val locationButton: TextView
    private val reportButton: TextView
    private val attributionView: TextView

    private var sharedLocation: SharedLocationController? = null

    private val sharedLocationListener: (Location) -> Unit = { loc ->
        post { handleLocationFix(loc.longitude, loc.latitude) }
    }

    private val gpsTracker = OfflineGpsTracker(context) { lon, lat ->
        post { handleLocationFix(lon, lat) }
    }

    private fun handleLocationFix(lon: Double, lat: Double) {
        updateOwnLocationDot(lon, lat)
        updateGpsFixForVenueSelection(lat, lon)
        updateReportButtonState()
        onGpsFixChanged?.invoke(lat, lon)
    }

    /**
     * AUDIT-4: attaches the single service-owned [SharedLocationController] shared with Radar so
     * Map does not open a duplicate [android.location.LocationManager] registration.
     */
    fun bindSharedLocationSource(controller: SharedLocationController?) {
        if (sharedLocation === controller) return
        sharedLocation?.removeListener(sharedLocationListener)
        sharedLocation = controller
        if (controller != null) {
            gpsTracker.stop()
            controller.addListener(sharedLocationListener)
            controller.lastLon?.let { lon ->
                controller.lastLat?.let { lat -> updateOwnLocationDot(lon, lat, force = true) }
            }
            updateReportButtonState()
        }
    }

    init {
        setBackgroundColor(MapPalette.colorOf(MapPalette.backgroundHex(darkMode)))

        // Initialize MapLibre in strict offline mode BEFORE constructing MapView
        MapLibre.getInstance(context.applicationContext)
        MapLibre.setConnected(false)

        val parsed = loadVenueGeoJson(activeVenueSelection.venue)
        mapDocument = parsed

        val mv = MapView(context)
        mapView = mv
        addView(mv, LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))

        // Top-left venue switcher pill (VENUE-HALO: Auto (GPS) / Nibiru / Sala Halo)
        venueSelectorButton = buildControlPill("").apply {
            setPadding(dp(12), dp(8), dp(12), dp(8))
            contentDescription = "Select festival venue"
            setOnClickListener { showVenuePickerMenu() }
        }
        val venueParams = LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT).apply {
            gravity = Gravity.TOP or Gravity.START
            topMargin = dp(12)
            marginStart = dp(12)
        }
        addView(venueSelectorButton, venueParams)
        updateVenuePillLabel()

        // Top-right floating pill controls: 3D/2D toggle + Recenter + Own GPS
        val controlsCol = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.END
        }
        toggle3DButton = buildControlPill("3D").apply {
            contentDescription = "Toggle 3D and 2D map pitch"
            setOnClickListener { set3DMode(!is3D) }
        }
        recenterButton = buildControlPill("\u2316").apply {
            contentDescription = "Recenter festival map"
            setOnClickListener { recenter() }
        }
        locationButton = buildControlPill("\u25CE").apply {
            contentDescription = "Center on my GPS location"
            setOnClickListener { centerOnOwnLocationOrRequestPermission() }
        }
        controlsCol.addView(toggle3DButton, marginBottomParams(dp(8)))
        controlsCol.addView(recenterButton, marginBottomParams(dp(8)))
        controlsCol.addView(locationButton, marginBottomParams(dp(8)))
        heatButton = buildControlPill("Heat").apply {
            contentDescription = "Toggle crowd heatmap"
            setOnClickListener { heatVisible = !heatVisible; refreshHeatmap(); refreshGridHeat() }
        }
        controlsCol.addView(heatButton, marginBottomParams(dp(8)))
        // AUDIT-7: parsed once per process (HeatZonesAsset), not on every FestivalMapView construction.
        heatZones = HeatZonesAsset.zones(context)

        val controlsParams = LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT).apply {
            gravity = Gravity.TOP or Gravity.END
            topMargin = dp(12)
            marginEnd = dp(12)
        }
        addView(controlsCol, controlsParams)

        // Bottom-start always-visible ODbL attribution bar (never obscured, zero network links)
        attributionView = TextView(context).apply {
            text = parsed?.metadata?.attribution ?: "\u00A9 OpenStreetMap contributors"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
            setTextColor(
                MapPalette.colorOf(
                    if (darkMode) MapPalette.LABEL_MUTED_DARK_HEX else MapPalette.LABEL_MUTED_LIGHT_HEX,
                ),
            )
            setPadding(dp(10), dp(4), dp(10), dp(4))
            background = GradientDrawable().apply {
                cornerRadius = dp(10).toFloat()
                setColor(
                    if (darkMode) {
                        MapPalette.scrimOver(MapPalette.BG_DARK_HEX, 0.804f)
                    } else {
                        MapPalette.scrimOver(MapPalette.INK_ON_DARK_HEX, 0.882f)
                    },
                )
                setStroke(
                    dp(1),
                    if (darkMode) {
                        MapPalette.scrimOver(MapPalette.INK_ON_DARK_HEX, 0.176f)
                    } else {
                        MapPalette.scrimOver(MapPalette.SHADOW_HEX, 0.137f)
                    },
                )
            }
        }
        val attrParams = LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT).apply {
            gravity = Gravity.BOTTOM or Gravity.START
            bottomMargin = dp(10)
            marginStart = dp(10)
            marginEnd = dp(10)
        }
        addView(attributionView, attrParams)
        heatLegend = TextView(context).apply {
            setTextColor(LinkUpTheme.textPrimary)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
            setPadding(dp(8), dp(4), dp(8), dp(4))
            setBackgroundColor(MapPalette.scrimOver(MapPalette.BG_DARK_HEX, 0.824f))
            visibility = GONE
        }
        addView(heatLegend, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT).apply {
            gravity = Gravity.TOP or Gravity.START; topMargin = dp(60); marginStart = dp(10)
        })

        // LOW-6 floating Report pill (bottom-end; enabled only with fresh GPS fix inside festival bounds)
        reportButton = TextView(context).apply {
            text = "\u26A0 Report"
            gravity = Gravity.CENTER
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            setPadding(dp(14), dp(8), dp(14), dp(8))
            setOnClickListener { onReportButtonTap?.invoke(currentFreshFix()) }
        }
        val reportParams = LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT).apply {
            gravity = Gravity.BOTTOM or Gravity.END
            bottomMargin = dp(10)
            marginEnd = dp(12)
        }
        addView(reportButton, reportParams)
        updateReportButtonState()

        mv.onCreate(null)
        mapCreated = true
        mv.getMapAsync { map -> bindMap(map) }
    }

    fun onStart() {
        mapView?.onStart()
        removeCallbacks(heatRefresh)
        post(heatRefresh)
        // MAP-LOC-PROMPT (49679ac1): opening the Map must never ask for Location. PERMISSION-PARITY §1.4 makes
        // the ask just-in-time from "Show my location" only; onMapOpened() is Action.NONE by contract and the
        // Robolectric test (MapLocationPromptTest) proves no request is issued from here.
        mapLocationPrompt()?.onMapOpened()
        if (sharedLocation == null) {
            gpsTracker.start()
        }
    }

    fun onResume() {
        mapView?.onResume()
        if (sharedLocation == null) {
            gpsTracker.start()
        }
    }

    fun onPause() {
        if (sharedLocation == null) {
            gpsTracker.stop()
        }
        mapView?.onPause()
    }

    fun onStop() {
        removeCallbacks(heatRefresh)
        if (sharedLocation == null) {
            gpsTracker.stop()
        }
        mapView?.onStop()
    }

    fun onLowMemory() {
        mapView?.onLowMemory()
    }

    fun onSaveInstanceState(outState: Bundle) {
        mapView?.onSaveInstanceState(outState)
    }

    fun onDestroy() {
        sharedLocation?.removeListener(sharedLocationListener)
        sharedLocation = null
        gpsTracker.stop()
        if (mapCreated) {
            mapView?.onDestroy()
            mapCreated = false
        }
        mapLibreMap = null
        mapStyle = null
        festivalSource = null
        anchorsSource = null
        ownLocationSource = null
        meetPinSource = null
        reportsSource = null
        heatSource = null
        gridHeatSource = null
        lastGridRenderKey = null
        lastHeatmapRenderKey = null
        locationThrottler.reset()
    }

    /** VENUE-HALO: updates GPS fix and auto-switches venue when in Auto (GPS) mode. */
    fun updateGpsFixForVenueSelection(lat: Double, lon: Double) {
        lastGpsFix = lat to lon
        if (manualVenueId != null) return
        val next = VenueSelector.selectVenue(
            doc = venueCatalog,
            gpsLat = lat,
            gpsLon = lon,
            manualVenueId = null,
        )
        if (next.venueId != activeVenueSelection.venueId) {
            setVenue(next)
        } else if (next.mode != activeVenueSelection.mode) {
            activeVenueSelection = next
            updateVenuePillLabel()
            onVenueChanged?.invoke(next)
        }
    }

    /** VENUE-HALO: loads the selected venue's GeoJSON, updates MapLibre sources/labels, and animates camera. */
    fun setVenue(selection: VenueSelection) {
        activeVenueSelection = selection
        updateVenuePillLabel()
        refreshHeatmap()

        val parsed = loadVenueGeoJson(selection.venue)
        if (parsed != null) {
            mapDocument = parsed
            attributionView.text = parsed.metadata.attribution
            val style = mapStyle
            if (style != null) {
                registerVenueStyleImages(style, parsed)
                festivalSource?.setGeoJson(parsed.normalizedGeoJson)
                anchorsSource?.setGeoJson(parsed.anchorPointsGeoJson)
            }
        }

        val map = mapLibreMap
        if (map != null) {
            val targetLat = parsed?.metadata?.centerLat ?: selection.venue.centerLat
            val targetLon = parsed?.metadata?.centerLon ?: selection.venue.centerLon
            val targetZoom = parsed?.metadata?.defaultZoom ?: selection.venue.defaultZoom
            val targetBearing = parsed?.metadata?.bearingDeg ?: selection.venue.bearingDeg
            val pos = CameraPosition.Builder()
                .target(LatLng(targetLat, targetLon))
                .zoom(targetZoom)
                .bearing(targetBearing)
                .tilt(if (is3D) MapPalette.DEFAULT_PITCH_DEG else MapPalette.FLAT_PITCH_DEG)
                .build()
            map.animateCamera(CameraUpdateFactory.newCameraPosition(pos), 450)
        }

        onVenueChanged?.invoke(selection)
    }

    private fun loadVenueGeoJson(venue: VenueEntry): MapV1Document? {
        val candidates = listOf(venue.assetPath, venue.geojson, MapV1Parser.ASSET_PATH).distinct()
        for (path in candidates) {
            val cacheKey = "${venue.id}:$path"
            val parsed = MapVenueDocumentCache.getOrLoad(cacheKey) {
                runCatching {
                    val raw = context.assets.open(path).bufferedReader(Charsets.UTF_8).use { it.readText() }
                    MapV1Parser.parseAndValidate(raw)
                }.getOrNull()
            }
            if (parsed != null) return parsed
        }
        return null
    }

    private fun updateVenuePillLabel() {
        val suffix = if (manualVenueId == null) " \u00B7 Auto" else ""
        venueSelectorButton.text = "${activeVenueSelection.venue.name}$suffix \u25BE"
    }

    private fun showVenuePickerMenu() {
        val popup = PopupMenu(context, venueSelectorButton)
        val autoPrefix = if (manualVenueId == null) "\u2713 " else "   "
        popup.menu.add(0, MENU_ID_AUTO, 0, "${autoPrefix}Auto (GPS)")
        venueCatalog.venues.forEachIndexed { index, venue ->
            val prefix = if (manualVenueId == venue.id) "\u2713 " else "   "
            popup.menu.add(0, MENU_ID_VENUE_BASE + index, index + 1, "$prefix${venue.name}")
        }
        popup.setOnMenuItemClickListener { item ->
            if (item.itemId == MENU_ID_AUTO) {
                manualVenueId = null
                val next = VenueSelector.selectVenue(
                    doc = venueCatalog,
                    gpsLat = lastGpsFix?.first,
                    gpsLon = lastGpsFix?.second,
                    manualVenueId = null,
                )
                setVenue(next)
                true
            } else {
                val venueIdx = item.itemId - MENU_ID_VENUE_BASE
                val picked = venueCatalog.venues.getOrNull(venueIdx)
                if (picked != null) {
                    manualVenueId = picked.id
                    val next = VenueSelector.selectVenue(
                        doc = venueCatalog,
                        gpsLat = lastGpsFix?.first,
                        gpsLon = lastGpsFix?.second,
                        manualVenueId = picked.id,
                    )
                    setVenue(next)
                    true
                } else {
                    false
                }
            }
        }
        popup.show()
    }

    /** LOW-6 §5: returns `(lat, lon)` if GPS fix is <= 2 min old and inside any venue selection_bbox. */
    fun currentFreshFix(nowMs: Long = System.currentTimeMillis()): Pair<Double, Double>? {
        val shared = sharedLocation
        val lat = (if (shared != null) shared.lastLat else gpsTracker.lastLat) ?: return null
        val lon = (if (shared != null) shared.lastLon else gpsTracker.lastLon) ?: return null
        val fixTime = (if (shared != null) shared.lastFixTimeMs else gpsTracker.lastFixTimeMs) ?: return null
        if (nowMs - fixTime > ReportConstants.FRESH_GPS_MAX_AGE_MS) return null
        if (!ReportProtocol.inBounds(lat, lon)) return null
        return lat to lon
    }

    fun currentReportFixState(nowMs: Long = System.currentTimeMillis()): ReportProtocol.ReportFixState {
        val shared = sharedLocation
        val lat = if (shared != null) shared.lastLat else gpsTracker.lastLat
        val lon = if (shared != null) shared.lastLon else gpsTracker.lastLon
        val fixTime = if (shared != null) shared.lastFixTimeMs else gpsTracker.lastFixTimeMs
        return ReportProtocol.classifyReportFix(
            hasLocationPermission = LocationPermissionCompat.hasAnyLocationPermission(context),
            lat = lat,
            lon = lon,
            fixTimeMs = fixTime,
            nowMs = nowMs,
        )
    }

    fun updateReportButtonState() {
        val hasFix = currentFreshFix() != null
        if (lastReportButtonHasFix == hasFix) return
        lastReportButtonHasFix = hasFix
        reportButton.alpha = if (hasFix) 1f else 0.48f
        // `crowd3` while a fresh fix exists (urgency), the dark scrim when disabled (tokens.md §1c + rule 2).
        reportButton.setTextColor(if (hasFix) LinkUpTheme.onAccent else LinkUpTheme.textPrimary)
        reportButton.background = GradientDrawable().apply {
            cornerRadius = dp(20).toFloat()
            setColor(if (hasFix) CrowdScale.ORANGE else LinkUpTheme.scrim)
            setStroke(
                dp(1),
                if (hasFix) {
                    MapPalette.colorOf(MapPalette.REPORT_STROKE_HEX)
                } else {
                    MapPalette.scrimOver(MapPalette.INK_ON_DARK_HEX, 0.255f)
                },
            )
        }
    }

    fun setReports(reports: List<ReportSnapshot>) {
        if (reports == lastReports) return
        lastReports = reports
        reportsSource?.setGeoJson(buildReportsGeoJson(reports))
    }

    fun setHeatmap(snapshot: HeatmapSnapshot?) {
        heatSnapshot = snapshot
        refreshHeatmap()
    }

    /** HEAT-GRID v2 snapshot for the active area (any venue); null keeps the last layer until refresh. */
    fun setHeatGrid(snapshot: HeatGridSnapshot?) {
        gridHeatSnapshot = snapshot
        refreshGridHeat()
    }

    private fun refreshGridHeat() {
        val snapshot = gridHeatSnapshot
        val renderKey = buildString {
            append(heatVisible).append('|').append(snapshot?.timestamp)
            snapshot?.cells?.forEach { append('|').append(it.cellId).append(':').append(it.level) }
        }
        if (renderKey == lastGridRenderKey) return
        val features = JSONArray()
        if (heatVisible && snapshot != null) {
            for (cell in snapshot.cells) {
                val box = HeatGrid.cellBbox(cell.cellId)
                val color = if (cell.level == null) {
                    MapPalette.HEAT_UNKNOWN_HEX
                } else {
                    MapPalette.hexOf(CrowdScale.colorForLevel(cell.level))
                }
                val ring = JSONArray()
                    .put(JSONArray().put(box.minLonE6 / 1e6).put(box.minLatE6 / 1e6))
                    .put(JSONArray().put(box.maxLonE6 / 1e6).put(box.minLatE6 / 1e6))
                    .put(JSONArray().put(box.maxLonE6 / 1e6).put(box.maxLatE6 / 1e6))
                    .put(JSONArray().put(box.minLonE6 / 1e6).put(box.maxLatE6 / 1e6))
                    .put(JSONArray().put(box.minLonE6 / 1e6).put(box.minLatE6 / 1e6))
                features.put(JSONObject().put("type", "Feature")
                    .put("properties", JSONObject().put("color", color))
                    .put("geometry", JSONObject().put("type", "Polygon")
                        .put("coordinates", JSONArray().put(ring))))
            }
        }
        gridHeatSource?.setGeoJson(
            JSONObject().put("type", "FeatureCollection").put("features", features).toString(),
        )
        if (gridHeatSource != null) {
            lastGridRenderKey = renderKey
            refreshHeatChrome()
        }
    }

    private fun refreshHeatmap() {
        val snapshot = heatSnapshot
        val renderKey = MapHeatmapRenderKey.of(heatVisible, activeVenueHasHeatmap, snapshot)
        if (renderKey != lastHeatmapRenderKey) {
            val features = JSONArray()
            if (heatVisible && activeVenueHasHeatmap && snapshot != null) {
                val zones = heatZones
                if (zones != null) for (i in 0 until zones.length()) {
                    val zone = zones.getJSONObject(i)
                    val level = snapshot.levels.getOrNull(zone.getInt("id"))
                    val color = if (level == null) MapPalette.HEAT_UNKNOWN_HEX else MapPalette.hexOf(CrowdScale.colorForLevel(level))
                    features.put(JSONObject().put("type", "Feature")
                        .put("properties", JSONObject().put("color", color))
                        .put("geometry", JSONObject().put("type", "Polygon").put("coordinates", zone.getJSONArray("polygon"))))
                }
            }
            heatSource?.setGeoJson(JSONObject().put("type", "FeatureCollection").put("features", features).toString())
            if (heatSource != null) lastHeatmapRenderKey = renderKey
        }
        refreshHeatChrome()
    }

    /** Button/legend use v1 zones or the v2 grid, so the layer is visible at any venue with grid data. */
    private fun refreshHeatChrome() {
        val hasGrid = gridHeatSnapshot != null
        if (::heatButton.isInitialized) {
            heatButton.visibility = if (activeVenueHasHeatmap || hasGrid) VISIBLE else GONE
        }
        if (::heatLegend.isInitialized) {
            val stamp = gridHeatSnapshot?.timestamp ?: heatSnapshot?.timestamp
            heatLegend.visibility = if (heatVisible && (activeVenueHasHeatmap || hasGrid)) VISIBLE else GONE
            val age = stamp?.let { ((System.currentTimeMillis() / 1000L - it).coerceAtLeast(0) / 60) }
            if (age == null) {
                heatLegend.text = "Crowd: no current data"
            } else {
                val labels = listOf("● Quiet / Easy", "● Busy", "● Crowded", "● Packed", "● Unknown")
                val colors = listOf(CrowdScale.GREEN, CrowdScale.YELLOW, CrowdScale.ORANGE, CrowdScale.RED, MapPalette.colorOf(MapPalette.HEAT_UNKNOWN_HEX))
                val legend = android.text.SpannableStringBuilder()
                labels.forEachIndexed { index, label ->
                    if (index > 0) legend.append("  ")
                    val start = legend.length
                    legend.append(label)
                    legend.setSpan(android.text.style.ForegroundColorSpan(colors[index]), start, start + 1, android.text.Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                }
                legend.append("\nUpdated ${age} min ago")
                heatLegend.text = legend
            }
        }
    }

    /** Call from host Activity's onRequestPermissionsResult when location permission is granted. */
    fun onLocationPermissionGranted() {
        val shared = sharedLocation
        if (shared != null) {
            shared.refresh()
        } else {
            gpsTracker.start()
        }
        hideLocationNotice()
        centerOnOwnLocationIfGranted()
    }

    /**
     * MAP-LOC-PROMPT (49679ac1): the request was denied. Show the one-time, dismissible notice that the offline
     * map, stages and crowd levels still work — the device FAIL was "no in-app notice at all" after a denial.
     * The notice is persisted-once, non-modal and never loops the OS dialog.
     */
    fun onLocationPermissionDenied() {
        val prompt = mapLocationPrompt() ?: return
        val alreadyShown = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getBoolean(KEY_LOCATION_NOTICE_SHOWN, false)
        if (!prompt.shouldShowDeniedNotice(alreadyShown)) return
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_LOCATION_NOTICE_SHOWN, true)
            .apply()
        showLocationNotice()
    }

    private fun showLocationNotice() {
        val notice = locationNoticeView ?: buildLocationNotice().also {
            locationNoticeView = it
            addView(
                it,
                LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply {
                    gravity = Gravity.BOTTOM
                    bottomMargin = dp(56)
                    marginStart = dp(12)
                    marginEnd = dp(12)
                },
            )
        }
        notice.visibility = View.VISIBLE
        notice.announceForAccessibility(ReleaseWording.MAP_LOCATION_NOTICE_TITLE)
    }

    private fun hideLocationNotice() {
        locationNoticeView?.visibility = View.GONE
    }

    /**
     * Dismissible notice: title + body + a "Dismiss" control (and, when the OS will not ask again, the single
     * "Open settings" action). One action per state, never both (device FAIL: "Allow again" AND "Open settings").
     */
    private fun buildLocationNotice(): LinearLayout {
        val box = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            // Colours come from the design tokens (DesignTokenSourceGuardTest forbids literals outside them).
            background = GradientDrawable().apply {
                cornerRadius = dp(12).toFloat()
                setColor(if (darkMode) LinkUpTheme.surface1 else MapPalette.colorOf(MapPalette.INK_ON_LIGHT_HEX))
                setStroke(dp(1), LinkUpTheme.glassBorder)
            }
            setPadding(dp(12), dp(10), dp(12), dp(10))
        }
        box.addView(TextView(context).apply {
            text = ReleaseWording.MAP_LOCATION_NOTICE_TITLE
            setTextColor(if (darkMode) LinkUpTheme.textPrimary else MapPalette.colorOf(MapPalette.INK_ON_LIGHT_HEX))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        })
        box.addView(TextView(context).apply {
            text = ReleaseWording.MAP_LOCATION_NOTICE_BODY
            setTextColor(
                LinkUpTheme.withAlpha(
                    if (darkMode) LinkUpTheme.textSecondary else MapPalette.colorOf(MapPalette.INK_ON_LIGHT_HEX),
                    0.85f,
                )
            )
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            setPadding(0, dp(4), 0, dp(6))
        })
        val actions = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val settingsOnly = mapLocationPrompt()?.requiresSettingsOnly() == true
        if (settingsOnly) {
            actions.addView(buildControlPill(ReleaseWording.LIMITED_MODE_OPEN_SETTINGS).apply {
                contentDescription = ReleaseWording.LIMITED_MODE_OPEN_SETTINGS
                setOnClickListener {
                    val act = context as? Activity
                    if (act != null) MapLocationPrompt.forActivity(act).onShowMyLocationTapped()
                    hideLocationNotice()
                }
            })
        }
        actions.addView(buildControlPill(ReleaseWording.MAP_LOCATION_DISMISS).apply {
            contentDescription = ReleaseWording.MAP_LOCATION_DISMISS
            setPadding(dp(10), dp(6), dp(10), dp(6))
            setOnClickListener { hideLocationNotice() }
        })
        box.addView(actions)
        return box
    }

    /** Toggles between 3D tilt (55°) and top-down 2D (0°). */
    fun set3DMode(enabled: Boolean) {
        is3D = enabled
        toggle3DButton.text = if (is3D) "3D" else "2D"
        val map = mapLibreMap ?: return
        val current = map.cameraPosition
        val next = CameraPosition.Builder(current)
            .tilt(if (is3D) MapPalette.DEFAULT_PITCH_DEG else MapPalette.FLAT_PITCH_DEG)
            .build()
        map.animateCamera(CameraUpdateFactory.newCameraPosition(next), 350)
    }

    /** Recenters camera to MAP-v1 metadata center, bearing, zoom, and current 2D/3D pitch. */
    fun recenter() {
        val map = mapLibreMap ?: return
        val meta = mapDocument?.metadata ?: return
        val pos = CameraPosition.Builder()
            .target(LatLng(meta.centerLat, meta.centerLon))
            .zoom(meta.defaultZoom)
            .bearing(meta.bearingDeg)
            .tilt(if (is3D) MapPalette.DEFAULT_PITCH_DEG else MapPalette.FLAT_PITCH_DEG)
            .build()
        map.animateCamera(CameraUpdateFactory.newCameraPosition(pos), 400)
    }

    /** Animates camera to a named stage feature if present in MAP-v1 GeoJSON. */
    fun focusStage(stageName: String) {
        val map = mapLibreMap ?: return
        val feat = mapDocument?.features?.firstOrNull { it.kind == "stage" && it.stage == stageName } ?: return
        val pos = CameraPosition.Builder()
            .target(LatLng(feat.anchorLat, feat.anchorLon))
            .zoom(maxOf(map.cameraPosition.zoom, 17.2))
            .tilt(if (is3D) MapPalette.DEFAULT_PITCH_DEG else MapPalette.FLAT_PITCH_DEG)
            .build()
        map.animateCamera(CameraUpdateFactory.newCameraPosition(pos), 400)
    }

    /** Looks up a stage feature by stage name (case-insensitive) from bundled MAP-v1 GeoJSON. */
    fun findStageFeature(stageName: String): MapV1Feature? =
        mapDocument?.features?.firstOrNull {
            it.kind == "stage" && (it.stage?.equals(stageName, ignoreCase = true) == true ||
                it.name?.equals(stageName, ignoreCase = true) == true)
        }

    /** Looks up any feature by `id` from bundled MAP-v1 GeoJSON. */
    fun findFeatureById(poiId: String): MapV1Feature? =
        mapDocument?.features?.firstOrNull { it.id == poiId }

    /**
     * MEET-1 ("Open on map"): drops a highlighted meeting pin at `(lat, lon)` (or matched `poiId`)
     * and animates the camera zoom there. Queues cleanly if MapLibre hasn't finished initializing yet.
     */
    fun focusMeetLocation(lat: Double, lon: Double, poiId: String? = null) {
        val map = mapLibreMap
        val pinSrc = meetPinSource
        if (map == null || pinSrc == null) {
            pendingMeetFocus = Triple(lat, lon, poiId)
            return
        }
        pendingMeetFocus = null
        pinSrc.setGeoJson(buildMeetPinGeoJson(lon, lat))
        val pos = CameraPosition.Builder()
            .target(LatLng(lat, lon))
            .zoom(maxOf(map.cameraPosition.zoom, 17.6))
            .tilt(if (is3D) MapPalette.DEFAULT_PITCH_DEG else MapPalette.FLAT_PITCH_DEG)
            .build()
        map.animateCamera(CameraUpdateFactory.newCameraPosition(pos), 450)
    }

    private fun buildMeetPinGeoJson(lon: Double?, lat: Double?): String {
        if (lon == null || lat == null) {
            return """{"type":"FeatureCollection","features":[]}"""
        }
        return """{"type":"FeatureCollection","features":[{"type":"Feature","properties":{},"geometry":{"type":"Point","coordinates":[$lon,$lat]}}]}"""
    }

    /** Returns the parsed MAP-v1 metadata (null only if asset load failed). */
    fun metadata(): MapV1Metadata? = mapDocument?.metadata

    private fun bindMap(map: MapLibreMap) {
        mapLibreMap = map
        map.uiSettings.apply {
            isRotateGesturesEnabled = true
            isTiltGesturesEnabled = true
            isZoomGesturesEnabled = true
            isScrollGesturesEnabled = true
            isCompassEnabled = true
            // Disable SDK default attribution/logo links (avoid offline browser popups); we render our own ODbL bar
            isAttributionEnabled = false
            isLogoEnabled = false
        }

        val doc = mapDocument ?: return
        val meta = doc.metadata
        attributionView.text = meta.attribution

        // Initial camera from metadata + default 55° 3D tilt
        map.cameraPosition = CameraPosition.Builder()
            .target(LatLng(meta.centerLat, meta.centerLon))
            .zoom(meta.defaultZoom)
            .bearing(meta.bearingDeg)
            .tilt(if (is3D) MapPalette.DEFAULT_PITCH_DEG else MapPalette.FLAT_PITCH_DEG)
            .build()

        val styleJson = MapStyleBuilder.buildOfflineBaseStyleJson(darkMode)
        map.setStyle(Style.Builder().fromJson(styleJson)) { style ->
            populateOfflineStyle(style, doc)
            val initLon = sharedLocation?.lastLon ?: gpsTracker.lastLon
            val initLat = sharedLocation?.lastLat ?: gpsTracker.lastLat
            if (initLon != null && initLat != null) {
                updateOwnLocationDot(initLon, initLat, force = true)
            }
        }

        map.addOnMapClickListener { latLng ->
            val screenPt = map.projection.toScreenLocation(latLng)
            // LOW-6: check active report markers first
            val reportHits = map.queryRenderedFeatures(screenPt, LAYER_REPORTS_DOT, LAYER_REPORTS_ICON)
            if (reportHits.isNotEmpty()) {
                val reportId = reportHits.first().getStringProperty("report_id")
                if (!reportId.isNullOrEmpty()) {
                    onReportTap?.invoke(reportId)
                    return@addOnMapClickListener true
                }
            }
            val hits = map.queryRenderedFeatures(screenPt, *MapStyleBuilder.INTERACTIVE_LAYERS)
            if (hits.isEmpty()) return@addOnMapClickListener false

            // Prefer stage hits if overlapping labels/footprints
            val preferred = hits.firstOrNull { it.getStringProperty("kind") == "stage" } ?: hits.first()
            val kind = preferred.getStringProperty("kind") ?: return@addOnMapClickListener false
            if (kind == "stage") {
                val stageName = preferred.getStringProperty("stage")
                    ?: preferred.getStringProperty("name")
                    ?: return@addOnMapClickListener false
                onStageTap?.invoke(stageName)
            } else {
                val featId = if (preferred.hasProperty("id") && !preferred.getProperty("id").isJsonNull) {
                    preferred.getStringProperty("id")
                } else {
                    null
                }
                val matched = featId?.let { findFeatureById(it) }
                if (matched != null && onPoiFeatureTap != null) {
                    onPoiFeatureTap?.invoke(matched)
                } else {
                    val name = if (preferred.hasProperty("name") && !preferred.getProperty("name").isJsonNull) {
                        preferred.getStringProperty("name")
                    } else {
                        null
                    }
                    onPoiTap?.invoke(kind, name)
                }
            }
            true
        }
    }

    private fun registerVenueStyleImages(style: Style, doc: MapV1Document) {
        val density = resources.displayMetrics.density
        val kindsNeeded = doc.features.map { it.kind }.toSet()
        for (kind in kindsNeeded) {
            val id = "poi_$kind"
            if (style.getImage(id) == null) {
                style.addImage(id, MapIconFactory.createPoiBadgeBitmap(kind, density))
            }
        }
        for (feat in doc.features) {
            val labelText = feat.name
            if (!labelText.isNullOrEmpty() && feat.kind != "area" && feat.kind != "fence" && feat.kind != "path") {
                val id = "lbl_${feat.id}"
                if (style.getImage(id) == null) {
                    style.addImage(
                        id,
                        MapIconFactory.createLabelPillBitmap(labelText, feat.kind, darkMode, density),
                    )
                }
            }
        }
    }

    private fun populateOfflineStyle(style: Style, doc: MapV1Document) {
        mapStyle = style
        val density = resources.displayMetrics.density

        // 1. Register offline POI badge bitmaps & per-feature UTF-8 pill label bitmaps
        registerVenueStyleImages(style, doc)

        // 2. Add local GeoJSON sources (zero network)
        val festSrc = GeoJsonSource(MapStyleBuilder.SOURCE_FESTIVAL, doc.normalizedGeoJson)
        festivalSource = festSrc
        style.addSource(festSrc)
        val anchSrc = GeoJsonSource(MapStyleBuilder.SOURCE_ANCHORS, doc.anchorPointsGeoJson)
        anchorsSource = anchSrc
        style.addSource(anchSrc)
        val locSrc = GeoJsonSource(
            MapStyleBuilder.SOURCE_OWN_LOCATION,
            MapStyleBuilder.buildOwnLocationGeoJson(
                sharedLocation?.lastLon ?: gpsTracker.lastLon,
                sharedLocation?.lastLat ?: gpsTracker.lastLat,
            ),
        )
        ownLocationSource = locSrc
        style.addSource(locSrc)
        val meetSrc = GeoJsonSource(SOURCE_MEET_PIN, buildMeetPinGeoJson(null, null))
        meetPinSource = meetSrc
        style.addSource(meetSrc)
        for (cat in ReportCategory.entries) {
            style.addImage("rep_cat_${cat.code}", createReportIconBitmap(cat.iconGlyph, density))
        }
        val repSrc = GeoJsonSource(SOURCE_REPORTS, buildReportsGeoJson(lastReports))
        reportsSource = repSrc
        style.addSource(repSrc)
        val heat = GeoJsonSource("heat-zones", "{\"type\":\"FeatureCollection\",\"features\":[]}")
        heatSource = heat
        style.addSource(heat)
        val gridHeat = GeoJsonSource("grid-heat", "{\"type\":\"FeatureCollection\",\"features\":[]}")
        gridHeatSource = gridHeat
        style.addSource(gridHeat)

        // 3. Flat festival area / camping ground polygons
        val areaLayer = FillLayer(MapStyleBuilder.LAYER_AREA_FILL, MapStyleBuilder.SOURCE_FESTIVAL).apply {
            setFilter(
                Expression.all(
                    Expression.eq(Expression.geometryType(), Expression.literal("Polygon")),
                    Expression.match(
                        Expression.get("kind"),
                        Expression.literal(false),
                        Expression.stop("area", true),
                        Expression.stop("camping", true),
                    ),
                )
            )
            setProperties(
                PropertyFactory.fillColor(
                    Expression.match(
                        Expression.get("kind"),
                        Expression.literal(MapPalette.areaHex(darkMode)),
                        Expression.stop("camping", MapPalette.CAMPING_HEX),
                        Expression.stop("area", MapPalette.areaHex(darkMode)),
                    )
                ),
                PropertyFactory.fillOpacity(if (darkMode) 0.85f else 0.75f),
            )
        }
        style.addLayer(areaLayer)
        style.addLayer(FillLayer("heat-fill", "heat-zones").apply {
            setProperties(PropertyFactory.fillColor(Expression.get("color")), PropertyFactory.fillOpacity(0.48f))
        })
        style.addLayer(FillLayer("grid-heat-fill", "grid-heat").apply {
            setProperties(PropertyFactory.fillColor(Expression.get("color")), PropertyFactory.fillOpacity(0.42f))
        })
        refreshHeatmap()
        refreshGridHeat()

        // 4. Solid walkway paths
        val pathLayer = LineLayer(MapStyleBuilder.LAYER_PATH_LINE, MapStyleBuilder.SOURCE_FESTIVAL).apply {
            setFilter(Expression.eq(Expression.get("kind"), Expression.literal("path")))
            setProperties(
                PropertyFactory.lineColor(MapPalette.PATH_HEX),
                PropertyFactory.lineWidth(3.5f),
                PropertyFactory.lineCap(Property.LINE_CAP_ROUND),
                PropertyFactory.lineJoin(Property.LINE_JOIN_ROUND),
            )
        }
        style.addLayer(pathLayer)

        // 5. Dashed perimeter fence
        val fenceLayer = LineLayer(MapStyleBuilder.LAYER_FENCE_LINE, MapStyleBuilder.SOURCE_FESTIVAL).apply {
            setFilter(Expression.eq(Expression.get("kind"), Expression.literal("fence")))
            setProperties(
                PropertyFactory.lineColor(MapPalette.FENCE_HEX),
                PropertyFactory.lineWidth(2.0f),
                PropertyFactory.lineDasharray(arrayOf(2.5f, 2.0f)),
            )
        }
        style.addLayer(fenceLayer)

        // 6. 3D fill-extrusion structures colored by MAP-v1 palette, extruded by height_m
        val colorExpr = Expression.match(
            Expression.get("kind"),
            Expression.literal(MapPalette.FALLBACK_HEX),
            Expression.stop("stage", MapPalette.STAGE_HEX),
            Expression.stop("tent", MapPalette.TENT_HEX),
            Expression.stop("bar", MapPalette.BAR_HEX),
            Expression.stop("food", MapPalette.FOOD_HEX),
            Expression.stop("wc", MapPalette.WC_HEX),
            Expression.stop("medical", MapPalette.MEDICAL_HEX),
            Expression.stop("info", MapPalette.INFO_HEX),
            Expression.stop("charging", MapPalette.CHARGING_HEX),
            Expression.stop("water", MapPalette.WATER_HEX),
            Expression.stop("entrance", MapPalette.ENTRANCE_HEX),
            Expression.stop("exit", MapPalette.EXIT_HEX),
        )
        val extrusionLayer = FillExtrusionLayer(MapStyleBuilder.LAYER_BUILDINGS_3D, MapStyleBuilder.SOURCE_FESTIVAL).apply {
            setFilter(
                Expression.all(
                    Expression.eq(Expression.geometryType(), Expression.literal("Polygon")),
                    Expression.neq(Expression.get("kind"), Expression.literal("area")),
                    Expression.neq(Expression.get("kind"), Expression.literal("camping")),
                )
            )
            setProperties(
                PropertyFactory.fillExtrusionColor(colorExpr),
                PropertyFactory.fillExtrusionHeight(Expression.get("height_m")),
                PropertyFactory.fillExtrusionBase(0f),
                PropertyFactory.fillExtrusionOpacity(MapPalette.EXTRUSION_OPACITY),
            )
        }
        style.addLayer(extrusionLayer)

        // 7. Point POI circular badges
        val poiLayer = SymbolLayer(MapStyleBuilder.LAYER_POI_BADGES, MapStyleBuilder.SOURCE_ANCHORS).apply {
            setFilter(Expression.eq(Expression.get("has_badge"), Expression.literal(true)))
            setProperties(
                PropertyFactory.iconImage(Expression.get("icon_id")),
                PropertyFactory.iconAllowOverlap(true),
                PropertyFactory.iconIgnorePlacement(true),
                PropertyFactory.iconAnchor(Property.ICON_ANCHOR_CENTER),
            )
        }
        style.addLayer(poiLayer)

        // 8. Feature name pill labels (stages prioritized & always visible).
        // `icon-allow-overlap` is NOT data-driven in MapLibre — a `get` / `==` expression there is
        // rejected with "data expressions not supported" (MAP-LABELS 4b18ff82), so the old
        // `match(is_stage, ...)` never applied. Per-feature overlap is expressed the only way the SDK
        // allows: two layers with a LITERAL allow-overlap and complementary filters. POI labels go
        // first so the always-visible stage labels are drawn above them.
        val poiLabelLayer = SymbolLayer(MapStyleBuilder.LAYER_LABELS, MapStyleBuilder.SOURCE_ANCHORS).apply {
            setFilter(MapStyleExpressions.poiLabelFilter())
            setProperties(
                PropertyFactory.iconImage(Expression.get("label_id")),
                PropertyFactory.iconAnchor(Property.ICON_ANCHOR_BOTTOM),
                PropertyFactory.iconOffset(arrayOf(0f, -18f)),
                PropertyFactory.iconAllowOverlap(false),
            )
        }
        style.addLayer(poiLabelLayer)
        val stageLabelLayer = SymbolLayer(MapStyleBuilder.LAYER_LABELS_STAGE, MapStyleBuilder.SOURCE_ANCHORS).apply {
            setFilter(MapStyleExpressions.stageLabelFilter())
            setProperties(
                PropertyFactory.iconImage(Expression.get("label_id")),
                PropertyFactory.iconAnchor(Property.ICON_ANCHOR_BOTTOM),
                PropertyFactory.iconOffset(arrayOf(0f, -18f)),
                PropertyFactory.iconAllowOverlap(true),
                PropertyFactory.iconIgnorePlacement(true),
            )
        }
        style.addLayer(stageLabelLayer)

        // 9. Own GPS blue dot + soft translucent accuracy halo
        val locHalo = CircleLayer(MapStyleBuilder.LAYER_OWN_LOCATION_HALO, MapStyleBuilder.SOURCE_OWN_LOCATION).apply {
            setProperties(
                PropertyFactory.circleColor(MapPalette.OWN_LOCATION_HEX),
                PropertyFactory.circleOpacity(0.22f),
                PropertyFactory.circleRadius(18f),
                PropertyFactory.circlePitchAlignment(Property.CIRCLE_PITCH_ALIGNMENT_MAP),
            )
        }
        // 10. MEET-1 meeting-point highlight pin
        val meetHalo = CircleLayer(LAYER_MEET_PIN_HALO, SOURCE_MEET_PIN).apply {
            setProperties(
                PropertyFactory.circleColor(MapPalette.MEET_PIN_HEX),
                PropertyFactory.circleOpacity(0.28f),
                PropertyFactory.circleRadius(22f),
                PropertyFactory.circlePitchAlignment(Property.CIRCLE_PITCH_ALIGNMENT_MAP),
            )
        }
        val meetDot = CircleLayer(LAYER_MEET_PIN_DOT, SOURCE_MEET_PIN).apply {
            setProperties(
                PropertyFactory.circleColor(MapPalette.MEET_PIN_HEX),
                PropertyFactory.circleRadius(8.5f),
                PropertyFactory.circleStrokeColor(MapPalette.INK_ON_DARK_HEX),
                PropertyFactory.circleStrokeWidth(2.5f),
                PropertyFactory.circlePitchAlignment(Property.CIRCLE_PITCH_ALIGNMENT_MAP),
            )
        }
        style.addLayer(meetHalo)
        style.addLayer(meetDot)
        val reportsDotLayer = CircleLayer(LAYER_REPORTS_DOT, SOURCE_REPORTS).apply {
            setProperties(
                PropertyFactory.circleColor(MapStyleExpressions.reportsDotColor()),
                PropertyFactory.circleRadius(13f),
                PropertyFactory.circleStrokeColor(MapPalette.INK_ON_DARK_HEX),
                PropertyFactory.circleStrokeWidth(2f),
            )
        }
        val reportsIconLayer = SymbolLayer(LAYER_REPORTS_ICON, SOURCE_REPORTS).apply {
            setProperties(
                PropertyFactory.iconImage(Expression.get("icon_id")),
                PropertyFactory.iconAllowOverlap(true),
                PropertyFactory.iconIgnorePlacement(true),
                PropertyFactory.iconAnchor(Property.ICON_ANCHOR_CENTER),
            )
        }
        style.addLayer(reportsDotLayer)
        style.addLayer(reportsIconLayer)
        pendingMeetFocus?.let { (lat, lon, poiId) ->
            post { focusMeetLocation(lat, lon, poiId) }
        }
        val locDot = CircleLayer(MapStyleBuilder.LAYER_OWN_LOCATION_DOT, MapStyleBuilder.SOURCE_OWN_LOCATION).apply {
            setProperties(
                PropertyFactory.circleColor(MapPalette.OWN_LOCATION_HEX),
                PropertyFactory.circleRadius(7f),
                PropertyFactory.circleStrokeColor(MapPalette.INK_ON_DARK_HEX),
                PropertyFactory.circleStrokeWidth(2.5f),
            )
        }
        style.addLayer(locHalo)
        style.addLayer(locDot)
    }

    private fun updateOwnLocationDot(lon: Double, lat: Double, force: Boolean = false) {
        if (!force && !locationThrottler.shouldEmit(System.currentTimeMillis(), lat, lon)) return
        if (force) {
            locationThrottler.reset()
            locationThrottler.shouldEmit(System.currentTimeMillis(), lat, lon)
        }
        ownLocationSource?.setGeoJson(MapStyleBuilder.buildOwnLocationGeoJson(lon, lat))
    }

    /**
     * MAP-LOC-PROMPT (49679ac1): the map's permission surface, created on first use from the host Activity.
     * The legacy [onLocationPermissionRequest] override still wins when a host wants to ask itself.
     */
    private var mapLocationPromptInstance: MapLocationPrompt? = null

    /** MAP-LOC-PROMPT: the one-time dismissible notice after a location denial (null until first needed). */
    private var locationNoticeView: LinearLayout? = null

    private fun mapLocationPrompt(): MapLocationPrompt? {
        val existing = mapLocationPromptInstance
        if (existing != null) return existing
        val act = context as? Activity ?: return null
        val customHandler = onLocationPermissionRequest
        val created = if (customHandler != null) {
            MapLocationPrompt(
                hasPermission = { LocationPermissionCompat.hasAnyLocationPermission(context) },
                canAskAgain = {
                    act.shouldShowRequestPermissionRationale(android.Manifest.permission.ACCESS_FINE_LOCATION)
                },
                request = { customHandler.invoke() },
                openSettings = { /* custom handler owns the whole flow */ },
            )
        } else {
            MapLocationPrompt.forActivity(act)
        }
        mapLocationPromptInstance = created
        return created
    }

    /**
     * The only place the OS Location dialog may appear (device FAIL 49679ac1): the "Show my location" pill.
     * One action per state — ask while the OS can still ask, Settings once it cannot.
     */
    private fun requestLocationFromUserAction() {
        val prompt = mapLocationPrompt() ?: return
        when (prompt.onShowMyLocationTapped()) {
            MapLocationPrompt.Action.REQUEST -> Unit // wait for onRequestPermissionsResult
            MapLocationPrompt.Action.OPEN_SETTINGS -> Unit
            MapLocationPrompt.Action.NONE -> centerOnOwnLocationIfGranted()
        }
    }

    private fun centerOnOwnLocationOrRequestPermission() {
        if (!LocationPermissionCompat.hasAnyLocationPermission(context)) {
            // Only a tap reaches this: the ask never happens from onStart/onResume any more.
            locationPermissionPrompted = true
            requestLocationFromUserAction()
            return
        }
        centerOnOwnLocationIfGranted()
    }

    /** Camera move applied once the permission is actually granted (tap-now or after the OS answer). */
    private fun centerOnOwnLocationIfGranted() {
        if (!LocationPermissionCompat.hasAnyLocationPermission(context)) return
        val shared = sharedLocation
        if (shared != null) {
            shared.refresh()
        } else {
            gpsTracker.start()
        }
        val lon = if (shared != null) shared.lastLon else gpsTracker.lastLon
        val lat = if (shared != null) shared.lastLat else gpsTracker.lastLat
        val map = mapLibreMap ?: return
        if (lon != null && lat != null) {
            val pos = CameraPosition.Builder(map.cameraPosition)
                .target(LatLng(lat, lon))
                .zoom(maxOf(map.cameraPosition.zoom, 17.0))
                .build()
            map.animateCamera(CameraUpdateFactory.newCameraPosition(pos), 350)
        } else {
            recenter()
        }
    }

    private fun buildControlPill(label: String): TextView = TextView(context).apply {
        text = label
        gravity = Gravity.CENTER
        typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
        setTextColor(if (darkMode) LinkUpTheme.textPrimary else MapPalette.colorOf(MapPalette.INK_ON_LIGHT_HEX))
        background = GradientDrawable().apply {
            cornerRadius = dp(12).toFloat()
            setColor(
                if (darkMode) {
                    MapPalette.scrimOver(MapPalette.CONTROL_FILL_DARK_HEX, 0.863f)
                } else {
                    MapPalette.scrimOver(MapPalette.INK_ON_DARK_HEX, 0.922f)
                },
            )
            setStroke(
                dp(1),
                if (darkMode) {
                    MapPalette.scrimOver(MapPalette.INK_ON_DARK_HEX, 0.216f)
                } else {
                    MapPalette.scrimOver(MapPalette.SHADOW_HEX, 0.157f)
                },
            )
        }
    }

    private fun marginBottomParams(bottomPx: Int): LinearLayout.LayoutParams =
        LinearLayout.LayoutParams(dp(44), dp(40)).apply { bottomMargin = bottomPx }

    private fun dp(value: Int): Int =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value.toFloat(), resources.displayMetrics).toInt()

    private fun buildReportsGeoJson(reports: List<ReportSnapshot>): String {
        val features = JSONArray()
        for (r in reports) {
            val props = JSONObject()
                .put("report_id", r.id)
                .put("category", r.category.code)
                .put("icon_id", "rep_cat_${r.category.code}")
                .put("escalated", r.status == ReportStatus.ESCALATED)
            val geom = JSONObject()
                .put("type", "Point")
                .put("coordinates", JSONArray().put(r.lon).put(r.lat))
            features.put(
                JSONObject()
                    .put("type", "Feature")
                    .put("properties", props)
                    .put("geometry", geom)
            )
        }
        return JSONObject()
            .put("type", "FeatureCollection")
            .put("features", features)
            .toString()
    }

    private fun createReportIconBitmap(glyph: String, density: Float): Bitmap {
        val px = (24f * density).toInt().coerceAtLeast(24)
        val bmp = Bitmap.createBitmap(px, px, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bmp)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = LinkUpTheme.textPrimary
            textSize = 13f * density
            textAlign = Paint.Align.CENTER
        }
        val fm = paint.fontMetrics
        val y = px / 2f - (fm.ascent + fm.descent) / 2f
        canvas.drawText(glyph, px / 2f, y, paint)
        return bmp
    }

    companion object {
        const val REQ_CODE_MAP_LOCATION = 4041
        /** MAP-LOC-PROMPT: persisted-once flag for the dismissible location notice. */
        private const val PREFS_NAME = "linkup_map_prefs"
        private const val KEY_LOCATION_NOTICE_SHOWN = "location_notice_shown"
        private const val MENU_ID_AUTO = 1
        private const val MENU_ID_VENUE_BASE = 100
        private const val SOURCE_MEET_PIN = "linkup_meet_pin_src"
        private const val LAYER_MEET_PIN_HALO = "linkup_meet_pin_halo"
        private const val LAYER_MEET_PIN_DOT = "linkup_meet_pin_dot"
        private const val SOURCE_REPORTS = "linkup_reports_src"
        private const val LAYER_REPORTS_DOT = "linkup_reports_dot"
        private const val LAYER_REPORTS_ICON = "linkup_reports_icon"
    }
}
