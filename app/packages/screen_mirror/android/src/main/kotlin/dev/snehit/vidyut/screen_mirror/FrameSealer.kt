package dev.snehit.vidyut.screen_mirror

import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Seals frames in order with the stream key (ADR 0030): AES-256-GCM under a
 * nonce of four zero bytes and a 64-bit big-endian record counter from 0.
 *
 * One buffer is reused for every frame, so a steady stream allocates nothing
 * here. It is only valid until the next [seal].
 */
internal class FrameSealer(key: ByteArray, private val headroom: Int) {
    private val cipher = Cipher.getInstance("AES/GCM/NoPadding")
    private val secret = SecretKeySpec(key, "AES")
    private val nonce = ByteArray(12)
    private var counter = 0L

    /** The last sealed frame starts at [headroom]; the bytes before it are free. */
    var buffer = ByteArray(headroom + 64 * 1024)
        private set

    /** Seals [plaintext] into [buffer] and returns the sealed length. */
    fun seal(plaintext: ByteArray): Int {
        val needed = headroom + plaintext.size + TAG_BYTES
        if (buffer.size < needed) buffer = ByteArray(needed + needed / 2)
        for (i in 0 until 8) nonce[4 + i] = (counter ushr (56 - 8 * i)).toByte()
        cipher.init(Cipher.ENCRYPT_MODE, secret, GCMParameterSpec(8 * TAG_BYTES, nonce))
        val sealed = cipher.doFinal(plaintext, 0, plaintext.size, buffer, headroom)
        counter += 1
        return sealed
    }

    private companion object {
        const val TAG_BYTES = 16
    }
}
