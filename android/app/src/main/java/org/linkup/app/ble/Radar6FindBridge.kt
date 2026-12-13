package org.linkup.app.ble

import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.LocFuse
import org.linkup.app.protocol.Radar6
import org.linkup.app.protocol.Radar6FindController
import org.linkup.app.protocol.Radar6Plot
import org.linkup.app.protocol.RssiEst
import kotlin.math.roundToInt
import kotlin.math.sqrt

/**
 * RADAR-6 Phase 2 bridge between the BLE service (not yet implemented) and the radar/Find UI.
 *
 * The Activity only talks to this interface, so the UI compiles and ships before the service
 * wiring exists: `bleService as? Radar6FindBridge` is null today, and every render path then keeps
 * the old RADAR-3 radar. No Android imports here; the mapping helpers are pure and unit-tested.
 *
 * Privacy: [Radar6RadarData] and [Radar6FindSnapshot] are transient screen state. They are never
 * persisted and never leave the phone.
 */
data class Radar6Point(
    val peerIdHex: String,
    val name: String,
    val bearingDeg: Double,
    /** RADAR-PRECISION F2: false -> no dot at a bearing, no Find arrow (direction unknown). */
    val bearingKnown: Boolean = true,
    /** RADAR-PRECISION F1: the distance comes from the RSSI bound (LOG/radar only). */
    val rssiOverride: Boolean = false,
    val distanceM: Double,
    val trueDistanceM: Double,
    val haloM: Double,
    val label: String,
    val labelKind: String,
    val clamped: Boolean,
    val rangeM: Int,
    /** LOC-FUSE: methods that make up the fix, e.g. ["ble", "net"] (empty = none named). */
    val sources: List<String> = emptyList(),
)

data class Radar6ListEntry(
    val peerIdHex: String,
    val name: String,
    val rssiDistanceM: Double?,
    val label: String,
    /** LOC-FUSE: methods that were consulted (empty when the friend has no usable method). */
    val sources: List<String> = emptyList(),
)

data class Radar6FindSnapshot(
    val peerIdHex: String,
    val name: String,
    val distanceM: Double?,
    val trueDistanceM: Double?,
    val haloM: Double?,
    val label: String?,
    val labelKind: String?,
    val ageSec: Long?,
    val accuracyM: Double?,
    val warmerColder: Radar6FindController.WarmerColder,
    val sessionCount: Int,
    /**
     * Latest Kalman-filtered BLE RSSI (dBm) for the found friend; feeds the body-turn estimate and
     * FIND-WARMTH's secondary trend (never the level, which comes from distance).
     */
    val rssiDbm: Double? = null,
    /** LOC-FUSE: methods behind the fix, e.g. ["ble", "net", "rssi"]. */
    val sources: List<String> = emptyList(),
    /** LOC-FUSE: methods disagree (or RSSI alone) -> the UI shows the imprecise-location hint. */
    val imprecise: Boolean = false,
    /** RADAR-PRECISION F2: false -> no Find arrow, no bearing sector (turn 360° instead). */
    val bearingKnown: Boolean = true,
    /** RADAR-PRECISION F1: the distance comes from the RSSI upper bound, not the GPS fix. */
    val rssiOverride: Boolean = false,
)

data class Radar6RadarData(
    val points: List<Radar6Point>,
    val nearbyNoDirection: List<Radar6ListEntry>,
    val rangeM: Int,
)

/** RAM-only body-turn progress: samples collected and distinct 30° sectors covered so far. */
data class Radar6TurnProgress(
    val samples: Int,
    val targetSamples: Int,
    val coverageDeg: Double,
)

interface Radar6FindBridge {
    /** Opens a Find session for [peerId] (REQ cadence + high-accuracy GPS live in the service). */
    fun startRadar6Find(peerId: Bytes8)

    /** Ends the Find session; the UI hides its overlay. */
    fun stopRadar6Find()

    /** Current r6 radar for [nowSec], or null while the bridge has nothing to draw yet. */
    fun radar6RadarData(nowSec: Long, headingAccuracyDeg: Double? = null): Radar6RadarData?

    /** Current Find session state, or null when no session is active. */
    fun radar6FindSnapshot(headingAccuracyDeg: Double? = null): Radar6FindSnapshot?

    /**
     * LOC-RSSI-EST C2: starts buffering (heading, RSSI) pairs for [peerId]'s body-turn cone.
     * RAM only; the service drops the buffer after ~20 s and on every Find exit.
     */
    fun startRadar6Turn(peerId: Bytes8)

    /** Stops sampling but keeps the last cone (Find still shows the result until it ends). */
    fun stopRadar6Turn()

    /** One compass update while a turn is running; ignored unless [peerId] is the Find target. */
    fun addRadar6TurnSample(peerId: Bytes8, headingDeg: Double, rssiDbm: Int)

    /**
     * RADAR-PRECISION F4: the current compass heading (true north). The service stamps the
     * per-advert RAW RSSI with this heading at the scanner callback, so the turn cone is not
     * biased by the 1 s snapshot / CAL-2 filter (~+60 deg lag).
     */
    fun setRadar6TurnHeading(headingDeg: Double)

    /** Body-turn cone, or null before the estimator has enough samples/coverage. Never a position. */
    fun radar6TurnEstimate(): RssiEst.TurnEstimate?

    /** Live sample/coverage counters for "keep turning"; null when no turn is running. */
    fun radar6TurnProgress(): Radar6TurnProgress?
}

// ---------------------------------------------------------------------------------------------
// Pure mapping + LOC-FUSE selection helpers (no Android, no service): shared by the Activity,
// Radar6UiMappingTest and LocFuseWiringTest.

/**
 * The friend's methods in canonical display order — BLE ("GPS"), then NET, then the finder-side
 * RSSI estimate. Null entries are simply absent, so the list is also the "what did we consult"
 * answer when nothing fused.
 */
fun collectLocFuseSources(
    ble: LocFuse.Source?,
    net: LocFuse.Source?,
    rssi: LocFuse.Source?,
): List<LocFuse.Source> = listOfNotNull(ble, net, rssi)

/** Method keys behind the fix: the fused `used` set when it exists, else the consulted methods. */
fun locFuseMethodKeys(fused: LocFuse.Fused?, consulted: List<LocFuse.Source>): List<String> =
    fused?.used ?: consulted.map { it.source }

/**
 * LOC-FUSE §4: the fix is imprecise when the methods contradict each other (`conflict`) or when
 * RSSI is the only method — a grid posterior is a 5–25 m guess, never a "here he is" dot.
 */
fun locFuseImprecise(fused: LocFuse.Fused?): Boolean =
    fused != null && (fused.conflict || fused.used == listOf(LocFuse.SOURCE_RSSI))

/** Card badge text: `GPS · NET · RSSI` (unknown future methods fall back to upper-case). */
fun locFuseSourcesLabel(sources: List<String>): String = sources.joinToString(" · ") {
    when (it) {
        LocFuse.SOURCE_BLE -> "GPS"
        LocFuse.SOURCE_NET -> "NET"
        LocFuse.SOURCE_RSSI -> "RSSI"
        else -> it.uppercase()
    }
}

/** Wording shared by the friend card and the Find overlay (LOC-FUSE §4). */
const val IMPRECISE_LOCATION_HINT = "Imprecise location \u2014 the signals disagree"

/** Source badge + hint decisions for one card/overlay row (pure, so both UIs can share them). */
data class Radar6SourceHints(val label: String, val detail: String?)

/**
 * LOC-FUSE §4 rendering decision:
 * - points show the fused method badge (`GPS · NET · RSSI`) and, on [imprecise], the conflict hint;
 * - no-direction list entries never claim a conflict (they have only a distance guess), and the
 *   RSSI-only entry keeps the honest "RSSI only" wording.
 */
fun radar6SourceHints(
    sources: List<String>,
    imprecise: Boolean,
    isListEntry: Boolean,
): Radar6SourceHints? {
    val label = locFuseSourcesLabel(sources)
    val detail = when {
        isListEntry && sources == listOf(LocFuse.SOURCE_RSSI) -> "RSSI only"
        !isListEntry && imprecise -> IMPRECISE_LOCATION_HINT
        else -> null
    }
    if (label.isBlank() && detail == null) return null
    return Radar6SourceHints(label = label, detail = detail)
}

/** "Keep turning: 12/18 samples, 240° covered" (counters clamp to the UI target / full circle). */
fun radar6TurnProgressText(progress: Radar6TurnProgress): String {
    val samples = progress.samples.coerceIn(0, progress.targetSamples)
    val coverage = progress.coverageDeg.coerceIn(0.0, 360.0).roundToInt()
    return "Keep turning: $samples/${progress.targetSamples} samples, $coverage\u00B0 covered"
}

/** Cone text: the estimated bearing is a direction, never a distance or a position. */
fun radar6TurnBearingText(estimate: RssiEst.TurnEstimate): String =
    "Direction \u00B1${estimate.spreadDeg.roundToInt()}\u00B0 from the body turn"

/**
 * N1 (RADAR-PRECISION): the radar peer row reuses the CAL-2 proximity label, whose "Very close"
 * band prints "Very close \u00B7 About 1 m" \u2014 a number RSSI cannot honestly support. Below
 * [Radar6.RSSI_NUMBER_MIN_M] the row says "Close by", exactly like [Radar6.r6ListLabel]; every
 * other band keeps its existing wording (Nearby / Far / Not nearby).
 */
fun radarPeerRowLabel(proximityLabel: String, distanceM: Double?): String {
    if (distanceM == null || !distanceM.isFinite()) return proximityLabel
    return if (distanceM < Radar6.RSSI_NUMBER_MIN_M) "Close by" else proximityLabel
}

/** r6 model point -> UI DTO. [name] comes from the peer registry; range falls back to the radar zoom. */
fun Radar6Plot.Point.toRadar6Point(
    peerIdHex: String,
    name: String,
    fallbackRangeM: Int = Radar6.RANGES_M.first(),
    sources: List<String> = emptyList(),
): Radar6Point = Radar6Point(
    peerIdHex = peerIdHex,
    name = name,
    bearingDeg = bearingDeg,
    bearingKnown = bearingKnown,
    rssiOverride = rssiOverride,
    distanceM = distanceM,
    trueDistanceM = trueDistanceM,
    haloM = haloM,
    label = label,
    labelKind = labelKind,
    clamped = clamped,
    rangeM = rangeM ?: fallbackRangeM,
    sources = sources,
)

/** r6 list entry -> UI DTO (no direction, so no bearing/halo). */
fun Radar6Plot.ListEntry.toRadar6ListEntry(
    peerIdHex: String,
    name: String,
    sources: List<String> = emptyList(),
): Radar6ListEntry =
    Radar6ListEntry(
        peerIdHex = peerIdHex,
        name = name,
        rssiDistanceM = distanceM,
        label = label,
        sources = sources,
    )

/** Maps the per-peer model points keyed by userId hex into display order (closest first). */
fun mapRadar6Points(
    points: Map<String, Radar6Plot.Point>,
    names: Map<String, String> = emptyMap(),
    fallbackRangeM: Int = Radar6.RANGES_M.first(),
): List<Radar6Point> = points.entries
    .map { (peerIdHex, point) ->
        point.toRadar6Point(peerIdHex, names[peerIdHex].orEmpty(), fallbackRangeM)
    }
    .sortedWith(compareBy({ it.clamped }, { it.distanceM }, { it.name.lowercase() }))

/** Maps the per-peer no-direction entries keyed by userId hex. */
fun mapRadar6List(
    entries: Map<String, Radar6Plot.ListEntry>,
    names: Map<String, String> = emptyMap(),
): List<Radar6ListEntry> = entries.entries
    .map { (peerIdHex, entry) -> entry.toRadar6ListEntry(peerIdHex, names[peerIdHex].orEmpty()) }
    .sortedBy { it.name.lowercase() }

/**
 * Display-only conversion back to the pure model type [org.linkup.app.ui.RadarCanvasView] draws.
 * The r6 canvas path reads only the geometry/label fields; the `own`/`peer` smoothed fixes are
 * never rendered there, so they are filled from the halo (u = sqrt(a^2 + b^2)) instead of leaking
 * raw positions into the UI layer.
 */
fun Radar6Point.toCanvasPoint(): Radar6Plot.Point {
    val accuracyM = haloM / sqrt(2.0)
    val placeholder = Radar6.SmoothedFix(
        lat = 0.0,
        lon = 0.0,
        accuracyM = accuracyM,
        samples = 0,
        reset = false,
    )
    return Radar6Plot.Point(
        bearingDeg = bearingDeg,
        // F2: the canvas must be able to hide the bearing; dropping this flag would make every
        // point (including an RSSI override with no direction) draw at a made-up angle.
        bearingKnown = bearingKnown,
        distanceM = distanceM,
        trueDistanceM = trueDistanceM,
        haloM = haloM,
        label = label,
        labelKind = labelKind,
        clamped = clamped,
        rangeM = rangeM,
        rssiOverride = rssiOverride,
        own = placeholder,
        peer = placeholder,
    )
}

/** Canvas-ready points keyed by userId hex (what `RadarCanvasView.updateRadar6` expects). */
fun Radar6RadarData.canvasPoints(): Map<String, Radar6Plot.Point> =
    points.associate { it.peerIdHex to it.toCanvasPoint() }
