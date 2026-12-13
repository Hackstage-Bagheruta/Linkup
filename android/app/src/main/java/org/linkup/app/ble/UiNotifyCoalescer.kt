package org.linkup.app.ble

/**
 * BUGHUNT-2 (BH2-05): collapses a flood of `notifyUi()` calls into at most one pending UI render.
 *
 * `LinkUpBleService.notifyUi()` is invoked from the GATT worker thread, from the `LinkUpBleClient`
 * handler thread and from the main thread — once per received frame, once per accepted LOC, and
 * **once per log line** (`appendLog` ends with `notifyUi()`). `MainActivity.onStateChanged()` does
 * `runOnUiThread { renderState() }`, so the cost is a full state render per line. Because the frame
 * rate is set by whoever is nearby, a hostile or merely busy crowd can pin the main thread: the
 * relay then competes with its own UI for the very thread that has to service the foreground
 * notification and the location ticks.
 *
 * The coalescer keeps the "latest state wins" semantics (listeners read a snapshot, they do not
 * consume events) while making the render rate the *renderer's* problem, not the radio's.
 *
 * Usage: `if (coalescer.tryBegin()) { post { coalescer.end(); render() } }`.
 */
internal class UiNotifyCoalescer {
    @Volatile
    private var pending: Boolean = false

    /** @return true when the caller won the right to post a render; false when one is already queued. */
    fun tryBegin(): Boolean {
        if (pending) return false
        synchronized(this) {
            if (pending) return false
            pending = true
            return true
        }
    }

    /** Marks the queued render as delivered, so the next change schedules a new one. */
    fun end() {
        synchronized(this) {
            pending = false
        }
    }

    /** True when a render is queued but not yet delivered (exposed for diagnostics and tests). */
    fun isPending(): Boolean = pending
}
