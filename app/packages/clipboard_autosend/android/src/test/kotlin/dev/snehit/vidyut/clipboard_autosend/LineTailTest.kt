package dev.snehit.vidyut.clipboard_autosend

import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class LineTailTest {
    @get:Rule
    val temp = TemporaryFolder()

    private val lines = LinkedBlockingQueue<String>()
    private val starts = AtomicInteger()
    private val gaveUp = CountDownLatch(1)
    private var tail: LineTail? = null

    @After
    fun tearDown() {
        tail?.stop()
    }

    private fun tail(healthyRunMs: Long, script: () -> String): LineTail =
        LineTail(
            command = {
                starts.incrementAndGet()
                listOf("sh", "-c", script())
            },
            onLine = { lines.add(it) },
            onLog = {},
            onGaveUp = { gaveUp.countDown() },
            healthyRunMs = healthyRunMs,
            restartDelayMs = 10,
        ).also { tail = it }

    private fun waitFor(what: String, condition: () -> Boolean) {
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
        while (!condition()) {
            assertTrue("timed out: $what", System.nanoTime() < deadline)
            Thread.sleep(10)
        }
    }

    private fun isAlive(pid: String) = File("/proc/$pid").exists()

    @Test
    fun startsAKilledCommandAgain() {
        tail(healthyRunMs = 0) { "echo \$\$; exec sleep 60" }.start()
        val first = lines.poll(5, TimeUnit.SECONDS)!!
        ProcessBuilder("kill", "-9", first).start().waitFor()

        val second = lines.poll(5, TimeUnit.SECONDS)!!
        assertTrue(first != second)
        assertEquals(2, starts.get())
    }

    @Test
    fun givesUpOnACommandThatIsRefused() {
        tail(healthyRunMs = 60_000) { "exit 1" }.start()

        assertTrue(gaveUp.await(5, TimeUnit.SECONDS))
        Thread.sleep(100)
        assertEquals(1, starts.get())
    }

    @Test
    fun stopEndsTheProcessAndNothingFollows() {
        val running = tail(healthyRunMs = 0) { "echo \$\$; exec sleep 60" }
        running.start()
        val pid = lines.poll(5, TimeUnit.SECONDS)!!
        running.stop()

        waitFor("process to end") { !isAlive(pid) }
        assertNull(lines.poll(100, TimeUnit.MILLISECONDS))
        assertEquals(1, starts.get())
        assertEquals(1L, gaveUp.count)
    }

    @Test
    fun stopWhileStartingLeavesNoProcess() {
        val launching = CountDownLatch(1)
        val stopped = CountDownLatch(1)
        val marker = File(temp.root, "pid")
        val starting = tail(healthyRunMs = 0) {
            launching.countDown()
            // stop() interrupts this thread, so wait it out without blocking.
            while (stopped.count > 0) Thread.onSpinWait()
            "echo \$\$ > ${marker.path}; exec sleep 60"
        }
        starting.start()
        assertTrue(launching.await(5, TimeUnit.SECONDS))
        starting.stop()
        stopped.countDown()

        Thread.sleep(500)
        assertFalse(marker.exists() && isAlive(marker.readText().trim()))
        assertEquals(1, starts.get())
    }
}
