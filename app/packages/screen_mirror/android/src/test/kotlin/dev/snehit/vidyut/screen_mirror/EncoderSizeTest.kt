package dev.snehit.vidyut.screen_mirror

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class EncoderSizeTest {
    private val size = EncoderSize(864, 1920, 420)

    @Test
    fun `the default rate keeps the bits it had`() {
        assertEquals(864 * 1920 * 6, size.bitRate(30))
    }

    @Test
    fun `more frames get more bits, but fewer each`() {
        assertTrue(size.bitRate(60) > size.bitRate(30))
        assertTrue(size.bitRate(60) < size.bitRate(30) * 2)
        assertEquals(size.bitRate(30) * 2, size.bitRate(120))
    }
}
