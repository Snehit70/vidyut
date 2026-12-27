package dev.snehit.vidyut.vidyut_files

import java.io.BufferedOutputStream
import java.io.DataOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.InputStream
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Encrypted copies of sources that cannot be read again later (ADR 0008).
 *
 * A stage is a run of blocks: plaintext length, GCM nonce, ciphertext length,
 * ciphertext. Its `.index` file holds a (plaintext offset, file offset) pair
 * per block. A block may hold any number of bytes up to [BLOCK_BYTES].
 */
internal class StageStore(
    private val directory: File,
    private val key: () -> SecretKey,
) {
    private var leftoversCleared = false

    /**
     * Deletes stages an earlier process never finished. Every engine calls
     * this, but only the first call works: a later engine would otherwise
     * delete the files of a stage this process is still writing.
     */
    @Synchronized
    fun clearLeftovers() {
        if (leftoversCleared) return
        leftoversCleared = true
        directory.listFiles()?.forEach { file ->
            if (file.name.endsWith(".partial")) file.delete()
            if (file.name.endsWith(".index")) {
                val data = File(directory, file.name.removeSuffix(".index"))
                if (!data.isFile) file.delete()
            }
        }
    }

    fun write(
        source: InputStream,
        maximumBytes: Long,
        cancelled: () -> Boolean,
    ): StagedSource {
        clearLeftovers()
        check(directory.mkdirs() || directory.isDirectory) { "Could not create stage storage." }
        val id = UUID.randomUUID().toString()
        val partial = File(directory, "$id.partial")
        val published = File(directory, id)
        val indexPartial = File(directory, "$id.index.partial")
        val index = File(directory, "$id.index")
        val digest = MessageDigest.getInstance("SHA-256")
        var total = 0L
        var fileOffset = 0L
        val indexEntries = mutableListOf<Long>()
        try {
            writeDurably(partial) { output ->
                val secret = key()
                val cipher = Cipher.getInstance(TRANSFORMATION)
                val buffer = ByteArray(BLOCK_BYTES)
                while (true) {
                    check(!cancelled()) { "Source staging cancelled." }
                    // A provider pipe hands over 64 KB or less per read. Each
                    // block costs a round trip to the keystore, so fill it.
                    val count = fill(source, buffer, cancelled)
                    if (count == 0) break
                    indexEntries += total
                    indexEntries += fileOffset
                    total += count
                    check(total <= maximumBytes) { "Selected source exceeds the configured maximum." }
                    digest.update(buffer, 0, count)
                    cipher.init(Cipher.ENCRYPT_MODE, secret)
                    val nonce = cipher.iv
                    check(nonce.size == NONCE_BYTES) { "Unexpected GCM nonce length." }
                    val encrypted = cipher.doFinal(buffer, 0, count)
                    output.writeInt(count)
                    output.write(nonce)
                    output.writeInt(encrypted.size)
                    output.write(encrypted)
                    fileOffset += HEADER_BYTES + encrypted.size
                }
            }
            check(!cancelled()) { "Source staging cancelled." }
            writeDurably(indexPartial) { output -> indexEntries.forEach(output::writeLong) }
            check(indexPartial.renameTo(index)) { "Could not publish staged source index." }
            check(partial.renameTo(published)) { "Could not publish staged source." }
            return StagedSource("$PREFIX$id", total, digest.digest().toHex())
        } catch (error: Exception) {
            partial.delete()
            published.delete()
            indexPartial.delete()
            index.delete()
            throw error
        }
    }

    fun open(reference: String): StageReader {
        val id = stageId(reference)
        val data = File(directory, id)
        check(data.isFile) { "Managed staged source is unavailable." }
        return StageReader(data, File(directory, "$id.index"), key())
    }

    fun size(reference: String): Long = open(reference).use { it.size }

    fun hash(reference: String, cancelled: () -> Boolean): String {
        val digest = MessageDigest.getInstance("SHA-256")
        open(reference).use { stage ->
            stage.forEachBlock { bytes ->
                check(!cancelled()) { "Source hashing cancelled." }
                digest.update(bytes)
            }
        }
        return digest.digest().toHex()
    }

    /** Deletes a stage. One that is already gone is not an error. */
    fun delete(reference: String) {
        val id = stageId(reference)
        File(directory, id).delete()
        File(directory, "$id.index").delete()
    }

    private fun stageId(reference: String): String {
        val id = reference.removePrefix(PREFIX)
        require(id.matches(ID_PATTERN)) { "Invalid managed stage reference." }
        return id
    }

    /**
     * Writes and fsyncs [file]. Its rename publishes the stage, and the
     * transfer history relies on it from then on, so the bytes must not still
     * be in the page cache when the phone loses power.
     */
    private fun writeDurably(file: File, block: (DataOutputStream) -> Unit) {
        FileOutputStream(file).use { raw ->
            val output = DataOutputStream(BufferedOutputStream(raw))
            block(output)
            output.flush()
            raw.fd.sync()
        }
    }

    private fun fill(source: InputStream, buffer: ByteArray, cancelled: () -> Boolean): Int {
        var filled = 0
        while (filled < buffer.size) {
            val count = source.read(buffer, filled, buffer.size - filled)
            if (count < 0) break
            filled += count
            check(!cancelled()) { "Source staging cancelled." }
        }
        return filled
    }

    companion object {
        const val PREFIX = "stage:"
        const val BLOCK_BYTES = 256 * 1024
        internal const val NONCE_BYTES = 12
        internal const val HEADER_BYTES = 4L + NONCE_BYTES + 4L
        internal const val TRANSFORMATION = "AES/GCM/NoPadding"
        private val ID_PATTERN = Regex("[0-9a-fA-F-]{36}")
    }
}

internal class StagedSource(val reference: String, val size: Long, val sha256: String)

/** One open stage: the file, its index and the key, kept across reads. */
internal class StageReader(
    data: File,
    indexFile: File,
    private val key: SecretKey,
) : SourceReader {
    private val file = RandomAccessFile(data, "r")
    private val cipher: Cipher
    private val index: LongArray

    /** The block decrypted last, for reads that stop inside a block. */
    private var cachedBlock = -1
    private var cachedBytes = ByteArray(0)

    val size: Long

    init {
        try {
            cipher = Cipher.getInstance(StageStore.TRANSFORMATION)
            index = readIndex(indexFile)
            size = if (blocks == 0) {
                0
            } else {
                file.seek(index[index.size - 1])
                index[index.size - 2] + file.readInt()
            }
        } catch (error: Exception) {
            file.close()
            throw error
        }
    }

    private val blocks: Int get() = index.size / 2

    override fun readAt(offset: Long, length: Int): ByteArray {
        require(offset >= 0) { "Offset must be non-negative." }
        require(offset <= Long.MAX_VALUE - length) { "Source read exceeds the addressable range." }
        if (offset >= size || length == 0) return ByteArray(0)
        val output = ByteArray(minOf(length.toLong(), size - offset).toInt())
        var written = 0
        var block = blockAt(offset)
        while (written < output.size) {
            val bytes = readBlock(block)
            val from = (offset + written - index[2 * block]).toInt()
            val count = minOf(bytes.size - from, output.size - written)
            bytes.copyInto(output, written, from, from + count)
            written += count
            block++
        }
        return output
    }

    fun forEachBlock(action: (ByteArray) -> Unit) {
        for (block in 0 until blocks) action(readBlock(block))
    }

    override fun close() = file.close()

    private fun blockAt(offset: Long): Int {
        var low = 0
        var high = blocks - 1
        var selected = 0
        while (low <= high) {
            val middle = (low + high) ushr 1
            if (index[2 * middle] <= offset) {
                selected = middle
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        return selected
    }

    private fun readBlock(block: Int): ByteArray {
        if (block == cachedBlock) return cachedBytes
        file.seek(index[2 * block + 1])
        val header = ByteArray(StageStore.HEADER_BYTES.toInt()).also(file::readFully)
        val fields = ByteBuffer.wrap(header)
        val count = fields.getInt()
        val nonce = ByteArray(StageStore.NONCE_BYTES).also { fields.get(it) }
        val encrypted = ByteArray(checkedLength(fields.getInt())).also(file::readFully)
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, nonce))
        val bytes = cipher.doFinal(encrypted)
        check(bytes.size == count) { "Managed stage is corrupt." }
        cachedBlock = block
        cachedBytes = bytes
        return bytes
    }

    private fun checkedLength(length: Int): Int {
        check(length in 0..file.length()) { "Managed stage is corrupt." }
        return length
    }

    private fun readIndex(indexFile: File): LongArray {
        val bytes = if (indexFile.isFile) indexFile.readBytes() else ByteArray(0)
        if (bytes.isEmpty()) return scanIndex()
        val longs = ByteBuffer.wrap(bytes).asLongBuffer()
        val entries = LongArray(longs.remaining() / 2 * 2) { longs.get(it) }
        // An index cut short by a crash would hide the end of the stage.
        return if (coversFile(entries)) entries else scanIndex()
    }

    private fun coversFile(entries: LongArray): Boolean {
        val last = entries.lastOrNull() ?: return false
        val end = file.length()
        if (last < 0 || last + StageStore.HEADER_BYTES > end) return false
        file.seek(last + 4L + StageStore.NONCE_BYTES)
        return last + StageStore.HEADER_BYTES + file.readInt() == end
    }

    /** Rebuilds the index from the block headers of a stage without one. */
    private fun scanIndex(): LongArray {
        val entries = mutableListOf<Long>()
        var logical = 0L
        var at = 0L
        val end = file.length()
        while (at < end) {
            entries += logical
            entries += at
            file.seek(at)
            logical += file.readInt()
            file.seek(at + 4L + StageStore.NONCE_BYTES)
            at += StageStore.HEADER_BYTES + checkedLength(file.readInt())
        }
        return entries.toLongArray()
    }
}

internal fun ByteArray.toHex(): String =
    joinToString("") { "%02x".format(it.toInt() and 0xff) }
