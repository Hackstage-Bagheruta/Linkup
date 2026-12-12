package org.linkup.app.ble

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

class Audit6OverflowAndShutdownTest {

    @Test
    fun overflowProbeLimiterCapsConcurrentAndPerMinuteProbes() {
        val limiter = IosOverflowProbeLimiter(
            maxProbesPerMinute = 3,
            maxConcurrentProbes = 1,
            windowMs = 60_000L,
        )

        // Concurrent cap: 1 active probe blocks additional overflow probes.
        assertFalse(limiter.tryAcquire(nowMs = 1_000L, activeOverflowCount = 1))

        // 3 probes in the 60s window succeed when activeOverflowCount == 0.
        assertTrue(limiter.tryAcquire(nowMs = 1_000L, activeOverflowCount = 0))
        assertTrue(limiter.tryAcquire(nowMs = 2_000L, activeOverflowCount = 0))
        assertTrue(limiter.tryAcquire(nowMs = 3_000L, activeOverflowCount = 0))

        // 4th probe within the same minute is rejected.
        assertFalse(limiter.tryAcquire(nowMs = 30_000L, activeOverflowCount = 0))

        // After oldest probe ages past 60s, a new probe is allowed.
        assertTrue(limiter.tryAcquire(nowMs = 61_000L, activeOverflowCount = 0))
        assertFalse(limiter.tryAcquire(nowMs = 61_500L, activeOverflowCount = 0))
    }

    @Test
    fun executeSafeAfterShutdownReturnsFalseWithoutThrowing() {
        val executor = Executors.newSingleThreadExecutor()
        val ranBeforeShutdown = AtomicBoolean(false)
        assertTrue(executor.executeSafe { ranBeforeShutdown.set(true) })

        executor.shutdownNow()

        val ranAfterShutdown = AtomicBoolean(false)
        assertFalse(executor.executeSafe { ranAfterShutdown.set(true) })
        assertFalse(ranAfterShutdown.get())
    }
}
