package dev.snehit.vidyut.vidyut_files

import java.io.Closeable

/** Random access to one open source. */
internal interface SourceReader : Closeable {
    /** Returns fewer bytes than [length] only at the end of the source. */
    fun readAt(offset: Long, length: Int): ByteArray
}

/**
 * Keeps recently read sources open between chunk reads.
 *
 * Opening a source goes through its provider, and a cloud provider may talk to
 * its account first, so a transfer must not pay for that once per chunk. Not
 * thread-safe: one thread owns the readers.
 */
internal class SourceSessions(
    private val open: (reference: String) -> SourceReader,
    private val now: () -> Long,
) : Closeable {
    private class Session(val reader: SourceReader, var usedAt: Long)

    private val sessions = LinkedHashMap<String, Session>(4, 0.75f, true)

    fun readAt(reference: String, offset: Long, length: Int): ByteArray {
        val held = sessions[reference]
        if (held != null) {
            held.usedAt = now()
            try {
                return held.reader.readAt(offset, length)
            } catch (_: Exception) {
                // The provider may have died since the last read. Only a
                // failure on a fresh descriptor is the source's own.
                close(reference)
            }
        }
        val reader = open(reference)
        sessions[reference] = Session(reader, now())
        if (sessions.size > MAX_OPEN) close(sessions.keys.first())
        try {
            return reader.readAt(offset, length)
        } catch (error: Exception) {
            close(reference)
            throw error
        }
    }

    fun close(reference: String) {
        sessions.remove(reference)?.reader?.closeQuietly()
    }

    /** Closes readers idle for [IDLE_MS]. Returns whether any stay open. */
    fun closeIdle(): Boolean {
        val cutoff = now() - IDLE_MS
        sessions.entries.filter { it.value.usedAt <= cutoff }.forEach { close(it.key) }
        return sessions.isNotEmpty()
    }

    override fun close() {
        sessions.keys.toList().forEach(::close)
    }

    companion object {
        const val MAX_OPEN = 4
        const val IDLE_MS = 5_000L
    }
}

internal fun Closeable.closeQuietly() {
    try {
        close()
    } catch (_: Exception) {
        // Nothing left to release.
    }
}
