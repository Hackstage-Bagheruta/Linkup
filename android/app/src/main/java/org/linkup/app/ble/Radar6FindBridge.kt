package org.linkup.app.ble

import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.Radar6
import org.linkup.app.protocol.Radar6FindController
import org.linkup.app.protocol.Radar6Plot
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
    val distanceM: Double,
    val trueDistanceM: Double,
    val haloM: Double,
    val label: String,
    val labelKind: String,
    val clamped: Boolean,
    val rangeM: Int,
    /** LOC-FUSE: methods that make up the fix, e.g. "GPS · NET · RSSI" (empty = none named). */
    val sources: String = "",
    /** LOC-FUSE: the methods do not corroborate each other -> present the fix as imprecise. */
    val conflict: Boolean = false,
)

data class Radar6ListEntry(
    val peerIdHex: String,
    val name: String,
    val rssiDistanceM: Double?,
    val label: String,
    /** LOC-FUSE: methods that were consulted (empty when the friend has no usable method). */
    val sources: String = "",
    val conflict: Boolean = false,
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
    /** Latest filtered BLE RSSI (dBm) for the found friend; feeds the body-turn estimate. */
    val rssiDbm: Int? = null,
    /** LOC-FUSE: methods behind the fix, e.g. "GPS · NET · RSSI". */
    val sources: String = "",
    /** LOC-FUSE: methods disagree -> the UI shows the imprecise-location hint. */
    val conflict: Boolean = false,
)

data class Radar6RadarData(
    val points: List<Radar6Point>,
    val nearbyNoDirection: List<Radar6ListEntry>,
    val rangeM: Int,
)

interface Radar6FindBridge {
    /** Opens a Find session for [peerId] (REQ cadence + high-accuracy GPS live in the service). */
    fun startRadar6Find(peerId: Bytes8)

    /** Ends the Find session; the UI hides its overlay. */
    fun stopRadar6Find()

    /** Current r6 radar for [nowSec], or null while the bridge has nothing to draw yet. */
    fun radar6RadarData(nowSec: Long): Radar6RadarData?

    /** Current Find session state, or null when no session is active. */
    fun radar6FindSnapshot(): Radar6FindSnapshot?
}

// ---------------------------------------------------------------------------------------------
// Pure mapping helpers (no Android, no service): shared by the Activity and Radar6UiMappingTest.

/** r6 model point -> UI DTO. [name] comes from the peer registry; range falls back to the radar zoom. */
fun Radar6Plot.Point.toRadar6Point(
    peerIdHex: String,
    name: String,
    fallbackRangeM: Int = Radar6.RANGES_M.first(),
    sources: String = "",
    conflict: Boolean = false,
): Radar6Point = Radar6Point(
    peerIdHex = peerIdHex,
    name = name,
    bearingDeg = bearingDeg,
    distanceM = distanceM,
    trueDistanceM = trueDistanceM,
    haloM = haloM,
    label = label,
    labelKind = labelKind,
    clamped = clamped,
    rangeM = rangeM ?: fallbackRangeM,
    sources = sources,
    conflict = conflict,
)

/** r6 list entry -> UI DTO (no direction, so no bearing/halo). */
fun Radar6Plot.ListEntry.toRadar6ListEntry(
    peerIdHex: String,
    name: String,
    sources: String = "",
    conflict: Boolean = false,
): Radar6ListEntry =
    Radar6ListEntry(
        peerIdHex = peerIdHex,
        name = name,
        rssiDistanceM = distanceM,
        label = label,
        sources = sources,
        conflict = conflict,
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
        distanceM = distanceM,
        trueDistanceM = trueDistanceM,
        haloM = haloM,
        label = label,
        labelKind = labelKind,
        clamped = clamped,
        rangeM = rangeM,
        own = placeholder,
        peer = placeholder,
    )
}

/** Canvas-ready points keyed by userId hex (what `RadarCanvasView.updateRadar6` expects). */
fun Radar6RadarData.canvasPoints(): Map<String, Radar6Plot.Point> =
    points.associate { it.peerIdHex to it.toCanvasPoint() }
