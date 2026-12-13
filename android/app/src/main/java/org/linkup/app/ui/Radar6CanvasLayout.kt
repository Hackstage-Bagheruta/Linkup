package org.linkup.app.ui

import org.linkup.app.protocol.Radar6
import org.linkup.app.protocol.Radar6Plot
import org.linkup.app.signal.RadarHeading

/**
 * RADAR-PRECISION F2/F3 presentation rules for the r6 radar, kept pure so they can be unit-tested
 * without a `View`.
 *
 * §9 F2: "`bearingKnown: false` → the radar draws the friend on the centre 'direction unknown'
 * marker with the label". A point whose bearing cannot be known must therefore never be placed at
 * its GPS bearing, and never get a rim arrow: the distance and the label are what the radar can
 * honestly show.
 *
 * §9 F3: the label never carries the uncertainty number, and the no-direction list row is
 * `Radar6.r6ListLabel` — a single source of truth for the row, the header and the canvas footer.
 */
object Radar6CanvasLayout {

    /** Where one r6 point goes on the canvas. */
    data class Placement(
        /** Screen-relative bearing in degrees, or null when there is no bearing to draw (F2). */
        val relDeg: Double?,
        /** 0..1 of the current range; 0 for the unknown-direction marker. */
        val radiusFraction: Double,
        /** True → the centre "direction unknown" marker instead of a bearing placement. */
        val directionUnknown: Boolean,
        /** Pill text: "<name> · <label>", plus " · direction unknown" for the F2 marker. */
        val label: String,
    )

    /**
     * F2/F3: a point with `bearingKnown == false` collapses to the unknown-direction marker.
     * [headingDeg]/[headingUp] are only read when there is a bearing to draw.
     */
    fun placement(
        point: Radar6Plot.Point,
        name: String?,
        headingDeg: Double,
        headingUp: Boolean,
        rangeM: Int,
    ): Placement {
        val base = if (name.isNullOrBlank()) point.label else "$name \u00B7 ${point.label}"
        if (!point.bearingKnown) {
            return Placement(
                relDeg = null,
                radiusFraction = 0.0,
                directionUnknown = true,
                label = "$base \u00B7 direction unknown",
            )
        }
        val rel = RadarHeading.relativeBearingDeg(point.bearingDeg, headingDeg, headingUp)
        val fraction = (point.distanceM / rangeM.coerceAtLeast(1)).coerceIn(0.0, 1.0)
        return Placement(relDeg = rel, radiusFraction = fraction, directionUnknown = false, label = base)
    }

    /** §9 F3 wording for a no-direction row (and for the list header/canvas footer count). */
    fun listRowLabel(entry: Radar6Plot.ListEntry): String = entry.label

    /** Header/footer wording for the "no direction" list; no distance is known for a header. */
    fun listHeader(): String = Radar6.r6ListLabel(null)
}
