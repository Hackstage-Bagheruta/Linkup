package org.linkup.app.ble

/**
 * RADAR-PRECISION F9 (5151407c): Android mixes raw GPS / NETWORK / PASSIVE providers on one
 * [android.location.LocationManager] listener, so a 30–60 m NETWORK fix could overwrite a fresh 5 m
 * GPS fix every couple of seconds. The radar plot then jumped by tens of metres and LOC-FUSE saw a
 * "confidently wrong" own position.
 *
 * This is the pure acceptance rule (unit-tested, no Android dependencies):
 * - order fixes by `elapsedRealtimeNanos`, never by wall clock (`Location.time`) — a late delivery
 *   of an older fix must not move the own position backwards;
 * - a non-GNSS fix may not displace a fresh precise GNSS fix;
 * - a much worse fix may not displace a fresh much better one (provider mixing in either direction);
 * - stale previous fixes are always replaceable, so a provider that dies cannot freeze the position.
 */
data class FixSample(
    val elapsedRealtimeNanos: Long,
    val fromGps: Boolean,
    val accuracyM: Float,
)

object LocationFixPolicy {
    /** A fix this accurate is "precise": a coarse non-GNSS fix must not replace it. */
    const val PRECISE_ACCURACY_M: Float = 15f

    /** A previous fix younger than this (ns) still counts as fresh while comparing quality. */
    const val FRESH_NS: Long = 10_000_000_000L

    fun shouldAccept(previous: FixSample?, next: FixSample): Boolean {
        if (!next.accuracyM.isFinite() || next.accuracyM <= 0f) return false
        if (previous == null) return true
        val prevNanos = previous.elapsedRealtimeNanos
        val nextNanos = next.elapsedRealtimeNanos
        if (prevNanos > 0L && nextNanos > 0L && nextNanos < prevNanos) return false
        val ageNs = if (prevNanos > 0L && nextNanos > 0L) nextNanos - prevNanos else 0L
        val previousFresh = ageNs in 0L..FRESH_NS
        if (!previousFresh) return true
        if (previous.fromGps && !next.fromGps && previous.accuracyM <= PRECISE_ACCURACY_M) return false
        if (next.accuracyM > previous.accuracyM * 3f + 10f) return false
        return true
    }
}
