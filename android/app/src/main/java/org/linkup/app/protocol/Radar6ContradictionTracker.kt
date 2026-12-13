package org.linkup.app.protocol

/**
 * RADAR-PRECISION F1 (5151407c, LOC-FUSE §9): the per-friend hysteresis store.
 *
 * "Hysteresis per friend, one step per radar tick (`rssiContradictionStep`): enter after 2
 * consecutive contradicted ticks, stay while the last contradiction is ≤ 10 s old."
 *
 * The state must survive **between** frames: a single rebound of the RSSI (a body in the way, a
 * burst of multipath) used to hand control back to the wrong indoor GPS on the very next frame,
 * which is the 27–54 flaps per hour the field log showed. So the caller steps this store once per
 * radar tick on the *instantaneous* rule ([Radar6.rssiContradictsGps] over the same GPS distance
 * the plot uses) and then hands [active] to [Radar6.plotR6] / [LocFuse.plotR6Fused] as
 * `rssiContradicted`.
 *
 * Mirrors iOS `AppState.radar6StepContradictions` + `radar6Contradiction`: the map is rebuilt on
 * every tick, so a friend that is no longer paired can never keep a stale "contradicted" flag alive.
 * Pure Kotlin, RAM only, unit-tested; no Android types.
 */
class Radar6ContradictionTracker {

    private var states: Map<String, Radar6.RssiContradictionState> = emptyMap()

    /**
     * One radar tick. [instant] maps peer id hex → the instantaneous F1 rule for this tick
     * ([Radar6.rssiContradictsGps]). Friends missing from [instant] are dropped (they are no longer
     * plotted), which is the same pruning iOS gets by rebuilding its dictionary.
     *
     * @return peer id hex → the held `active` state the plot must use for this tick.
     */
    fun step(now: Long, instant: Map<String, Boolean>): Map<String, Boolean> {
        val next = HashMap<String, Radar6.RssiContradictionState>(instant.size)
        for ((peerIdHex, contradicted) in instant) {
            next[peerIdHex] = Radar6.rssiContradictionStep(states[peerIdHex], now, contradicted)
        }
        states = next
        return next.mapValues { it.value.active }
    }

    /** The held state for one friend; false when it was not stepped (or was pruned) last tick. */
    fun active(peerIdHex: String): Boolean = states[peerIdHex]?.active == true

    /** Read-only view for tests and diagnostics. */
    fun snapshot(): Map<String, Radar6.RssiContradictionState> = states
}
