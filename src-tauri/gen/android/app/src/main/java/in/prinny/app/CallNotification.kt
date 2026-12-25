package `in`.prinny.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.RingtoneManager
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.Person
import androidx.core.graphics.drawable.IconCompat
import java.util.UUID
import org.json.JSONObject

/**
 * The ringing notification of an incoming call, for while the page is not on
 * screen. The page decides when it rings and when it stops; on screen it shows
 * its own dialog instead. Without a page, PushedCall decides.
 */
object CallNotification {
    private const val CHANNEL_ID = "prinny_calls"

    // Beside ForegroundService.NOTIFICATION_ID. One: a later ring replaces it.
    private const val NOTIFICATION_ID = 2

    private const val PI_OPEN = 20
    private const val PI_ANSWER = 21
    private const val PI_DECLINE = 22
    private const val PI_WAKE = 23

    private const val ACTION_ANSWER = "in.prinny.app.CALL_ANSWER"
    private const val ACTION_DECLINE = "in.prinny.app.CALL_DECLINE"
    private const val EXTRA_TOKEN = "callToken"

    private const val PREFS = "prinny_call"
    private const val KEY_RING = "ring"
    private const val KEY_SILENT = "silent"
    private const val KEY_HIDE_CALLER = "hide_caller"

    class Call(
        val eventId: String,
        val roomId: String,
        val name: String,
        val video: Boolean,
        val silent: Boolean,
        val timeoutMs: Long,
        val avatar: Bitmap?,
        /** Posted for a push, with no page behind it. */
        val pushed: Boolean = false,
        val encrypted: Boolean = false,
    )

    /** The page's settings that PushedCall needs while there is no page. */
    class Preferences(val silent: Boolean, val hideCaller: Boolean) {
        fun store(context: Context) = prefs(context).edit()
            .putBoolean(KEY_SILENT, silent)
            .putBoolean(KEY_HIDE_CALLER, hideCaller)
            .apply()

        companion object {
            fun read(context: Context) = Preferences(
                prefs(context).getBoolean(KEY_SILENT, false),
                prefs(context).getBoolean(KEY_HIDE_CALLER, false),
            )
        }
    }

    /**
     * MainActivity is exported, so any app can send it an "answer". Answering
     * turns the microphone on: only the holder of our own PendingIntent knows
     * the token of the current ring.
     *
     * Kept on disk: the process can be gone by the time a button is pressed.
     */
    class Ring(
        val eventId: String,
        val roomId: String,
        val token: String,
        val video: Boolean,
        val pushed: Boolean,
        val encrypted: Boolean,
    )

    private fun prefs(context: Context) = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    private fun readRing(context: Context): Ring? {
        val stored = JSONObject(prefs(context).getString(KEY_RING, null) ?: return null)
        return Ring(
            stored.getString("eventId"),
            stored.getString("roomId"),
            stored.getString("token"),
            stored.getBoolean("video"),
            stored.getBoolean("pushed"),
            stored.getBoolean("encrypted"),
        )
    }

    private fun storeRing(context: Context, ring: Ring?) {
        val stored = ring?.let {
            JSONObject()
                .put("eventId", it.eventId)
                .put("roomId", it.roomId)
                .put("token", it.token)
                .put("video", it.video)
                .put("pushed", it.pushed)
                .put("encrypted", it.encrypted)
                .toString()
        }
        prefs(context).edit().putString(KEY_RING, stored).commit()
    }

    /** Whether this ring is still up; with `pushed`, whether it is still PushedCall's. */
    @Synchronized
    fun isRinging(context: Context, eventId: String, pushed: Boolean = false): Boolean {
        val ring = readRing(context) ?: return false
        return ring.eventId == eventId && (ring.pushed || !pushed)
    }

    /** An answer the page has not taken yet: it may only be starting. */
    private var answered: Ring? = null

    @Synchronized
    fun takeAnswered(): Ring? = answered.also { answered = null }

    @Synchronized
    fun post(context: Context, call: Call) {
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        ensureChannel(manager)
        val earlier = readRing(context)?.takeIf { it.eventId == call.eventId }
        val current = Ring(
            call.eventId, call.roomId,
            earlier?.token ?: UUID.randomUUID().toString(),
            call.video, call.pushed, call.encrypted,
        )
        storeRing(context, current)
        // The page has caught up with a call that a push already rings for.
        // Posting again would start the ringtone over.
        if (earlier?.pushed == true) return

        val open = activityIntent(context, PI_OPEN, Intent(context, MainActivity::class.java))
        val wake = activityIntent(context, PI_WAKE, Intent(context, CallWakeActivity::class.java))
        val answer = activityIntent(
            context,
            PI_ANSWER,
            Intent(context, MainActivity::class.java)
                .setAction(ACTION_ANSWER)
                .putExtra(EXTRA_TOKEN, current.token),
        )
        val decline = PendingIntent.getBroadcast(
            context,
            PI_DECLINE,
            Intent(context, CallDeclineReceiver::class.java)
                .setAction(ACTION_DECLINE)
                .putExtra(EXTRA_TOKEN, current.token),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )

        val caller = Person.Builder()
            .setName(call.name)
            .setImportant(true)
            .apply { call.avatar?.let { setIcon(IconCompat.createWithBitmap(it)) } }
            .build()
        val notification = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_phone_call)
            .setStyle(
                NotificationCompat.CallStyle.forIncomingCall(caller, decline, answer)
                    .setIsVideo(call.video),
            )
            .setContentTitle(call.name)
            .setContentText(if (call.video) "Incoming video call" else "Incoming call")
            .setContentIntent(open)
            // Android 12+ throws on a CallStyle without a full-screen intent.
            // Where the user or Android 14+ withholds the permission, asking
            // for one is enough, and it stays a heads-up notification.
            .setFullScreenIntent(wake, true)
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setOngoing(true)
            .setTimeoutAfter(call.timeoutMs)
            .setSilent(call.silent)
            // Before Android 8 there are no channels to carry the sound.
            .apply { if (!call.silent) setSound(ringtone(), AudioManager.STREAM_RING) }
            .build()
        // Rings until answered, instead of playing the ringtone once.
        if (!call.silent) notification.flags = notification.flags or Notification.FLAG_INSISTENT

        manager.notify(NOTIFICATION_ID, notification)
    }

    /** With an event ID, only if it still rings for that one. */
    @Synchronized
    fun cancel(context: Context, eventId: String? = null) {
        if (eventId != null && !isRinging(context, eventId)) return
        storeRing(context, null)
        context.getSystemService(NotificationManager::class.java)?.cancel(NOTIFICATION_ID)
    }

    /** Takes the "answer" out of an activity intent, so that it counts once. */
    fun takeAnswer(context: Context, intent: Intent): Ring? {
        if (intent.action != ACTION_ANSWER) return null
        val ring = take(context, intent)
        intent.action = Intent.ACTION_MAIN
        intent.removeExtra(EXTRA_TOKEN)
        if (ring?.pushed == true) answered = ring
        return ring
    }

    /** The ring this intent belongs to, which is over with that. */
    @Synchronized
    fun take(context: Context, intent: Intent): Ring? {
        val current = readRing(context) ?: return null
        if (intent.getStringExtra(EXTRA_TOKEN) != current.token) return null
        cancel(context)
        return current
    }

    private fun activityIntent(context: Context, requestCode: Int, intent: Intent): PendingIntent {
        intent.flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
        return PendingIntent.getActivity(
            context,
            requestCode,
            intent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
    }

    private fun ringtone() = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)

    private fun ensureChannel(manager: NotificationManager) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "Incoming calls",
            NotificationManager.IMPORTANCE_HIGH,
        ).apply {
            description = "Rings when someone calls you"
            setSound(
                ringtone(),
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build(),
            )
            enableVibration(true)
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }
}

/** Declining needs no window, so it does not open the app. */
class CallDeclineReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val ring = CallNotification.take(context, intent) ?: return
        if (ring.pushed) {
            PushedCall.decline(context.applicationContext, ring)
            return
        }
        MessageNotificationPlugin.instance
            ?.emitCallAction(ring.eventId, MessageNotificationPlugin.CALL_DECLINE)
    }
}
