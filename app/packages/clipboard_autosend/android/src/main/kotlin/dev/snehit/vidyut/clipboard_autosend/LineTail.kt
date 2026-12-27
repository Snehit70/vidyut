package dev.snehit.vidyut.clipboard_autosend

import java.util.concurrent.TimeUnit

/**
 * Runs a long-lived command and hands over each line it prints.
 *
 * Android may kill a child process at any time (the phantom process killer,
 * logd restarting), so a command that ends after running for a while is
 * started again. One that ends soon after its start was refused rather than
 * killed: starting it again could put Android's log-access prompt in front of
 * the user over and over, so that calls [onGaveUp] instead.
 */
internal class LineTail(
    private val command: () -> List<String>,
    private val onLine: (String) -> Unit,
    private val onLog: (String) -> Unit,
    private val onGaveUp: (LineTail) -> Unit,
    private val healthyRunMs: Long = 60_000L,
    private val restartDelayMs: Long = 1_000L,
) {
    private val lock = Any()

    @Volatile
    private var stopped = false
    private var process: Process? = null
    private val thread = Thread(::run, "vidyut-clipboard-autosend-logcat").apply { isDaemon = true }

    fun start() = thread.start()

    /** Ends the command. Does not wait for the thread, which may be mid-line. */
    fun stop() {
        synchronized(lock) {
            stopped = true
            process?.destroy()
        }
        thread.interrupt()
    }

    private fun run() {
        while (!stopped) {
            val startedAt = System.nanoTime()
            val problem = try {
                readUntilEnd()
                "exited"
            } catch (error: Exception) {
                error.message ?: error.javaClass.simpleName
            }
            if (stopped) return
            val ranMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - startedAt)
            if (ranMs < healthyRunMs) {
                onLog("Clipboard auto-send logcat reader ended after $ranMs ms: $problem")
                onGaveUp(this)
                return
            }
            onLog("Clipboard auto-send logcat reader ended ($problem); starting it again.")
            try {
                Thread.sleep(restartDelayMs)
            } catch (_: InterruptedException) {
                // stop() asked us to exit.
            }
        }
    }

    private fun readUntilEnd() {
        val current = ProcessBuilder(command()).redirectErrorStream(true).start()
        // Under the lock, so a stop() that came first still ends the process.
        synchronized(lock) {
            if (stopped) {
                current.destroy()
                return
            }
            process = current
        }
        try {
            current.inputStream.bufferedReader().use { reader ->
                while (!stopped) onLine(reader.readLine() ?: break)
            }
        } finally {
            current.destroy()
            synchronized(lock) { process = null }
        }
    }
}
