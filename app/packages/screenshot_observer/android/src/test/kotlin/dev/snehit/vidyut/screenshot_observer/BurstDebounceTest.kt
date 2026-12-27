package dev.snehit.vidyut.screenshot_observer

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class BurstDebounceTest {
    private fun debounce() =
        BurstDebounce(quietMs = 500, maxWaitMs = 1500, quickMs = 100, quickLimit = 3)

    @Test
    fun looksQuicklyAfterAChangeButNotForEveryChange() {
        val debounce = debounce()

        assertEquals(100L, debounce.scheduleQuick())
        assertNull("one is already on its way", debounce.scheduleQuick())
        debounce.onQuickQuery()

        // The row was still pending; its flip gets a quick look of its own.
        assertEquals(100L, debounce.scheduleQuick())
        debounce.onQuickQuery()
        assertEquals(100L, debounce.scheduleQuick())
        debounce.onQuickQuery()
        assertNull("a long burst waits for the settled query", debounce.scheduleQuick())

        debounce.onQuery()
        assertEquals(100L, debounce.scheduleQuick())
    }

    @Test
    fun waitsForQuietAfterEachChange() {
        val debounce = debounce()

        assertEquals(500, debounce.onChange(1_000))
        assertEquals(500, debounce.onChange(1_300))
        debounce.onQuery()
        assertEquals(500, debounce.onChange(9_000))
    }

    @Test
    fun aSteadyStreamCannotPutTheQueryOff() {
        val debounce = debounce()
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
