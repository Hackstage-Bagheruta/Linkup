package org.linkup.app.map

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.view.View
import org.json.JSONArray
import org.json.JSONObject
import org.linkup.app.ui.theme.LinkUpTheme
import kotlin.math.cos
import kotlin.math.roundToInt

/**
 * Lightweight parsed geometry cache of `assets/map/nibiru.geojson` for offline
 * non-interactive chat map preview cards (MEET-1, task 3fa322a9).
 */
class MeetPreviewMapData(
    val polygons: List<PreviewPolygon>,
    val lines: List<PreviewLine>,
    val points: List<PreviewPoint>,
) {
    data class PreviewPolygon(
        val id: String,
        val kind: String,
        val name: String?,
        val outerRing: List<DoubleArray>, // [lon, lat]
    )

    data class PreviewLine(
        val kind: String,
        val coords: List<DoubleArray>, // [lon, lat]
    )

    data class PreviewPoint(
        val id: String,
        val kind: String,
        val name: String?,
        val lon: Double,
        val lat: Double,
    )

    fun labelForPoi(poiId: String): String? {
        polygons.firstOrNull { it.id == poiId }?.let { return it.name ?: MapPalette.humanKindLabel(it.kind) }
        points.firstOrNull { it.id == poiId }?.let { return it.name ?: MapPalette.humanKindLabel(it.kind) }
        return null
    }

    companion object {
        @Volatile
        private var cached: MeetPreviewMapData? = null

        fun loadBundled(context: Context): MeetPreviewMapData? {
            cached?.let { return it }
            val loaded = runCatching {
                val raw = context.assets.open(MapV1Parser.ASSET_PATH)
                    .bufferedReader(Charsets.UTF_8)
                    .use { it.readText() }
                fromGeoJson(raw)
            }.getOrNull()
            if (loaded != null) cached = loaded
            return loaded
        }

        fun fromGeoJson(rawJson: String): MeetPreviewMapData {
            val root = JSONObject(rawJson)
            val features = root.optJSONArray("features") ?: return MeetPreviewMapData(emptyList(), emptyList(), emptyList())
            val polys = ArrayList<PreviewPolygon>()
            val lines = ArrayList<PreviewLine>()
            val pts = ArrayList<PreviewPoint>()
            for (i in 0 until features.length()) {
                val feat = features.optJSONObject(i) ?: continue
                val props = feat.optJSONObject("properties") ?: continue
                val id = props.optString("id", "")
                val kind = props.optString("kind", "")
                val name = if (props.isNull("name")) null else props.optString("name").ifBlank { null }
                val geom = feat.optJSONObject("geometry") ?: continue
                val coords = geom.optJSONArray("coordinates") ?: continue
                when (geom.optString("type")) {
                    "Polygon" -> {
                        val outer = coords.optJSONArray(0) ?: continue
                        val ring = parseCoordList(outer)
                        if (ring.size >= 3) polys.add(PreviewPolygon(id, kind, name, ring))
                    }
                    "LineString" -> {
                        val line = parseCoordList(coords)
                        if (line.size >= 2) lines.add(PreviewLine(kind, line))
                    }
                    "Point" -> {
                        if (coords.length() >= 2) {
                            pts.add(PreviewPoint(id, kind, name, coords.optDouble(0), coords.optDouble(1)))
                        }
                    }
                }
            }
            // Draw flat areas first, then structures/stages on top.
            polys.sortBy { if (it.kind == "area" || it.kind == "camping") 0 else 1 }
            return MeetPreviewMapData(polys, lines, pts)
        }

        private fun parseCoordList(arr: JSONArray): List<DoubleArray> {
            val out = ArrayList<DoubleArray>(arr.length())
            for (i in 0 until arr.length()) {
                val pt = arr.optJSONArray(i) ?: continue
                if (pt.length() >= 2) {
                    out.add(doubleArrayOf(pt.optDouble(0), pt.optDouble(1)))
                }
            }
            return out
        }
    }
}

/**
 * Small non-interactive offline festival map preview rendered directly from bundled `nibiru.geojson`
 * with a centered pin (MEET-1, zero tiles, zero network, zero GL context overhead in chat scroll).
 */
class MeetMapPreviewView(
    context: Context,
    private val targetLat: Double,
    private val targetLon: Double,
    private val poiId: String,
    private val mapData: MeetPreviewMapData? = MeetPreviewMapData.loadBundled(context),
) : View(context) {

    private val density = resources.displayMetrics.density
    private val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = MapPalette.colorOf(MapPalette.BG_DARK_HEX)
        style = Paint.Style.FILL
    }
    private val polyFillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
    }
    private val polyStrokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1.5f * density
    }
    private val linePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
    }
    private val pinHaloPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = MapPalette.scrimOver(MapPalette.MEET_PIN_HEX, 0.282f)
        style = Paint.Style.FILL
    }
    private val pinBodyPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = LinkUpTheme.alert
        style = Paint.Style.FILL
    }
    private val pinRingPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = LinkUpTheme.textPrimary
        style = Paint.Style.STROKE
        strokeWidth = 2f * density
    }
    private val clipPath = Path()
    private val drawPath = Path()
    private val clipRect = RectF()

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val w = width.toFloat()
        val h = height.toFloat()
        if (w <= 0f || h <= 0f) return

        val radius = 12f * density
        clipRect.set(0f, 0f, w, h)
        clipPath.reset()
        clipPath.addRoundRect(clipRect, radius, radius, Path.Direction.CW)
        canvas.save()
        canvas.clipPath(clipPath)

        canvas.drawRect(0f, 0f, w, h, bgPaint)

        // ~170 m vertical span centered on (targetLat, targetLon), aspect-preserving equirectangular projection.
        val halfSpanLat = 0.00085
        val cosLat = cos(Math.toRadians(targetLat)).coerceAtLeast(0.2)
        val pxPerDegLat = (h / 2f) / halfSpanLat
        val pxPerDegLon = pxPerDegLat * cosLat
        val cx = w / 2f
        val cy = h / 2f

        fun toX(lon: Double): Float = (cx + (lon - targetLon) * pxPerDegLon).toFloat()
        fun toY(lat: Double): Float = (cy - (lat - targetLat) * pxPerDegLat).toFloat()

        val data = mapData
        if (data != null) {
            for (poly in data.polygons) {
                drawPath.reset()
                for (idx in poly.outerRing.indices) {
                    val pt = poly.outerRing[idx]
                    val x = toX(pt[0])
                    val y = toY(pt[1])
                    if (idx == 0) drawPath.moveTo(x, y) else drawPath.lineTo(x, y)
                }
                drawPath.close()
                val baseColor = MapPalette.colorOf(MapPalette.hexForKind(poly.kind, darkMode = true))
                val isHighlighted = poly.id == poiId
                polyFillPaint.color = if (poly.kind == "area" || poly.kind == "camping") {
                    baseColor
                } else {
                    LinkUpTheme.withAlpha(baseColor, if (isHighlighted) 0.922f else 0.686f)
                }
                canvas.drawPath(drawPath, polyFillPaint)
                if (isHighlighted) {
                    polyStrokePaint.color = LinkUpTheme.textPrimary
                    canvas.drawPath(drawPath, polyStrokePaint)
                }
            }

            for (line in data.lines) {
                drawPath.reset()
                for (idx in line.coords.indices) {
                    val pt = line.coords[idx]
                    val x = toX(pt[0])
                    val y = toY(pt[1])
                    if (idx == 0) drawPath.moveTo(x, y) else drawPath.lineTo(x, y)
                }
                linePaint.color = MapPalette.colorOf(MapPalette.hexForKind(line.kind, darkMode = true))
                linePaint.strokeWidth = (if (line.kind == "path") 2.2f else 1.2f) * density
                canvas.drawPath(drawPath, linePaint)
            }

            for (pt in data.points) {
                val x = toX(pt.lon)
                val y = toY(pt.lat)
                if (x < -12f || x > w + 12f || y < -12f || y > h + 12f) continue
                polyFillPaint.color = MapPalette.colorOf(MapPalette.hexForKind(pt.kind, darkMode = true))
                canvas.drawCircle(x, y, 3.5f * density, polyFillPaint)
            }
        }

        // Centered meeting pin
        canvas.drawCircle(cx, cy, 14f * density, pinHaloPaint)
        canvas.drawCircle(cx, cy, 6.5f * density, pinBodyPaint)
        canvas.drawCircle(cx, cy, 6.5f * density, pinRingPaint)

        canvas.restore()
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val desiredH = (124 * density).roundToInt()
        val w = resolveSize((220 * density).roundToInt(), widthMeasureSpec)
        val h = resolveSize(desiredH, heightMeasureSpec)
        setMeasuredDimension(w, h)
    }
}
