package dev.snehit.vidyut.vidyut_files

import java.io.ByteArrayInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.InputStream
import java.security.MessageDigest
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import javax.crypto.Cipher
import javax.crypto.spec.SecretKeySpec
import kotlin.concurrent.thread
import kotlin.random.Random
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class StageStoreTest {
    @get:Rule
    val temp = TemporaryFolder()

    private val secret = SecretKeySpec(ByteArray(32) { it.toByte() }, "AES")
    private val directory by lazy { File(temp.root, "stages") }
    private val store by lazy { StageStore(directory) { secret } }
    private val content = Random(7).nextBytes(3 * StageStore.BLOCK_BYTES + 12_345)

    /** A provider pipe: never more than [step] bytes per read. */
    private class Dribble(bytes: ByteArray, private val step: Int) : InputStream() {
        private val inner = ByteArrayInputStream(bytes)
        override fun read(): Int = inner.read()
        override fun read(buffer: ByteArray, offset: Int, length: Int): Int =
            inner.read(buffer, offset, minOf(length, step))
    }

    private fun sha256(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes).toHex()

    @Test
    fun readsBackAnyRange() {
        val staged = store.write(ByteArrayInputStream(content), Long.MAX_VALUE) { false }

        assertEquals(content.size.toLong(), staged.size)
        assertEquals(sha256(content), staged.sha256)
        assertEquals(sha256(content), store.hash(staged.reference) { false })
        store.open(staged.reference).use { stage ->
            assertEquals(content.size.toLong(), stage.size)
            val random = Random(3)
            repeat(50) {
                val from = random.nextInt(content.size)
                val length = random.nextInt(1, 2 * StageStore.BLOCK_BYTES)
                assertArrayEquals(
                    content.copyOfRange(from, minOf(content.size, from + length)),
                    stage.readAt(from.toLong(), length),
                )
            }
            assertEquals(0, stage.readAt(content.size.toLong(), 10).size)
        }
    }

    @Test
    fun fillsBlocksFromASlowPipe() {
        val staged = store.write(Dribble(content, 8 * 1024), Long.MAX_VALUE) { false }

        val id = staged.reference.removePrefix(StageStore.PREFIX)
        assertEquals("one index entry per block", 4 * 16L, File(directory, "$id.index").length())
        assertEquals(sha256(content), store.hash(staged.reference) { false })
    }

    @Test
    fun readsAnEmptyStage() {
        val staged = store.write(ByteArrayInputStream(ByteArray(0)), 0) { false }

        assertEquals(0L, store.size(staged.reference))
        assertEquals(0, store.open(staged.reference).use { it.readAt(0, 10) }.size)
    }

    /** Stages written by 1.19 and earlier hold one block per pipe read. */
    private fun writeOldStage(id: String, step: Int): ByteArray {
        directory.mkdirs()
        val index = java.io.ByteArrayOutputStream()
        val entries = DataOutputStream(index)
        var logical = 0L
        var at = 0L
        DataOutputStream(File(directory, id).outputStream()).use { output ->
            content.toList().chunked(step).forEach { part ->
                val cipher = Cipher.getInstance(StageStore.TRANSFORMATION)
                cipher.init(Cipher.ENCRYPT_MODE, secret)
                val sealed = cipher.doFinal(part.toByteArray())
                entries.writeLong(logical)
                entries.writeLong(at)
                output.writeInt(part.size)
                output.write(cipher.iv)
                output.writeInt(sealed.size)
                output.write(sealed)
                logical += part.size
                at += 20 + sealed.size
            }
        }
        return index.toByteArray()
    }

    @Test
    fun readsStagesFromOlderVersions() {
        val id = "00000000-0000-0000-0000-000000000001"
        val index = writeOldStage(id, 60_000)
        val indexFile = File(directory, "$id.index")
        // Whole, missing, and cut short by a crash.
        for (bytes in listOf(index, null, index.copyOf(index.size - 24))) {
            if (bytes == null) indexFile.delete() else indexFile.writeBytes(bytes)
            store.open("stage:$id").use { stage ->
                assertEquals(content.size.toLong(), stage.size)
                assertArrayEquals(
                    content.copyOfRange(50_000, 450_000),
                    stage.readAt(50_000, 400_000),
                )
            }
        }
    }

    @Test
    fun refusesAChangedStage() {
        val staged = store.write(ByteArrayInputStream(content), Long.MAX_VALUE) { false }
        val file = File(directory, staged.reference.removePrefix(StageStore.PREFIX))
        file.writeBytes(file.readBytes().also { it[100] = (it[100] + 1).toByte() })

        store.open(staged.reference).use { stage ->
            assertThrows(Exception::class.java) { stage.readAt(0, 10) }
        }
    }

    @Test
    fun deletingAnAbsentStageIsNotAnError() {
        val staged = store.write(ByteArrayInputStream(content), Long.MAX_VALUE) { false }
        store.delete(staged.reference)
        store.delete(staged.reference)

        assertEquals(emptyList<String>(), directory.list().orEmpty().toList())
    }

    @Test
    fun leavesNothingBehindWhenCancelledOrTooLarge() {
        var reads = 0
        assertThrows(IllegalStateException::class.java) {
            store.write(Dribble(content, 8 * 1024), Long.MAX_VALUE) { ++reads > 40 }
        }
        assertThrows(IllegalStateException::class.java) {
            store.write(ByteArrayInputStream(content), content.size - 1L) { false }
        }

        assertEquals(emptyList<String>(), directory.list().orEmpty().toList())
    }

    @Test
    fun aSecondEngineDoesNotDeleteTheStageBeingWritten() {
        directory.mkdirs()
        val leftover = File(directory, "old.partial").apply { writeText("x") }
        store.clearLeftovers()
        assertTrue(!leftover.exists())

        val started = CountDownLatch(1)
        val resume = CountDownLatch(1)
        val source = object : InputStream() {
            private val inner = ByteArrayInputStream(content)
            override fun read(): Int = inner.read()
            override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
                started.countDown()
                resume.await(10, TimeUnit.SECONDS)
                return inner.read(buffer, offset, length)
            }
        }
        var staged: Result<StagedSource>? = null
        val writer = thread { staged = runCatching { store.write(source, Long.MAX_VALUE) { false } } }
        assertTrue(started.await(10, TimeUnit.SECONDS))
        // The app opens while the service stages.
        store.clearLeftovers()
        resume.countDown()
        writer.join(10_000)

        assertEquals(sha256(content), store.hash(staged!!.getOrThrow().reference) { false })
    }
}
