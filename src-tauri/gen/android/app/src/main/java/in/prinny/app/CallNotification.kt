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

/**
 * The ringing notification of an incoming call, for while the page is not on
 * screen. The page decides when it rings and when it stops; on screen it shows
 * its own dialog instead.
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

    class Call(
        val eventId: String,
        val name: String,
        val video: Boolean,
        val silent: Boolean,
        val timeoutMs: Long,
        val avatar: Bitmap?,
    )

    /**
     * MainActivity is exported, so any app can send it an "answer". Answering
     * turns the microphone on: only the holder of our own PendingIntent knows
     * the token of the current ring.
     */
    private class Ring(val eventId: String, val token: String)

    private var ring: Ring? = null

    @Synchronized
    fun post(context: Context, call: Call) {
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        ensureChannel(manager)
        val current = Ring(call.eventId, UUID.randomUUID().toString())
        ring = current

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

    @Synchronized
    fun cancel(context: Context) {
        ring = null
        context.getSystemService(NotificationManager::class.java)?.cancel(NOTIFICATION_ID)
    }

    /** Takes the "answer" out of an activity intent, so that it counts once. */
    fun takeAnswer(context: Context, intent: Intent): String? {
        if (intent.action != ACTION_ANSWER) return null
        val eventId = take(context, intent)
        intent.action = Intent.ACTION_MAIN
        intent.removeExtra(EXTRA_TOKEN)
        return eventId
    }

    /** The ring this intent belongs to, which is over with that. */
    @Synchronized
    fun take(context: Context, intent: Intent): String? {
        val current = ring ?: return null
        if (intent.getStringExtra(EXTRA_TOKEN) != current.token) return null
        cancel(context)
        return current.eventId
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
        val eventId = CallNotification.take(context, intent) ?: return
        MessageNotificationPlugin.instance?.emitCallAction(eventId, MessageNotificationPlugin.CALL_DECLINE)
    }
}
