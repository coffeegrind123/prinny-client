package `in`.prinny.app

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
import android.os.Build
import android.util.Log
import android.webkit.WebView
import androidx.core.app.NotificationCompat
import app.tauri.annotation.Command
import app.tauri.annotation.InvokeArg
import app.tauri.annotation.TauriPlugin
import app.tauri.plugin.Invoke
import app.tauri.plugin.JSObject
import app.tauri.plugin.Plugin
import java.io.File

/**
 * Direct notification path for Android — bypasses tauri-plugin-notification
 * because its `icon` field only resolves drawable resource names, not file
 * paths. We need file paths so per-message sender avatars (downloaded by
 * cache_notification_icon into the app cache dir) can be passed as a
 * Notification.Builder large icon.
 */
@InvokeArg
class ShowMessageNotificationArgs {
    lateinit var title: String
    lateinit var body: String
    var iconPath: String? = null
    var roomId: String? = null
    var eventId: String? = null
    var notificationId: Int? = null
}

@InvokeArg
class ShowCallArgs {
    lateinit var eventId: String
    lateinit var roomId: String
    lateinit var name: String
    var video: Boolean = false
    var silent: Boolean = false
    var timeoutMs: Long = 0
    var iconPath: String? = null
}

@InvokeArg
class SetCallPreferencesArgs {
    var silent: Boolean = false
    var hideCaller: Boolean = false
}

@InvokeArg
class SetSuppressedRoomsArgs {
    var roomIds: Array<String> = arrayOf()
}

@TauriPlugin
class MessageNotificationPlugin(private val activity: Activity) : Plugin(activity) {
    companion object {
        private const val TAG = "MessageNotification"
        const val CHANNEL_ID = "prinny_messages"
        private var nextId = 1000

        const val CALL_ANSWER = "answer"
        const val CALL_DECLINE = "decline"

        /** On a posted notification: the Matrix event it is about. */
        const val EXTRA_EVENT_ID = "in.prinny.app.eventId"

        // Singleton handle so MainActivity.onNewIntent / onCreate can hand
        // back the roomId/eventId extras when the user taps a notification.
        // The plugin emits a JS-side event so the frontend can navigate to
        // the room — mirrors the 'notification://activated' Windows path.
        var instance: MessageNotificationPlugin? = null

        // Plugin.load() runs during MainActivity.onCreate, well before the
        // React app has mounted and called onNotificationAction(). Until JS
        // calls the jsReady command we stash clicks and replay the most
        // recent one when JS signals it's listening. After jsReady, click
        // arrivals (e.g. via onNewIntent while the app is warm) emit live.
        private var pendingClick: Pair<String, String>? = null
        private var listenerReady = false

        // False from a new activity's onCreate until its WebView exists. The
        // previous page can still call jsReady in between, and would be handed
        // what was meant for the new one.
        private var pageCreated = false

        private const val PREFS = "prinny_message_notifications"
        private const val KEY_SUPPRESSED_ROOMS = "suppressed_rooms"

        /**
         * Whether the frontend asked for no notifications from this room (an
         * archived DM). Read by UnifiedPushReceiver, which posts while no
         * JavaScript runs, so the list lives in SharedPreferences rather than
         * in memory. An unknown room id is never suppressed.
         */
        fun isRoomSuppressed(context: Context, roomId: String?): Boolean {
            if (roomId == null) return false
            return context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .getStringSet(KEY_SUPPRESSED_ROOMS, emptySet())
                ?.contains(roomId) == true
        }

        private const val REMEMBERED_EVENTS = 100
        private val postedEvents = LinkedHashSet<String>()

        /**
         * Whether nobody has posted this event yet. The page keeps running in
         * the background (ForegroundService), so a push and the page can both
         * have the same message to show.
         */
        @Synchronized
        fun claimEvent(eventId: String?): Boolean {
            if (eventId == null) return true
            if (!postedEvents.add(eventId)) return false
            if (postedEvents.size > REMEMBERED_EVENTS) {
                postedEvents.remove(postedEvents.first())
            }
            return true
        }

        /**
         * One notification per room, whoever posts it: a newer one replaces it,
         * and reading the room elsewhere clears it (UnifiedPushReceiver).
         */
        fun roomNotificationId(roomId: String): Int = roomId.hashCode()

        /** A new activity is starting: stash clicks until its page is ready. */
        fun onPageGone() {
            pageCreated = false
            listenerReady = false
        }

        fun onPageCreated() {
            pageCreated = true
        }

        fun deliverClick(roomId: String, eventId: String) {
            if (listenerReady) {
                instance?.emitClick(roomId, eventId)
            } else {
                pendingClick = roomId to eventId
            }
        }
    }

    override fun load(webView: WebView) {
        super.load(webView)
        instance = this
    }

    private fun emitClick(roomId: String, eventId: String) {
        val data = JSObject()
        data.put("roomId", roomId)
        data.put("eventId", eventId)
        trigger("message-notification-clicked", data)
    }

    /** A pushed call was answered: the page may take it (takeAnsweredCall). */
    fun emitAnsweredCall() = trigger("call-answered", JSObject())

    /** The user pressed a button of the ringing notification (CallNotification). */
    fun emitCallAction(eventId: String, action: String) {
        val data = JSObject()
        data.put("eventId", eventId)
        data.put("action", action)
        trigger("call-action", data)
    }

    // JS calls this once after onNotificationAction's listener is wired up.
    // Replays the stashed cold-start click (if any) and flips the plugin
    // into live-emit mode so subsequent clicks fire trigger() immediately.
    @Command
    fun jsReady(invoke: Invoke) {
        if (!pageCreated) {
            invoke.resolve()
            return
        }
        listenerReady = true
        pendingClick?.let { (roomId, eventId) ->
            pendingClick = null
            emitClick(roomId, eventId)
        }
        invoke.resolve()
    }

    /**
     * Returns the icon file only if it canonically resolves inside the app's
     * own cache directory — the subtree the Rust `cache_notification_icon`
     * command writes to (app_cache_dir()/notif-icons). Canonicalising both
     * sides collapses `..` segments and symlinks, and the `File.separator`
     * suffix on the prefix is what stops a sibling like `/data/.../cache-evil`
     * from passing a naive `startsWith` on the cache path.
     */
    private fun resolveCachedIcon(path: String): File? = try {
        val cacheRoot = activity.cacheDir.canonicalFile
        val candidate = File(path).canonicalFile
        val prefix = cacheRoot.path + File.separator
        if (candidate.path.startsWith(prefix) && candidate.isFile) candidate else null
    } catch (_: Throwable) {
        // IOException/SecurityException from canonicalFile — treat as untrusted.
        null
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val nm = activity.getSystemService(NotificationManager::class.java) ?: return
            if (nm.getNotificationChannel(CHANNEL_ID) == null) {
                val channel = NotificationChannel(
                    CHANNEL_ID,
                    "Messages",
                    NotificationManager.IMPORTANCE_HIGH,
                ).apply {
                    description = "New Matrix messages"
                }
                nm.createNotificationChannel(channel)
            }
        }
    }

    /**
     * Replaces the set of rooms whose pushes are not shown. The frontend sends
     * the whole set whenever it changes, so a stale entry cannot outlive it.
     */
    @Command
    fun setSuppressedRooms(invoke: Invoke) {
        val args = invoke.parseArgs(SetSuppressedRoomsArgs::class.java)
        activity.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit()
            .putStringSet(KEY_SUPPRESSED_ROOMS, args.roomIds.toSet())
            .apply()
        invoke.resolve()
    }

    @Command
    fun showCall(invoke: Invoke) {
        val args = invoke.parseArgs(ShowCallArgs::class.java)
        // A push for the same event says "New message" where it cannot say more.
        if (!claimEvent(args.eventId)) dismissMessage(args.roomId, args.eventId)
        val avatar = args.iconPath?.let { resolveCachedIcon(it) }
            ?.let { BitmapFactory.decodeFile(it.absolutePath) }
        CallNotification.post(
            activity,
            CallNotification.Call(
                args.eventId, args.roomId, args.name, args.video, args.silent, args.timeoutMs, avatar,
            ),
        )
        invoke.resolve()
    }

    @Command
    fun dismissCall(invoke: Invoke) {
        CallNotification.cancel(activity)
        invoke.resolve()
    }

    /** How a pushed call rings while there is no page (PushedCall). */
    @Command
    fun setCallPreferences(invoke: Invoke) {
        val args = invoke.parseArgs(SetCallPreferencesArgs::class.java)
        CallNotification.Preferences(args.silent, args.hideCaller).store(activity)
        invoke.resolve()
    }

    /** The call that was answered before this page could hear of it, once. */
    @Command
    fun takeAnsweredCall(invoke: Invoke) {
        val result = JSObject()
        CallNotification.takeAnswered()?.let {
            result.put("eventId", it.eventId)
            result.put("roomId", it.roomId)
            result.put("video", it.video)
        }
        invoke.resolve(result)
    }

    /** Clears the room's notification if it is about this event. */
    private fun dismissMessage(roomId: String, eventId: String) {
        val nm = activity.getSystemService(NotificationManager::class.java) ?: return
        val id = roomNotificationId(roomId)
        val posted = nm.activeNotifications.firstOrNull { it.id == id } ?: return
        if (posted.notification.extras.getString(EXTRA_EVENT_ID) == eventId) nm.cancel(id)
    }

    @Command
    fun show(invoke: Invoke) {
        val args = invoke.parseArgs(ShowMessageNotificationArgs::class.java)
        ensureChannel()

        val notificationId = args.notificationId
            ?: args.roomId?.let { roomNotificationId(it) }
            ?: nextId++
        // The push may have been first. Post over it all the same: in an
        // encrypted room only the page can read the message. But alert once.
        val alreadyAlerted = !claimEvent(args.eventId)

        val openIntent = Intent(activity, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            args.roomId?.let { putExtra("roomId", it) }
            args.eventId?.let { putExtra("eventId", it) }
        }
        val pendingIntent = PendingIntent.getActivity(
            activity,
            notificationId,
            openIntent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )

        val builder = NotificationCompat.Builder(activity, CHANNEL_ID)
            .setContentTitle(args.title)
            .setContentText(args.body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(args.body))
            .setSmallIcon(android.R.drawable.stat_notify_chat)
            .setAutoCancel(true)
            .setOnlyAlertOnce(alreadyAlerted)
            .setContentIntent(pendingIntent)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)

        args.iconPath?.let { path ->
            // `iconPath` arrives from webview JavaScript, so it is attacker-
            // influenced input being handed to a file read. Only paths the Rust
            // `cache_notification_icon` command produced (app cache dir) are
            // acceptable; anything else — /sdcard/…, a ../ traversal, another
            // app's exported file — is dropped. A rejected icon never fails the
            // notification itself; we just post it without a large icon.
            val safe = resolveCachedIcon(path)
            if (safe == null) {
                Log.w(TAG, "Ignoring notification iconPath outside the app cache dir")
            } else {
                try {
                    BitmapFactory.decodeFile(safe.absolutePath)?.let { bitmap ->
                        builder.setLargeIcon(bitmap)
                    }
                } catch (_: Throwable) {
                }
            }
        }

        val nm = activity.getSystemService(NotificationManager::class.java)
        nm?.notify(notificationId, builder.build())

        invoke.resolve()
    }
}
