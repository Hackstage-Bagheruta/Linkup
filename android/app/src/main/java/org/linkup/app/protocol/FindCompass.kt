package org.linkup.app.protocol

import org.linkup.app.signal.CompassMath

/**
 * FIND-COMPASS (task 877f0fd0, spec `docs/spec/FIND-COMPASS.md`): the Find screen for ONE friend.
 *
 * This is a byte-for-byte port of `core/radar/compass.mjs`; the wire strings and nullability are
 * the frozen contract and are replayed by `CompassStateTest` from
 * `core/radar/traces/compass_vectors.json`. Do not "improve" the shape here without changing the
 * core module and the vectors first.
 *
 * The rule: the arrow is shown only when the bearing is known AND the current heading is usable.
 * Everything else is [CompassMode.LOOK_AROUND] (the honest "no direction" state, paired with
 * FIND-WARMTH) or [CompassMode.NO_DATA]. The multi-friend radar canvas is gone; this module does
 * not know about friends, names or the wire.
 */
enum class CompassMode(val wire: String) {
    ARROW("arrow"),
    LOOK_AROUND("look_around"),
    NO_DATA("no_data"),
    ;

    companion object {
        fun fromWire(value: String?): CompassMode? = entries.firstOrNull { it.wire == value }
    }
}

/** The two r6 shapes the compass understands; no coordinates are read or emitted. */
sealed class CompassPlot {
    /** A GPS friend: the halo is the uncertainty, the bearing may or may not be drawable (F2). */
    data class Point(
        val bearingDeg: Double,
        val bearingKnown: Boolean,
        val haloM: Double,
        val label: String,
        /** F1: the RSSI contradicted the GPS, so the direction is junk rather than noisy. */
        val rssiOverride: Boolean = false,
    ) : CompassPlot()

    /** A friend with no usable geometry; [distanceM] null means "no distance to report". */
    data class ListRow(
        val distanceM: Double?,
        val label: String,
    ) : CompassPlot()
}

/** Opaque to the UI, threaded back on the next tick and reset when the selected friend changes. */
data class CompassState(
    val mode: CompassMode = CompassMode.NO_DATA,
    val knownStreak: Int = 0,
    val lastKnownAt: Long? = null,
    val lastBearingDeg: Double? = null,
)

data class CompassResult(
    val mode: CompassMode,
    val arrowDeg: Double?,
    val label: String?,
    val precisionM: Double?,
    val state: CompassState,
)

object FindCompass {
    /** Mirrors `COMPASS` in core/radar/compass.mjs (and RADAR6.compassMaxAccuracyDeg). */
    const val ARROW_ENTER_TICKS = 2
    const val ARROW_EXIT_SEC = 5L
    const val MAX_HEADING_ACCURACY_DEG = Radar6.COMPASS_MAX_ACCURACY_DEG

    fun newState(): CompassState = CompassState()

    /** F2 compass rule: unknown accuracy (null) counts as usable; 45 deg is inclusive, 46 is not. */
    fun headingUsable(headingDeg: Double?, headingAccuracyDeg: Double?): Boolean {
        if (headingDeg == null || !headingDeg.isFinite()) return false
        if (headingAccuracyDeg == null) return true
        return headingAccuracyDeg.isFinite() && headingAccuracyDeg >= 0.0 &&
            headingAccuracyDeg <= MAX_HEADING_ACCURACY_DEG
    }

    /**
     * One Find tick. [now] is local seconds, used only by the exit hysteresis; [prevState] is the
     * state returned by the previous tick (`newState()` to start).
     */
    fun tick(
        plot: CompassPlot?,
        headingDeg: Double?,
        headingAccuracyDeg: Double?,
        prevState: CompassState = newState(),
        now: Long = 0L,
    ): CompassResult {
        val t = if (now >= 0L) now else 0L
        val label = when (plot) {
            is CompassPlot.Point -> plot.label
            is CompassPlot.ListRow -> plot.label
            null -> null
        }

        // Nothing to point at: no plot, or a list row whose distance is unknown. Never latched.
        if (plot == null || (plot is CompassPlot.ListRow && plot.distanceM == null)) {
            return CompassResult(
                mode = CompassMode.NO_DATA,
                arrowDeg = null,
                label = label,
                precisionM = null,
                state = CompassState(mode = CompassMode.NO_DATA),
            )
        }

        val point = plot as? CompassPlot.Point
        val isPoint = point != null
        val headingOk = headingUsable(headingDeg, headingAccuracyDeg)
        val bearingKnown = point != null && point.bearingKnown && headingOk
        val precisionM = point?.haloM?.takeIf { it.isFinite() }

        if (bearingKnown && point != null && headingDeg != null) {
            val knownStreak = prevState.knownStreak + 1
            val arrowDeg = CompassMath.normalizeAngleDeg(point.bearingDeg - headingDeg)
            val latched = prevState.mode == CompassMode.ARROW
            val showArrow = latched || knownStreak >= ARROW_ENTER_TICKS
            val mode = if (showArrow) CompassMode.ARROW else CompassMode.LOOK_AROUND
            return CompassResult(
                mode = mode,
                arrowDeg = if (showArrow) arrowDeg else null,
                label = label,
                precisionM = precisionM,
                state = CompassState(
                    mode = mode,
                    knownStreak = knownStreak,
                    lastKnownAt = t,
                    lastBearingDeg = point.bearingDeg,
                ),
            )
        }

        // Bearing lost. Hold the ABSOLUTE bearing for up to 5 s and re-project it onto the CURRENT
        // heading, so turning the phone during the hold turns the needle with it. A bad compass,
        // an RSSI-contradicted GPS, or a list row never hold: those are junk, not noise.
        val canHold = point != null && headingOk && !point.rssiOverride
        val lastKnownAt = if (prevState.lastBearingDeg != null) prevState.lastKnownAt else null
        val stillLatched = canHold && prevState.mode == CompassMode.ARROW &&
            lastKnownAt != null && t - lastKnownAt <= ARROW_EXIT_SEC &&
            prevState.lastBearingDeg != null && headingDeg != null
        if (stillLatched) {
            return CompassResult(
                mode = CompassMode.ARROW,
                arrowDeg = CompassMath.normalizeAngleDeg(prevState.lastBearingDeg!! - headingDeg),
                label = label,
                precisionM = precisionM,
                state = prevState.copy(mode = CompassMode.ARROW, knownStreak = 0),
            )
        }

        return CompassResult(
            mode = CompassMode.LOOK_AROUND,
            arrowDeg = null,
            label = label,
            precisionM = precisionM,
            state = CompassState(mode = CompassMode.LOOK_AROUND),
        )
    }
}

/** Map the r6 plot from `Radar6.plotR6` onto the compass input. */
fun Radar6Plot.toCompassPlot(): CompassPlot = when (this) {
    is Radar6Plot.Point -> CompassPlot.Point(
        bearingDeg = bearingDeg,
        bearingKnown = bearingKnown,
        haloM = haloM,
        label = label,
        rssiOverride = rssiOverride,
    )
    is Radar6Plot.ListEntry -> CompassPlot.ListRow(distanceM = distanceM, label = label)
}
