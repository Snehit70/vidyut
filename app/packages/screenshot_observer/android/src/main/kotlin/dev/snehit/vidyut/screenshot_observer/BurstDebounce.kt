package dev.snehit.vidyut.screenshot_observer

/**
 * Collapses a burst of changes into one query, [quietMs] after the last one
 * but never later than [maxWaitMs] after the first. Without that cap a steady
 * stream of new images, such as a gallery sync, would put the query off until
 * the screenshot had left the query window.
 */
internal class BurstDebounce(private val quietMs: Long, private val maxWaitMs: Long) {
    private var burstStartedAt: Long? = null

    /** Records a change at [now]; returns how long to wait before the query. */
    fun onChange(now: Long): Long {
        val startedAt = burstStartedAt ?: now.also { burstStartedAt = it }
        return minOf(quietMs, startedAt + maxWaitMs - now).coerceAtLeast(0)
    }

    fun onQuery() {
        burstStartedAt = null
    }
}
