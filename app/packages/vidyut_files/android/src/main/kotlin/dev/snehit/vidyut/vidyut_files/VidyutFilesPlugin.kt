package dev.snehit.vidyut.vidyut_files

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.net.ConnectivityManager
import android.os.CancellationSignal
import android.os.Build
import android.os.Environment
import android.os.FileUtils
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.webkit.MimeTypeMap
import androidx.documentfile.provider.DocumentFile
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import io.flutter.plugin.common.StandardMethodCodec
import java.io.File
import java.io.FileOutputStream
import java.io.OutputStream
import java.security.MessageDigest
import java.security.KeyStore
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.UUID

class VidyutFilesPlugin :
    FlutterPlugin,
    ActivityAware,
    MethodChannel.MethodCallHandler,
    PluginRegistry.ActivityResultListener {
    private lateinit var context: Context
    private lateinit var channel: MethodChannel
    private var activity: Activity? = null
    private var activityBinding: ActivityPluginBinding? = null
    private var pendingResult: MethodChannel.Result? = null

    // Chunk reads and quick bookkeeping. Hashing or staging a large source must
    // not hold up the chunks of the transfer that is already running.
    private val readExecutor = Executors.newSingleThreadScheduledExecutor()
    private val jobExecutor = Executors.newSingleThreadExecutor()

    // Publishing copies a whole file, so it stays off the channel's own queue,
    // where it would hold up every other call.
    private val publishExecutor = Executors.newSingleThreadExecutor()
    private val engineAttached = AtomicBoolean(false)
    private val stageOperations = ConcurrentHashMap<String, SourceOperation>()
    private val hashOperations = ConcurrentHashMap<String, SourceOperation>()

    // Both belong to readExecutor's thread.
    private val sessions = SourceSessions(::openReader, SystemClock::elapsedRealtime)
    private var sweepScheduled = false

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        engineAttached.set(true)
        context = binding.applicationContext
        channel = MethodChannel(
            binding.binaryMessenger,
            "vidyut/files",
            StandardMethodCodec.INSTANCE,
            binding.binaryMessenger.makeBackgroundTaskQueue()
        )
        channel.setMethodCallHandler(this)
        jobExecutor.execute { stages(context).clearLeftovers() }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        engineAttached.set(false)
        channel.setMethodCallHandler(null)
        // Nobody is left to take the results.
        stageOperations.values.forEach(SourceOperation::cancel)
        hashOperations.values.forEach(SourceOperation::cancel)
        jobExecutor.shutdownNow()
        publishExecutor.shutdown()
        readExecutor.execute { sessions.close() }
        readExecutor.shutdown()
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        activityBinding = binding
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() = detachActivity()
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
        onAttachedToActivity(binding)
    override fun onDetachedFromActivity() = detachActivity()

    private fun detachActivity() {
        activityBinding?.removeActivityResultListener(this)
        pendingResult?.error(
            "activity-detached",
            "The picker closed before a selection was returned.",
            null
        )
        pendingResult = null
        activityBinding = null
        activity = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "chooseDestination" -> Handler(Looper.getMainLooper()).post {
                chooseDestination(result)
            }
            "pickFiles" -> Handler(Looper.getMainLooper()).post {
                pickFiles(result)
            }
            "destinationLabel" -> result.success(destinationLabel())
            "isNetworkMetered" -> {
                val manager =
                    context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
                result.success(manager.isActiveNetworkMetered)
            }
            "isDestinationAvailable" -> {
                val tree = preferences().getString(KEY_TREE_URI, null)
                result.success(
                    tree == null ||
                        DocumentFile.fromTreeUri(context, Uri.parse(tree))?.canWrite() == true
                )
            }
            "probeSource" -> {
                val uri = call.argument<String>("uri")?.let(Uri::parse)
                if (uri == null) {
                    result.error("bad-args", "Missing source URI.", null)
                    return
                }
                reopenOnNextRead(uri.toString())
                jobExecutor.execute {
                    try {
                        if (engineAttached.get()) result.success(probeSource(uri))
                    } catch (error: Exception) {
                        if (engineAttached.get()) {
                            result.error("source-unavailable", error.message, null)
                        }
                    }
                }
            }
            "hashSource" -> {
                val uri = call.argument<String>("uri")?.let(Uri::parse)
                val operationId = call.argument<String>("operationId") ?: UUID.randomUUID().toString()
                if (uri == null) {
                    result.error("bad-args", "Missing source URI.", null)
                    return
                }
                val operation = SourceOperation()
                hashOperations[operationId] = operation
                reopenOnNextRead(uri.toString())
                jobExecutor.execute {
                    try {
                        if (engineAttached.get()) result.success(hashSource(uri.toString(), operation))
                    } catch (error: Exception) {
                        if (engineAttached.get()) {
                            result.error("source-unavailable", error.message, null)
                        }
                    } finally {
                        hashOperations.remove(operationId, operation)
                    }
                }
            }
            "stageSource" -> {
                val uri = call.argument<String>("uri")
                val operationId = call.argument<String>("operationId") ?: UUID.randomUUID().toString()
                val maximumBytes = call.argument<Number>("maximumBytes")?.toLong()
                    ?: DEFAULT_MAX_STAGE_BYTES
                if (uri == null || maximumBytes < 0) {
                    result.error("bad-args", "Invalid stage arguments.", null)
                    return
                }
                val operation = SourceOperation()
                stageOperations[operationId] = operation
                jobExecutor.execute {
                    try {
                        if (engineAttached.get()) {
                            val staged = stageSource(Uri.parse(uri), maximumBytes, operation)
                            if (engineAttached.get()) {
                                result.success(
                                    mapOf(
                                        "reference" to staged.reference,
                                        "size" to staged.size,
                                        "sha256" to staged.sha256,
                                    ),
                                )
                            } else {
                                // No history row will ever name this stage.
                                stages(context).delete(staged.reference)
                            }
                        }
                    } catch (error: Exception) {
                        if (engineAttached.get()) {
                            result.error("source-stage-failed", error.message, null)
                        }
                    } finally {
                        stageOperations.remove(operationId, operation)
                    }
                }
            }
            "cancelStage" -> {
                val operationId = call.argument<String>("operationId")
                if (operationId == null) result.error("bad-args", "Missing operation ID.", null)
                else {
                    stageOperations[operationId]?.cancel()
                    result.success(null)
                }
            }
            "cancelHash" -> {
                val operationId = call.argument<String>("operationId")
                if (operationId == null) result.error("bad-args", "Missing operation ID.", null)
                else {
                    hashOperations[operationId]?.cancel()
                    result.success(null)
                }
            }
            "readSourceAt" -> {
                val uri = call.argument<String>("uri")?.let(Uri::parse)
                val offset = call.argument<Number>("offset")?.toLong()
                val length = call.argument<Number>("length")?.toInt()
                if (uri == null || offset == null || length == null ||
                    offset < 0 || length < 0 || length > MAX_READ_BYTES) {
                    result.error("bad-args", "Invalid source read arguments.", null)
                    return
                }
                readExecutor.execute {
                    try {
                        if (engineAttached.get()) result.success(readSourceAt(uri.toString(), offset, length))
                    } catch (error: Exception) {
                        if (engineAttached.get()) {
                            result.error("source-unavailable", error.message, null)
                        }
                    }
                }
            }
            "releaseSource" -> {
                val reference = call.argument<String>("uri")
                readExecutor.execute {
                    try {
                        if (reference != null) releaseSource(reference)
                    } catch (_: Exception) {
                        // Releasing is cleanup; a source that is already gone
                        // has nothing left to release.
                    } finally {
                        if (engineAttached.get()) result.success(null)
                    }
                }
            }
            "retainSource" -> {
                val reference = call.argument<String>("uri")
                readExecutor.execute {
                    if (reference?.startsWith("content://") == true) retainGrant(reference)
                    if (engineAttached.get()) result.success(null)
                }
            }
            "discardSource" -> {
                val reference = call.argument<String>("reference")
                readExecutor.execute {
                    try {
                        if (reference?.startsWith(StageStore.PREFIX) == true) releaseSource(reference)
                    } catch (_: Exception) {
                        // Discarding an absent stage is a no-op.
                    } finally {
                        if (engineAttached.get()) result.success(null)
                    }
                }
            }
            "publish" -> {
                val sourcePath = call.argument<String>("sourcePath")
                val filename = call.argument<String>("filename")
                val mime = call.argument<String>("mime")
                val modified = call.argument<Number>("lastModifiedMs")?.toLong()
                val folder = call.argument<String>("folder")
                val segments = folder?.let(VidyutFolderPath::segments)
                if (sourcePath == null || filename == null || mime == null ||
                    (folder != null && segments == null)
                ) {
                    result.error("bad-args", "Missing publish arguments.", null)
                    return
                }
                publishExecutor.execute {
                    try {
                        val destination =
                            publish(File(sourcePath), filename, mime, modified, segments.orEmpty())
                        if (engineAttached.get()) result.success(destination)
                    } catch (error: Exception) {
                        if (engineAttached.get()) {
                            result.error("publish-failed", error.message, null)
                        }
                    }
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun chooseDestination(result: MethodChannel.Result) {
        val host = activity
        if (host == null || pendingResult != null) {
            result.error("no-activity", "A visible Vidyut activity is required.", null)
            return
        }
        openPicker(
            host,
            result,
            Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
            ),
            REQUEST_TREE
        )
    }

    private fun pickFiles(result: MethodChannel.Result) {
        val host = activity
        if (host == null || pendingResult != null) {
            result.error("no-activity", "A visible Vidyut activity is required.", null)
            return
        }
        openPicker(
            host,
            result,
            Intent(Intent.ACTION_OPEN_DOCUMENT)
                .addCategory(Intent.CATEGORY_OPENABLE)
                .setType("*/*")
                .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
                .addFlags(
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
                ),
            REQUEST_FILES
        )
    }

    private fun openPicker(host: Activity, result: MethodChannel.Result, intent: Intent, request: Int) {
        pendingResult = result
        try {
            host.startActivityForResult(intent, request)
        } catch (error: ActivityNotFoundException) {
            // Some builds ship without the system picker.
            pendingResult = null
            result.error("no-picker", error.message, null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_TREE && requestCode != REQUEST_FILES) return false
        val result = pendingResult ?: return true
        pendingResult = null
        if (requestCode == REQUEST_FILES) {
            if (resultCode != Activity.RESULT_OK || data == null) {
                result.success(emptyList<Map<String, String>>())
                return true
            }
            val uris = linkedSetOf<Uri>().apply {
                data.data?.let(::add)
                data.clipData?.let { clipData ->
                    for (index in 0 until clipData.itemCount) add(clipData.getItemAt(index).uri)
                }
            }
            if (uris.size > MAX_PICKED_FILES) {
                result.error(
                    "too-many-files",
                    "Select at most $MAX_PICKED_FILES files at a time.",
                    null
                )
                return true
            }
            readExecutor.execute {
                val files = uris.map { uri -> describePickedFile(uri, data.flags) }
                if (engineAttached.get()) result.success(files)
            }
            return true
        }
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            result.success(null)
            return true
        }
        try {
            val takeFlags = VidyutFileGrantFlags.destinationFlags(data.flags)
            check(takeFlags and Intent.FLAG_GRANT_WRITE_URI_PERMISSION != 0) {
                "Picker did not return a writable persistable grant."
            }
            context.contentResolver.takePersistableUriPermission(uri, takeFlags)
            preferences().edit().putString(KEY_TREE_URI, uri.toString()).apply()
            result.success(destinationLabel())
        } catch (error: Exception) {
            result.error("destination-failed", error.message, null)
        }
        return true
    }

    private fun describePickedFile(uri: Uri, returnedFlags: Int): Map<String, Any?> {
        val name = selectedFilename(uri)
        var persisted = false
        var grantError: String? = null
        val takeFlags = VidyutFileGrantFlags.sourceFlags(returnedFlags)
        if (takeFlags != 0) {
            try {
                context.contentResolver.takePersistableUriPermission(uri, takeFlags)
                persisted = true
                retainGrant(uri.toString())
            } catch (error: Exception) {
                grantError = error.javaClass.simpleName
            }
        } else {
            grantError = "missing-read-grant"
        }
        val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', ""))
            ?: "application/octet-stream"
        return buildMap {
            put("uri", uri.toString())
            put("filename", name)
            put("mime", mime)
            put("persisted", persisted)
            if (grantError != null) put("grantError", grantError)
        }
    }

    private fun retainGrant(uri: String) {
        synchronized(grantLock) {
            val key = grantKey(uri)
            val count = preferences().getInt(key, 0)
            preferences().edit().putInt(key, count + 1).apply()
        }
    }

    /** Runs on [readExecutor], which holds the source's open reader. */
    private fun releaseSource(reference: String) {
        sessions.close(reference)
        if (reference.startsWith(StageStore.PREFIX)) {
            stages(context).delete(reference)
            return
        }
        if (!reference.startsWith("content://")) return
        synchronized(grantLock) {
            val key = grantKey(reference)
            val count = preferences().getInt(key, 0)
            if (count > 1) {
                preferences().edit().putInt(key, count - 1).apply()
                return
            }
            preferences().edit().remove(key).apply()
            try {
                context.contentResolver.releasePersistableUriPermission(
                    Uri.parse(reference),
                    Intent.FLAG_GRANT_READ_URI_PERMISSION,
                )
            } catch (_: SecurityException) {
                // The provider may already have revoked it.
            }
        }
    }

    private fun openSource(uri: Uri, signal: CancellationSignal? = null): ParcelFileDescriptor {
        return context.contentResolver.openFileDescriptor(uri, "r", signal)
            ?: error("Provider returned no readable descriptor.")
    }

    private fun probeSource(uri: Uri): Map<String, Any> {
        if (uri.toString().startsWith(StageStore.PREFIX)) {
            val size = stages(context).size(uri.toString())
            return mapOf("seekable" to true, "size" to size, "sizeKnown" to true)
        }
        val descriptor = openSource(uri)
        descriptor.use { pfd ->
            val size = pfd.statSize
            val fd = pfd.fileDescriptor
            return try {
                val current = Os.lseek(fd, 0, OsConstants.SEEK_CUR)
                Os.lseek(fd, 0, OsConstants.SEEK_SET)
                if (size > 0) {
                    val one = ByteArray(1)
                    check(Os.read(fd, one, 0, 1) == 1) { "Provider read probe failed." }
                }
                Os.lseek(fd, current, OsConstants.SEEK_SET)
                buildMap {
                    put("seekable", true)
                    put("size", size.coerceAtLeast(0))
                    put("sizeKnown", size >= 0)
                    val metadata = sourceMetadata(uri)
                    metadata.first?.let { put("filename", it) }
                    metadata.second?.let { put("mime", it) }
                }
            } catch (_: Exception) {
                buildMap {
                    put("seekable", false)
                    put("size", size.coerceAtLeast(0))
                    put("sizeKnown", size >= 0)
                    val metadata = sourceMetadata(uri)
                    metadata.first?.let { put("filename", it) }
                    metadata.second?.let { put("mime", it) }
                }
            }
        }
    }

    private fun hashSource(reference: String, operation: SourceOperation): String {
        if (reference.startsWith(StageStore.PREFIX)) {
            return stages(context).hash(reference) { operation.cancelled }
        }
        val digest = MessageDigest.getInstance("SHA-256")
        val descriptor = openSource(Uri.parse(reference), operation.signal)
        ParcelFileDescriptor.AutoCloseInputStream(descriptor).use { input ->
            val buffer = ByteArray(BUFFER_BYTES)
            while (true) {
                check(!operation.cancelled) { "Source hashing cancelled." }
                val count = input.read(buffer)
                if (count < 0) break
                digest.update(buffer, 0, count)
            }
        }
        return digest.digest().toHex()
    }

    private fun readSourceAt(reference: String, offset: Long, length: Int): ByteArray {
        if (length == 0) return ByteArray(0)
        val bytes = sessions.readAt(reference, offset, length)
        scheduleSweep()
        return bytes
    }

    private fun openReader(reference: String): SourceReader =
        if (reference.startsWith(StageStore.PREFIX)) {
            stages(context).open(reference)
        } else {
            DescriptorReader(openSource(Uri.parse(reference)))
        }

    /**
     * A probe or a hash decides what a transfer will send, so the reads after
     * it must see the same file, not one an earlier transfer left open.
     */
    private fun reopenOnNextRead(reference: String) {
        readExecutor.execute { sessions.close(reference) }
    }

    private fun scheduleSweep() {
        if (sweepScheduled || readExecutor.isShutdown) return
        sweepScheduled = true
        val sweep = Runnable {
            sweepScheduled = false
            if (sessions.closeIdle()) scheduleSweep()
        }
        readExecutor.schedule(sweep, SourceSessions.IDLE_MS, TimeUnit.MILLISECONDS)
    }

    private fun stageSource(uri: Uri, maximumBytes: Long, operation: SourceOperation): StagedSource =
        ParcelFileDescriptor.AutoCloseInputStream(openSource(uri, operation.signal)).use { input ->
            stages(context).write(input, maximumBytes) { operation.cancelled }
        }

    private fun selectedFilename(uri: Uri): String {
        // Do not query provider metadata on the picker callback path. A slow
        // cloud provider must not delay creation of the durable transfer row.
        val displayName = uri.lastPathSegment?.let(Uri::decode)
        val name = (displayName ?: "vidyut-file-${UUID.randomUUID()}")
            .substringAfterLast('/')
            .substringAfterLast('\\')
            .replace('\u0000', '_')
        return if (name.isBlank() || name == "." || name == "..") {
            "vidyut-file-${UUID.randomUUID()}"
        } else {
            name
        }
    }

    private fun sourceMetadata(uri: Uri): Pair<String?, String?> {
        val displayName = try {
            context.contentResolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    cursor.getString(cursor.getColumnIndexOrThrow(OpenableColumns.DISPLAY_NAME))
                } else {
                    null
                }
            }
        } catch (_: Exception) {
            null
        }
        val mime = try {
            context.contentResolver.getType(uri)
        } catch (_: Exception) {
            null
        }
        return displayName to mime
    }

    private fun destinationLabel(): String {
        val uri = preferences().getString(KEY_TREE_URI, null) ?: return "Downloads/Vidyut"
        return DocumentFile.fromTreeUri(context, Uri.parse(uri))?.name ?: "Selected folder"
    }

    /** [folder] is the subfolder a pulled laptop folder keeps (ADR 0026). */
    private fun publish(
        source: File,
        filename: String,
        mime: String,
        modifiedMs: Long?,
        folder: List<String>,
    ): String {
        require(source.isFile) { "Source file does not exist." }
        val tree = preferences().getString(KEY_TREE_URI, null)
        val destination = if (tree == null) {
            publishToDownloads(source, filename, mime, modifiedMs, folder)
        } else {
            publishToTree(source, Uri.parse(tree), filename, mime, folder)
        }
        // Publishing succeeded. Cleanup is best-effort and must not turn a
        // completed transfer into a reported failure.
        source.delete()
        return destination
    }

    private fun publishToTree(
        source: File,
        treeUri: Uri,
        filename: String,
        mime: String,
        folder: List<String>,
    ): String {
        val resolver = context.contentResolver
        var parent = DocumentsContract.buildDocumentUriUsingTree(
            treeUri,
            DocumentsContract.getTreeDocumentId(treeUri),
        )
        var children = listChildren(parent)
        for (segment in folder) {
            val existing = children[segment]
            if (existing?.isDirectory == true) {
                parent = existing.uri
                children = listChildren(parent)
            } else {
                parent = DocumentsContract.createDocument(
                    resolver,
                    parent,
                    DocumentsContract.Document.MIME_TYPE_DIR,
                    segment,
                ) ?: error("Could not create folder $segment.")
                children = emptyMap()
            }
        }
        val unique = uniqueName(filename) { it in children }
        val target = DocumentsContract.createDocument(resolver, parent, mime, ".$unique.vidyut-part")
            ?: error("Could not create destination file.")
        try {
            resolver.openOutputStream(target, "w").use { output ->
                requireNotNull(output) { "Could not open destination." }
                copyDurably(source, output)
            }
            return DocumentsContract.renameDocument(resolver, target, unique)?.toString()
                ?: error("Could not finalize destination file.")
        } catch (error: Exception) {
            try {
                DocumentsContract.deleteDocument(resolver, target)
            } catch (_: Exception) {
                // The original failure is the one to report.
            }
            throw error
        }
    }

    private class TreeChild(val uri: Uri, val isDirectory: Boolean)

    /**
     * The entries of a picked folder by name, in one query.
     * DocumentFile.findFile asks the provider once per entry instead, for every
     * file published into the folder.
     */
    private fun listChildren(parent: Uri): Map<String, TreeChild> {
        val children = HashMap<String, TreeChild>()
        try {
            context.contentResolver.query(
                DocumentsContract.buildChildDocumentsUriUsingTree(
                    parent,
                    DocumentsContract.getDocumentId(parent),
                ),
                arrayOf(
                    DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                    DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                    DocumentsContract.Document.COLUMN_MIME_TYPE,
                ),
                null,
                null,
                null,
            )?.use { cursor ->
                while (cursor.moveToNext()) {
                    val name = cursor.getString(1) ?: continue
                    if (name in children) continue
                    children[name] = TreeChild(
                        DocumentsContract.buildDocumentUriUsingTree(parent, cursor.getString(0)),
                        cursor.getString(2) == DocumentsContract.Document.MIME_TYPE_DIR,
                    )
                }
            }
        } catch (_: Exception) {
            // As with DocumentFile, a folder that cannot be listed counts as
            // empty; the provider still keeps new names apart.
        }
        return children
    }

    /**
     * Copies [source] and fsyncs the copy. The caller deletes the private
     * source next, so the public file must already be on disk.
     */
    private fun copyDurably(source: File, output: OutputStream) {
        source.inputStream().use { input ->
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                // Copies inside the kernel when both ends are files.
                FileUtils.copy(input, output)
            } else {
                input.copyTo(output, BUFFER_BYTES)
            }
        }
        output.flush()
        val descriptor = (output as? FileOutputStream)?.fd ?: return
        try {
            Os.fsync(descriptor)
        } catch (error: ErrnoException) {
            // A provider may hand out a pipe, which cannot be synced.
            if (error.errno != OsConstants.EINVAL) throw error
        }
    }

    private fun publishToDownloads(
        source: File,
        filename: String,
        mime: String,
        modifiedMs: Long?,
        folder: List<String>,
    ): String {
        check(Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            "Public Downloads publishing requires Android 10 or newer."
        }
        val resolver = context.contentResolver
        val relativePath = "${Environment.DIRECTORY_DOWNLOADS}/Vidyut/" +
            folder.joinToString("") { "$it/" }
        val unique = uniqueName(filename) { name ->
            resolver.query(
                MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                arrayOf(MediaStore.MediaColumns._ID),
                "${MediaStore.MediaColumns.DISPLAY_NAME}=? AND ${MediaStore.MediaColumns.RELATIVE_PATH}=?",
                arrayOf(name, relativePath),
                null
            )?.use { it.moveToFirst() } == true
        }
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, unique)
            put(MediaStore.MediaColumns.MIME_TYPE, mime)
            put(MediaStore.MediaColumns.RELATIVE_PATH, relativePath)
            modifiedMs?.let { put(MediaStore.MediaColumns.DATE_MODIFIED, it / 1000) }
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            ?: error("Could not create Downloads entry.")
        try {
            resolver.openOutputStream(uri, "w").use { output ->
                requireNotNull(output) { "Could not open Downloads entry." }
                copyDurably(source, output)
            }
            resolver.update(
                uri,
                ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) },
                null,
                null
            )
        } catch (error: Exception) {
            resolver.delete(uri, null, null)
            throw error
        }
        return uri.toString()
    }

    private fun uniqueName(filename: String, exists: (String) -> Boolean): String {
        val dot = filename.lastIndexOf('.')
        val stem = if (dot > 0) filename.substring(0, dot) else filename
        val extension = if (dot > 0) filename.substring(dot) else ""
        for (suffix in 0 until 10000) {
            val candidate = if (suffix == 0) filename else "$stem ($suffix)$extension"
            if (!exists(candidate)) return candidate
        }
        error("Could not resolve a collision-free destination.")
    }

    private fun preferences() =
        context.getSharedPreferences("vidyut_files", Context.MODE_PRIVATE)

    private fun grantKey(uri: String) =
        "grant_count_${uri.hashCode().toUInt().toString(16)}"

    companion object {
        private const val REQUEST_TREE = 8401
        private const val REQUEST_FILES = 8402
        private const val MAX_PICKED_FILES = 100
        private const val MAX_READ_BYTES = 1024 * 1024
        private const val BUFFER_BYTES = 256 * 1024
        private const val DEFAULT_MAX_STAGE_BYTES = 1024L * 1024L * 1024L
        private const val STAGE_KEY_ALIAS = "vidyut-transfer-stage-v1"
        private const val KEY_TREE_URI = "destination_tree_uri"

        // The app and the service each attach an engine, and both work on the
        // same grants and stages.
        private val grantLock = Any()

        @Volatile
        private var stageStore: StageStore? = null

        private fun stages(context: Context): StageStore =
            stageStore ?: synchronized(this) {
                stageStore ?: StageStore(File(context.filesDir, "vidyut-stages")) { stageKey }
                    .also { stageStore = it }
            }

        /** Looked up once: each lookup is several calls to the keystore. */
        private val stageKey: SecretKey by lazy {
            val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            if (!store.containsAlias(STAGE_KEY_ALIAS)) {
                KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
                    init(
                        KeyGenParameterSpec.Builder(
                            STAGE_KEY_ALIAS,
                            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
                        ).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                            .setKeySize(256)
                            .build(),
                    )
                    generateKey()
                }
            }
            store.getKey(STAGE_KEY_ALIAS, null) as SecretKey
        }
    }
}

/** A hash or stage in progress, and the way to stop it. */
private class SourceOperation {
    /** Also ends an open that waits on a slow provider. */
    val signal = CancellationSignal()

    val cancelled: Boolean get() = signal.isCanceled

    fun cancel() = signal.cancel()
}

private class DescriptorReader(private val descriptor: ParcelFileDescriptor) : SourceReader {
    override fun readAt(offset: Long, length: Int): ByteArray {
        val bytes = ByteArray(length)
        var total = 0
        while (total < length) {
            val count = Os.pread(
                descriptor.fileDescriptor,
                bytes,
                total,
                length - total,
                offset + total,
            )
            if (count <= 0) break
            total += count
        }
        return if (total == length) bytes else bytes.copyOf(total)
    }

    override fun close() = descriptor.close()
}

/** A relative "/"-separated folder from Dart, checked again before use. */
internal object VidyutFolderPath {
    fun segments(folder: String): List<String>? {
        if (folder.isEmpty() || folder.contains('\\') || folder.any { it.isISOControl() }) {
            return null
        }
        val segments = folder.split('/')
        return segments.takeIf { all -> all.none { it.isEmpty() || it == "." || it == ".." } }
    }
}

internal object VidyutFileGrantFlags {
    fun sourceFlags(returnedFlags: Int): Int =
        returnedFlags and Intent.FLAG_GRANT_READ_URI_PERMISSION

    fun destinationFlags(returnedFlags: Int): Int =
        returnedFlags and
            (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
}
