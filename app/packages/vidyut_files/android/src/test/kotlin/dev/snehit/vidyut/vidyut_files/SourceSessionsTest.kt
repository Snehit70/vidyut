package dev.snehit.vidyut.vidyut_files

import java.io.IOException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class SourceSessionsTest {
    private inner class Reader(val name: String) : SourceReader {
        var closed = false
        override fun readAt(offset: Long, length: Int): ByteArray {
            if (this in broken) throw IOException("dead provider")
            return ByteArray(length)
        }
        override fun close() {
            closed = true
        }
    }

    private val opened = mutableListOf<Reader>()
    private val broken = mutableSetOf<Reader>()
    private var now = 0L
    private val sessions = SourceSessions({ Reader(it).also(opened::add) }, { now })

    @Test
    fun opensASourceOnceForAllItsChunks() {
        repeat(100) { sessions.readAt("a", it * 10L, 10) }

        assertEquals(1, opened.size)
    }

    @Test
    fun closesReadersThatWentIdle() {
        sessions.readAt("a", 0, 1)
        now = 3_000
        sessions.readAt("b", 0, 1)
        now = SourceSessions.IDLE_MS

        assertTrue(sessions.closeIdle())
        assertEquals(listOf(true, false), opened.map { it.closed })
        now += SourceSessions.IDLE_MS
        assertFalse(sessions.closeIdle())
        assertTrue(opened.all { it.closed })
    }

    @Test
    fun reopensAfterAHeldDescriptorDies() {
        sessions.readAt("a", 0, 1)
        broken += opened.single()

        assertEquals(1, sessions.readAt("a", 0, 1).size)
        assertEquals(listOf(true, false), opened.map { it.closed })
    }

    @Test
    fun reportsAFailureOnAFreshDescriptor() {
        val failing = object : SourceReader {
            var closed = false
            override fun readAt(offset: Long, length: Int) = throw IOException("gone")
            override fun close() {
                closed = true
            }
        }
        val sessions = SourceSessions({ failing }, { 0 })

        assertThrows(IOException::class.java) { sessions.readAt("a", 0, 1) }
        assertTrue(failing.closed)
    }

    @Test
    fun keepsOnlyAFewOpenAndClosesAllAtTheEnd() {
        for (name in listOf("a", "b", "c", "d")) sessions.readAt(name, 0, 1)
        sessions.readAt("a", 0, 1)
        sessions.readAt("e", 0, 1)

        assertEquals(listOf("b"), opened.filter { it.closed }.map { it.name })
        sessions.close()
        assertTrue(opened.all { it.closed })
    }
}
