package dev.snehit.vidyut.screenshot_observer

/**
 * Decides when to query after a burst of changes.
 *
 * A finished screenshot is usually visible within moments of a change, so a few
 * quick queries follow one, each after the next wait in [quickMs]. The settled
 * query then runs [quietMs] after the last change, for phones that publish the
 * row late, but never later than [maxWaitMs] after the first. Without that cap a steady stream of new
 * images, such as a gallery sync, would put it off until the screenshot had
 * left the query window. The end of [quickMs] keeps such a stream from querying
 * all the time.
 */
internal class BurstDebounce(
    private val quietMs: Long,
    private val maxWaitMs: Long,
    private val quickMs: List<Long>,
) {
    private var burstStartedAt: Long? = null
    private var quickQueries = 0
    private var quickScheduled = false

    /** Records a change at [now]; returns how long to wait before the settled query. */
    fun onChange(now: Long): Long {
        val startedAt = burstStartedAt ?: now.also { burstStartedAt = it }
        return minOf(quietMs, startedAt + maxWaitMs - now).coerceAtLeast(0)
    }

    /** How long to wait before the next quick query, or null when none is due. */
    fun scheduleQuick(): Long? {
        if (quickScheduled) return null
        val wait = quickMs.getOrNull(quickQueries) ?: return null
        quickScheduled = true
        return wait
    }

    fun onQuickQuery() {
        quickScheduled = false
        quickQueries++
    }

    /** The settled query ran, which ends the burst and any quick query with it. */
    fun onQuery() {
        burstStartedAt = null
        quickQueries = 0
        quickScheduled = false
    }
}
