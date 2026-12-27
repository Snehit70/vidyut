package dev.snehit.vidyut.screen_mirror

import java.nio.ByteBuffer
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import kotlin.random.Random
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertSame
import org.junit.Test

class FrameSealerTest {
    private val key = ByteArray(32) { (it * 3).toByte() }

    /** What the relay does with record [counter] (ADR 0030). */
    private fun open(counter: Long, sealed: ByteArray): ByteArray {
        val nonce = ByteBuffer.allocate(12).putInt(0).putLong(counter).array()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce))
        return cipher.doFinal(sealed)
    }

    @Test
    fun sealsEachFrameUnderTheNextCounter() {
        val sealer = FrameSealer(key, 14)
        // Grows past the first buffer and then shrinks again.
        listOf(10, 200_000, 0, 300, 400_000, 1).forEachIndexed { counter, size ->
            val frame = Random(counter).nextBytes(size)
            val length = sealer.seal(frame)

            assertArrayEquals(
                frame,
                open(counter.toLong(), sealer.buffer.copyOfRange(14, 14 + length)),
            )
        }
    }

    @Test
    fun reusesItsBuffer() {
        val sealer = FrameSealer(key, 14)
        sealer.seal(ByteArray(30_000))
        val buffer = sealer.buffer
        sealer.seal(ByteArray(40_000))

        assertSame(buffer, sealer.buffer)
    }
}
