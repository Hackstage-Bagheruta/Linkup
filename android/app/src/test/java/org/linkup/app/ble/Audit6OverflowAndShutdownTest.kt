package org.linkup.app.ble

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

class Audit6OverflowAndShutdownTest {

    @Test
    fun defaultOverflowProbeLimiterCapsAtSixPerMinuteAndOneConcurrent() {
        val limiter = IosOverflowProbeLimiter()

        // Concurrent cap: 1 active probe blocks additional overflow probes.
        assertFalse(limiter.tryAcquire(nowMs = 1_000L, activeOverflowCount = 1))

        // Default 6 probes per 60s window succeed when activeOverflowCount == 0.
        for (i in 0 until 6) {
            assertTrue("probe $i should succeed", limiter.tryAcquire(nowMs = 1_000L + i * 100L, activeOverflowCount = 0))
        }

        // 7th probe within the same minute is rejected.
        assertFalse(limiter.tryAcquire(nowMs = 30_000L, activeOverflowCount = 0))

        // After oldest probe ages past 60s, a new probe is allowed.
        assertTrue(limiter.tryAcquire(nowMs = 61_000L, activeOverflowCount = 0))
        assertFalse(limiter.tryAcquire(nowMs = 61_050L, activeOverflowCount = 0))
    }

    @Test
    fun executeSafeAfterShutdownReturnsFalseWithoutThrowing() {
        val executor = Executors.newSingleThreadExecutor()
        val ranBeforeLatch = CountDownLatch(1)
        val ranBeforeShutdown = AtomicBoolean(false)
        assertTrue(
            executor.executeSafe {
                ranBeforeShutdown.set(true)
                ranBeforeLatch.countDown()
            },
        )
        assertTrue(ranBeforeLatch.await(2, TimeUnit.SECONDS))
        assertTrue(ranBeforeShutdown.get())

        executor.shutdownNow()

        val ranAfterShutdown = AtomicBoolean(false)
        assertFalse(executor.executeSafe { ranAfterShutdown.set(true) })
        assertFalse(ranAfterShutdown.get())
    }
}
