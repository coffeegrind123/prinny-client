package `in`.prinny.app

import android.app.Activity
import android.net.Uri
import android.provider.OpenableColumns
import android.util.Base64
import android.util.Log
import android.webkit.WebView
import app.tauri.annotation.Command
import app.tauri.annotation.InvokeArg
import app.tauri.annotation.TauriPlugin
import app.tauri.plugin.Invoke
import app.tauri.plugin.JSArray
import app.tauri.plugin.JSObject
import app.tauri.plugin.Plugin
import java.io.FileNotFoundException
import java.io.InputStream
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong

@InvokeArg
class ReadSharedFileArgs {
    lateinit var token: String
}

/** One file of the current share. The stream opens on the first chunk read. */
private class SharedFile(val uri: Uri) {
    var stream: InputStream? = null
    var name = ""
    var mime = ""
    var bytesRead = 0L
}

private class SharedFileTooLargeException : Exception()

/**
 * Android share-sheet target.
 *
 * MainActivity carries `ACTION_SEND` / `ACTION_SEND_MULTIPLE` intent filters,
 * so Prinny appears in the system share sheet of every other app. This plugin
 * is the bridge from the intent Android delivers to the frontend, which shows
 * a room picker and drops the shared text/files into that room's composer.
 *
 * ## Why JS never sees a `content://` URI
 *
 * The obvious design — hand the URIs to the frontend and give it a "read this
 * URI" command — grants page script the ability to read *any* content URI this
 * process can reach, for as long as the process lives. The URI is a capability,
 * and the frontend is the least trustworthy part of the app (it renders
 * federated message content and third-party embeds).
 *
 * So the URIs stay in Kotlin. Each one received in a share is filed under a
 * freshly minted opaque token, and `readSharedFile` accepts only a token. A
 * token is good for one front-to-back read and every outstanding token is
 * dropped when a new share arrives — one share authorises exactly one read of
 * each of its files.
 * This is the same shape as the desktop side's `DroppedPaths` set in
 * `src-tauri/src/lib.rs`, for the same reason.
 */
@TauriPlugin
class ShareTargetPlugin(private val activity: Activity) : Plugin(activity) {
    companion object {
        private const val TAG = "ShareTarget"

        /**
         * Upper bound on one shared file.
         *
         * Deliberately far below the desktop `DROPPED_FILE_MAX_BYTES` (512
         * MiB). A phone does not have the headroom a desktop does, and Matrix
         * homeservers cap uploads well below this anyway.
         */
        private const val MAX_SHARED_FILE_BYTES = 100L * 1024L * 1024L

        /**
         * How much of a file crosses the bridge per call.
         *
         * Each chunk exists several times over on the way (bytes, base64,
         * JSON, UTF-16 String). Sending a file whole did that to all of it, and
         * a 30 MiB one already ran out of a 192 MiB heap.
         */
        private const val CHUNK_BYTES = 2 * 1024 * 1024

        /** Shared text lands in a composer, not in a send — a cap is enough. */
        private const val MAX_SHARED_TEXT_CHARS = 32_768

        /** ACTION_SEND_MULTIPLE has no bound of its own. */
        private const val MAX_SHARED_FILES = 32

        /** Filename fallback when the provider offers no display name. */
        private const val FALLBACK_FILE_NAME = "shared-file"

        private const val MAX_FILE_NAME_LEN = 200

        var instance: ShareTargetPlugin? = null

        // Plugin.load() runs during MainActivity.onCreate, long before React
        // has mounted and registered a listener. Until JS calls jsReady the
        // share is stashed and replayed; after it, shares emit live (the warm
        // path, via onNewIntent). Mirrors MessageNotificationPlugin exactly.
        private var pendingShare: JSObject? = null
        private var listenerReady = false

        // False from a new activity's onCreate until its WebView exists. The
        // previous page can still call jsReady in between, and would be handed
        // what was meant for the new one.
        private var pageCreated = false

        /**
         * Token -> file, for the files of the CURRENT share only.
         *
         * Read and written from the main thread (intent delivery) and from the
         * reader thread (`readSharedFile`), so every access is synchronized on
         * the map itself.
         */
        private val authorizedFiles = LinkedHashMap<String, SharedFile>()
        private val tokenSeq = AtomicLong(0)

        private fun mintToken(uri: Uri): String {
            val token = "s${tokenSeq.incrementAndGet()}"
            synchronized(authorizedFiles) { authorizedFiles[token] = SharedFile(uri) }
            return token
        }

        private fun authorizedFile(token: String): SharedFile? =
            synchronized(authorizedFiles) { authorizedFiles[token] }

        /** Ends the authorisation: the file was read to its end, or failed. */
        private fun revokeToken(token: String) {
            val file = synchronized(authorizedFiles) { authorizedFiles.remove(token) }
            file?.let { closeQuietly(it) }
        }

        private fun closeQuietly(file: SharedFile) {
            try {
                file.stream?.close()
            } catch (err: Exception) {
                Log.w(TAG, "Could not close a shared file", err)
            }
        }

        /**
         * A new share revokes the previous one's tokens. Without this, every
         * file ever shared into the app stays readable by page script for the
         * life of the process — the same bug the desktop `DroppedPaths` set had
         * before it started pruning.
         */
        private fun revokeAllTokens() {
            val dropped = synchronized(authorizedFiles) {
                authorizedFiles.values.toList().also { authorizedFiles.clear() }
            }
            dropped.forEach { closeQuietly(it) }
        }

        /** A new activity is starting: stash shares until its page is ready. */
        fun onPageGone() {
            pageCreated = false
            listenerReady = false
        }

        fun onPageCreated() {
            pageCreated = true
        }

        /**
         * Called by MainActivity once it has turned an ACTION_SEND intent into
         * a payload. Emits immediately when JS is listening, stashes otherwise.
         */
        fun deliverShare(payload: JSObject) {
            if (listenerReady) {
                instance?.emitShare(payload)
            } else {
                pendingShare = payload
            }
        }

        /**
         * Builds the JS payload for a share. Returns null when the intent
         * carried nothing usable, so the caller can leave the app on whatever
         * screen it was already showing rather than opening an empty picker.
         *
         * Every value here comes from another app on the device and is treated
         * as hostile input: text is length-capped, the file list is count-
         * capped, and each display name is stripped of path separators and
         * control characters before it can become an upload filename.
         */
        fun buildPayload(text: CharSequence?, subject: CharSequence?, uris: List<Uri>): JSObject? {
            revokeAllTokens()

            val cleanText = text?.toString()?.take(MAX_SHARED_TEXT_CHARS)?.trim().orEmpty()
            val cleanSubject = subject?.toString()?.take(MAX_SHARED_TEXT_CHARS)?.trim().orEmpty()

            val files = JSArray()
            var fileCount = 0
            for (uri in uris) {
                if (fileCount >= MAX_SHARED_FILES) {
                    Log.w(TAG, "Share carried more than $MAX_SHARED_FILES files; dropping the rest")
                    break
                }
                // content:// ONLY.
                //
                // file:// used to be accepted here too, and readSharedFile opens
                // whatever it is handed with contentResolver.openInputStream -
                // which for a file:// URI is a plain open performed with THIS
                // app's uid, not a grant the sender held. Any installed app
                // could therefore name a path inside our own private data
                // directory (the WebView store holding the access token and
                // E2EE material) and have us read it out and stage it as an
                // outgoing attachment.
                //
                // A content URI is a capability the sender must actually have
                // been granted, which is the property a share is supposed to
                // convey. Legitimate senders on every supported Android version
                // send content URIs; a file:// URI in a cross-app share is
                // already a StrictMode violation on API 24+.
                val scheme = uri.scheme?.lowercase()
                if (scheme != "content") {
                    Log.w(TAG, "Ignoring shared stream with scheme: $scheme")
                    continue
                }
                files.put(JSObject().apply { put("token", mintToken(uri)) })
                fileCount += 1
            }

            if (cleanText.isEmpty() && cleanSubject.isEmpty() && fileCount == 0) return null

            return JSObject().apply {
                put("text", cleanText)
                put("subject", cleanSubject)
                put("files", files)
            }
        }

        /**
         * A display name from another app becomes an upload filename, so it
         * cannot be allowed to carry a path or control characters. Kept to the
         * last path segment, stripped of anything below U+0020, and bounded.
         */
        fun sanitizeFileName(raw: String?): String {
            val base = raw
                ?.substringAfterLast('/')
                ?.substringAfterLast('\\')
                ?.filter { it.code >= 0x20 && it.code != 0x7F }
                ?.trim()
                ?.trimStart('.')
                .orEmpty()
            if (base.isEmpty()) return FALLBACK_FILE_NAME
            return base.take(MAX_FILE_NAME_LEN)
        }
    }

    // Reads happen off the main thread: a 100 MiB content-provider read on the
    // UI thread is an ANR, and the provider can be an arbitrary other app that
    // is slow or wedged.
    private val reader = Executors.newSingleThreadExecutor { r ->
        Thread(r, "share-target-reader").apply { isDaemon = true }
    }

    override fun load(webView: WebView) {
        super.load(webView)
        instance = this
    }

    private fun emitShare(payload: JSObject) {
        trigger("share-received", payload)
    }

    /**
     * JS calls this once its listener is wired up. Replays a share that
     * arrived during cold start and flips the plugin into live-emit mode.
     */
    @Command
    fun jsReady(invoke: Invoke) {
        if (!pageCreated) {
            invoke.resolve()
            return
        }
        listenerReady = true
        pendingShare?.let { payload ->
            pendingShare = null
            emitShare(payload)
        }
        invoke.resolve()
    }

    /**
     * Returns the next chunk of a shared file as base64, plus the metadata the
     * frontend needs to rebuild a `File`. The frontend calls it with the same
     * token until `done`.
     */
    @Command
    fun readSharedFile(invoke: Invoke) {
        val token = invoke.parseArgs(ReadSharedFileArgs::class.java).token
        val file = authorizedFile(token)
        if (file == null) {
            // Distinguishable on purpose: "this token was never issued, or has
            // already been used" is a different failure from a read error, and
            // a single generic message for both is what makes this class of bug
            // undebuggable from the JS side.
            invoke.reject("share token is not valid (already used, or not from a share)")
            return
        }

        reader.execute {
            try {
                val stream = file.stream ?: openSharedFile(file)
                // A new share may have revoked the token during the open, when
                // there was no stream yet for it to close.
                if (authorizedFile(token) !== file) {
                    closeQuietly(file)
                    invoke.reject("share token was revoked by a newer share")
                    return@execute
                }

                val chunk = ByteArray(CHUNK_BYTES)
                var filled = 0
                while (filled < chunk.size) {
                    val read = stream.read(chunk, filled, chunk.size - filled)
                    if (read <= 0) break
                    filled += read
                }

                // The declared size is a claim, not a guarantee — a provider
                // can under-report it or stream forever. This is the bound that
                // actually holds.
                file.bytesRead += filled
                if (file.bytesRead > MAX_SHARED_FILE_BYTES) {
                    throw SharedFileTooLargeException()
                }

                val done = filled < chunk.size
                if (done) revokeToken(token)

                invoke.resolve(JSObject().apply {
                    put("name", file.name)
                    put("mime", file.mime)
                    put("base64", Base64.encodeToString(chunk, 0, filled, Base64.NO_WRAP))
                    put("done", done)
                })
            } catch (err: SharedFileTooLargeException) {
                revokeToken(token)
                invoke.reject("shared file is larger than the ${MAX_SHARED_FILE_BYTES} byte limit")
            } catch (err: Throwable) {
                revokeToken(token)
                Log.w(TAG, "Failed to read shared file", err)
                invoke.reject("could not read the shared file: ${err.javaClass.simpleName}")
            }
        }
    }

    private fun openSharedFile(file: SharedFile): InputStream {
        val resolver = activity.contentResolver
        val uri = file.uri

        var displayName: String? = null
        var declaredSize: Long = -1
        try {
            resolver.query(uri, null, null, null, null)?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val nameIdx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (nameIdx >= 0 && !cursor.isNull(nameIdx)) {
                        displayName = cursor.getString(nameIdx)
                    }
                    val sizeIdx = cursor.getColumnIndex(OpenableColumns.SIZE)
                    if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) {
                        declaredSize = cursor.getLong(sizeIdx)
                    }
                }
            }
        } catch (err: Throwable) {
            // A provider that refuses to be queried can still be
            // readable, so this is not fatal — we just lose the name.
            Log.w(TAG, "Could not query shared file metadata", err)
        }

        // Reject on the declared size before reading a byte, when the
        // provider bothered to declare one.
        if (declaredSize > MAX_SHARED_FILE_BYTES) throw SharedFileTooLargeException()

        file.mime = resolver.getType(uri) ?: "application/octet-stream"
        file.name = sanitizeFileName(displayName ?: uri.lastPathSegment)

        val stream = resolver.openInputStream(uri)
            ?: throw FileNotFoundException("the provider returned no stream")
        file.stream = stream
        return stream
    }
}
