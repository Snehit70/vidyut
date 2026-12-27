package dev.snehit.vidyut.screen_mirror

import java.io.DataInputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.MessageDigest
import java.util.Base64
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import kotlin.random.Random
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class MirrorSocketTest {
    private val server = ServerSocket(0, 1, InetAddress.getLoopbackAddress()).apply { receiveBufferSize = 8 * 1024 }
    private val closed = CompletableFuture<String>()
    private val client = MirrorSocket("ws://127.0.0.1:${server.localPort}/screen/v1/abc") { closed.complete(it) }

    @After
    fun tearDown() {
        client.close()
        server.close()
    }

    private fun connect(): Socket {
        val accepted = CompletableFuture<Socket>()
        thread {
            val socket = server.accept()
            val lines = generateSequence { readLine(socket) }.takeWhile { it.isNotEmpty() }.toList()
            val key = lines.first { it.startsWith("Sec-WebSocket-Key: ") }.substringAfter(": ")
            val accept = Base64.getEncoder().encodeToString(
                MessageDigest.getInstance("SHA-1")
                    .digest((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").toByteArray()),
            )
            socket.getOutputStream().write(
                "HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: $accept\r\n\r\n".toByteArray(),
            )
            accepted.complete(socket)
        }
        client.connect(5_000)
        return accepted.get(5, TimeUnit.SECONDS)
    }

    private fun readLine(socket: Socket): String {
        val line = StringBuilder()
        while (true) {
            val value = socket.getInputStream().read()
            if (value < 0 || value == '\n'.code) return line.toString().trimEnd('\r')
            line.append(value.toChar())
        }
    }

    /** Reads one client frame; returns its opcode and unmasked payload. */
    private fun readFrame(input: DataInputStream): Pair<Int, ByteArray> {
        val opcode = input.readUnsignedByte()
        assertTrue("one whole message", opcode and 0x80 != 0)
        val second = input.readUnsignedByte()
        assertTrue("masked", second and 0x80 != 0)
        val length = when (val short = second and 0x7F) {
            126 -> input.readUnsignedShort()
            127 -> input.readLong().toInt()
            else -> short
        }
        val mask = ByteArray(4).also(input::readFully)
        val payload = ByteArray(length).also(input::readFully)
        for (i in payload.indices) payload[i] = (payload[i].toInt() xor mask[i % 4].toInt()).toByte()
        return (opcode and 0x0F) to payload
    }

    @Test
    fun framesEveryLengthForm() {
        val input = DataInputStream(connect().getInputStream())
        for (size in listOf(0, 1, 125, 126, 65_535, 65_536, 300_000)) {
            val payload = Random(size).nextBytes(size)
            // Longer than the message, as a reused buffer is.
            val frame = ByteArray(MirrorSocket.HEADROOM + size + 100)
            payload.copyInto(frame, MirrorSocket.HEADROOM)
            val sending = thread { client.sendBinary(frame, size) }

            val (opcode, received) = readFrame(input)
            sending.join()
            assertEquals(2, opcode)
            assertArrayEquals(payload, received)
        }
    }

    @Test
    fun answersPings() {
        val socket = connect()
        val input = DataInputStream(socket.getInputStream())
        socket.getOutputStream().write(byteArrayOf(0x89.toByte(), 3, 1, 2, 3))

        val (opcode, payload) = readFrame(input)
        assertEquals(0xA, opcode)
        assertArrayEquals(byteArrayOf(1, 2, 3), payload)
    }

    @Test
    fun saysGoodbye() {
        val input = DataInputStream(connect().getInputStream())
        client.close()

        assertEquals(8, readFrame(input).first)
        assertEquals("phone_stopped", closed.get(5, TimeUnit.SECONDS))
    }

    @Test
    fun reportsALaptopThatStoppedReading() {
        connect()
        assertEquals(0L, client.stalledMs)
        val sender = thread {
            runCatching {
                while (true) client.sendBinary(ByteArray(MirrorSocket.HEADROOM + 256 * 1024), 256 * 1024)
            }
        }
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(10)
        while (client.stalledMs < 300 && System.nanoTime() < deadline) Thread.sleep(20)

        assertTrue("stalled for ${client.stalledMs} ms", client.stalledMs >= 300)
        // Closing must not wait for the stuck write.
        client.close()
        sender.join(5_000)
        assertTrue(!sender.isAlive)
        assertEquals(0L, client.stalledMs)
    }
}
