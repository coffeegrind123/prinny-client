package `in`.prinny.app

import android.content.Context
import android.net.Uri
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import android.util.Log
import java.net.HttpURLConnection
import java.net.URL
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import org.json.JSONArray
import org.json.JSONObject

/**
 * The signed-in session, for asking the homeserver about a pushed call while
 * no page runs (PushedCall). The page keeps its own copy and hands it over once
 * push is set up. Here it is encrypted with a key that never leaves Android's
 * keystore, and it is removed at sign-out.
 *
 * Only a session made by QR sign-in has a refresh token. Those rotate: whoever
 * refreshes makes the other's copy worthless, and the page would be signed out.
 * So this refreshes only while there is no page, and remembers which tokens it
 * spent. A starting page asks for the result (`renewedTokens`) and takes it if
 * the one it holds is among them:
 *
 *   page {A1, R1}  -> closed ->  here: R1 -> {A2, R2}, spent [R1]
 *   page starts with R1, which was spent -> adopts {A2, R2}
 */
object PushSession {
    private const val TAG = "PushSession"
    private const val PREFS = "prinny_push_session"
    private const val KEY_SESSION = "session"

    private const val KEYSTORE = "AndroidKeyStore"
    private const val KEY_ALIAS = "prinny_push_session"
    private const val CIPHER = "AES/GCM/NoPadding"
    private const val GCM_IV_BYTES = 12
    private const val GCM_TAG_BITS = 128

    private const val TIMEOUT_MS = 5000
    private const val SPENT_KEPT = 8

    class Answer(val status: Int, val body: JSONObject?) {
        val ok get() = status in 200..299
    }

    @Synchronized
    fun store(
        context: Context,
        userId: String,
        baseUrl: String,
        accessToken: String,
        refreshToken: String?,
        clientId: String?,
    ) {
        write(
            context,
            JSONObject()
                .put("userId", userId)
                .put("baseUrl", baseUrl.trimEnd('/'))
                .put("accessToken", accessToken)
                .putOpt("refreshToken", refreshToken)
                .putOpt("clientId", clientId),
        )
    }

    @Synchronized
    fun clear(context: Context) {
        prefs(context).edit().clear().commit()
    }

    fun userId(context: Context): String? = read(context)?.getString("userId")

    /** What was refreshed here since the page last stored a session, or null. */
    @Synchronized
    fun renewedTokens(context: Context): JSONObject? =
        read(context)?.takeIf { it.has("spent") }

    /**
     * A client-server API request as this user. Null when there is no session
     * or no answer. `path` is below `/_matrix/client/`, already encoded.
     */
    fun request(context: Context, method: String, path: String, body: JSONObject? = null): Answer? {
        val session = read(context) ?: return null
        val url = "${session.getString("baseUrl")}/_matrix/client/$path"
        val token = session.getString("accessToken")
        val answer = send(method, url, token, body?.toString(), "application/json") ?: return null
        if (answer.status != HttpURLConnection.HTTP_UNAUTHORIZED) return answer
        val renewed = refresh(context, token) ?: return answer
        return send(method, url, renewed, body?.toString(), "application/json")
    }

    /** The new access token after `rejected` was refused, or null. */
    @Synchronized
    private fun refresh(context: Context, rejected: String): String? {
        val session = read(context) ?: return null
        val current = session.getString("accessToken")
        if (current != rejected) return current
        // A page refreshes for itself, and tells us (store).
        if (MainActivity.hasPage) return null
        val spending = session.optString("refreshToken").ifEmpty { return null }
        val clientId = session.optString("clientId").ifEmpty { return null }

        val metadata = send(
            "GET", "${session.getString("baseUrl")}/_matrix/client/v1/auth_metadata", null, null, null,
        )
        val endpoint = metadata?.body?.optString("token_endpoint").orEmpty()
        if (!endpoint.startsWith("https://")) return null
        val form = Uri.Builder()
            .appendQueryParameter("grant_type", "refresh_token")
            .appendQueryParameter("refresh_token", spending)
            .appendQueryParameter("client_id", clientId)
            .build().encodedQuery
        val answer = send("POST", endpoint, null, form, "application/x-www-form-urlencoded")
        val accessToken = answer?.takeIf { it.ok }?.body?.optString("access_token").orEmpty()
        if (accessToken.isEmpty()) {
            Log.w(TAG, "Token refresh failed: ${answer?.status}")
            return null
        }

        val spent = session.optJSONArray("spent") ?: JSONArray()
        spent.put(spending)
        while (spent.length() > SPENT_KEPT) spent.remove(0)
        session.put("accessToken", accessToken)
            // A server that does not rotate sends none; the old one stays valid.
            .put("refreshToken", answer?.body?.optString("refresh_token").orEmpty().ifEmpty { spending })
            .put("spent", spent)
        write(context, session)
        return accessToken
    }

    private fun send(
        method: String,
        url: String,
        token: String?,
        body: String?,
        contentType: String?,
    ): Answer? {
        var connection: HttpURLConnection? = null
        return try {
            connection = URL(url).openConnection() as HttpURLConnection
            connection.requestMethod = method
            connection.connectTimeout = TIMEOUT_MS
            connection.readTimeout = TIMEOUT_MS
            // A redirect could carry the token to another host.
            connection.instanceFollowRedirects = false
            token?.let { connection.setRequestProperty("Authorization", "Bearer $it") }
            if (body != null) {
                connection.doOutput = true
                connection.setRequestProperty("Content-Type", contentType)
                connection.outputStream.use { it.write(body.toByteArray()) }
            }
            val status = connection.responseCode
            val stream = if (status < 400) connection.inputStream else connection.errorStream
            val text = stream?.bufferedReader()?.use { it.readText() }.orEmpty()
            Answer(status, if (text.startsWith("{")) JSONObject(text) else null)
        } catch (err: Exception) {
            // Without the URL: it holds room ids.
            Log.w(TAG, "No answer from the server: ${err.javaClass.simpleName}")
            null
        } finally {
            connection?.disconnect()
        }
    }

    private fun prefs(context: Context) = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    @Synchronized
    private fun read(context: Context): JSONObject? {
        val stored = prefs(context).getString(KEY_SESSION, null) ?: return null
        return try {
            val bytes = Base64.decode(stored, Base64.NO_WRAP)
            val cipher = Cipher.getInstance(CIPHER)
            cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(GCM_TAG_BITS, bytes, 0, GCM_IV_BYTES))
            JSONObject(String(cipher.doFinal(bytes, GCM_IV_BYTES, bytes.size - GCM_IV_BYTES)))
        } catch (err: Exception) {
            // The keystore can lose its keys, for one when the screen lock changes.
            Log.w(TAG, "The stored session cannot be read; the page stores it again", err)
            null
        }
    }

    /** With commit(): a rotated token that is lost here is lost for good. */
    private fun write(context: Context, session: JSONObject) {
        try {
            val cipher = Cipher.getInstance(CIPHER)
            cipher.init(Cipher.ENCRYPT_MODE, key())
            val bytes = cipher.iv + cipher.doFinal(session.toString().toByteArray())
            prefs(context).edit()
                .putString(KEY_SESSION, Base64.encodeToString(bytes, Base64.NO_WRAP))
                .commit()
        } catch (err: Exception) {
            Log.e(TAG, "The session was not stored", err)
        }
    }

    private fun key(): SecretKey {
        val store = KeyStore.getInstance(KEYSTORE).apply { load(null) }
        (store.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE)
        generator.init(
            KeyGenParameterSpec.Builder(
                KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .build(),
        )
        return generator.generateKey()
    }
}
