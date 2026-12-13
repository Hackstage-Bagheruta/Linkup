package org.linkup.app.ble

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * BUGHUNT-2 (BH2-05): `notifyUi()` is called from the GATT worker, the BLE handler and (via
 * `appendLog`) once per log line. Collapsing them to one queued render keeps remote traffic from
 * driving an unbounded stream of full `renderState()` calls on the main thread.
 */
class UiNotifyCoalescerTest {

    @Test
    fun onlyOneRenderIsQueuedAtATime() {
        val coalescer = UiNotifyCoalescer()
        assertTrue(coalescer.tryBegin())
        assertTrue(coalescer.isPending())
        // A frame burst (or 100 log lines) collapses while a render is already queued.
        assertFalse(coalescer.tryBegin())
        assertFalse(coalescer.tryBegin())
        coalescer.end()
        assertFalse(coalescer.isPending())
        assertTrue("a change after the render must schedule a new one", coalescer.tryBegin())
    }

    @Test
    fun endWithoutBeginIsHarmless() {
        val coalescer = UiNotifyCoalescer()
        coalescer.end()
        assertFalse(coalescer.isPending())
        assertTrue(coalescer.tryBegin())
    }
}
