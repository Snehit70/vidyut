package dev.snehit.vidyut.screenshot_observer

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class BurstDebounceTest {
    @Test
    fun waitsForQuietAfterEachChange() {
        val debounce = BurstDebounce(quietMs = 500, maxWaitMs = 1500)

        assertEquals(500, debounce.onChange(1_000))
        assertEquals(500, debounce.onChange(1_300))
        debounce.onQuery()
        assertEquals(500, debounce.onChange(9_000))
    }

    @Test
    fun aSteadyStreamCannotPutTheQueryOff() {
        val debounce = BurstDebounce(quietMs = 500, maxWaitMs = 1500)
        var latest = 0L
        // A change every 100 ms for a minute.
        for (now in 0L until 60_000L step 100) {
            val queryAt = now + debounce.onChange(now)
            if (queryAt == now) {
                assertTrue("gap ${now - latest}", now - latest <= 1_600)
                latest = now
                debounce.onQuery()
            }
        }
        assertTrue(latest > 58_000)
    }
}
