package `in`.prinny.app

import android.content.Context
import android.net.Uri
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject

/**
 * A call that arrives as a push while no page runs.
 *
 * In an unencrypted room the push says all there is to know. In an encrypted one
 * it is an `m.room.encrypted` event that visibly refers to another event. For a
 * ring that is the caller's call membership, which is room state and so never
 * encrypted; for a poll answer it is something else. The server is asked which.
 */
class PushedCall private constructor(
    private val context: Context,
    private val eventId: String,
    private val roomId: String,
    private val sender: String,
    private val senderName: String,
    private val roomName: String,
    /** The event the push refers to. */
    private val reference: String,
    /** Null in an encrypted room. */
    private val content: JSONObject?,
) {
    companion object {
        private const val TAG = "PushedCall"

        private const val TYPE_RING = "org.matrix.msc4075.rtc.notification"
        private const val TYPE_ENCRYPTED = "m.room.encrypted"
        private const val TYPE_MEMBER = "org.matrix.msc3401.call.member"
        private const val TYPE_DECLINE = "org.matrix.msc4310.rtc.decline"
        private const val TYPE_REDACTION = "m.room.redaction"
        private const val REFERENCE = "m.reference"

        /** What Element Call gives a ring. An encrypted one does not say. */
        private const val DEFAULT_LIFETIME_MS = 90_000L
        private const val MAX_LIFETIME_MS = 120_000L

        private const val CHECK_EVERY_MS = 3000L

        /** How long a page in the background has to show the call itself. */
        private const val PAGE_WAIT_MS = 5000L

        /** The call in this push, or null if it cannot be one. */
        fun from(context: Context, push: JSONObject): PushedCall? {
            val content = push.optJSONObject("content")
            val type = push.optString("type")
            val relation = content?.optJSONObject("m.relates_to")
            if (relation?.optString("rel_type") != REFERENCE) return null
            if (type != TYPE_RING && type != TYPE_ENCRYPTED) return null
            val sender = push.optString("sender")
            return PushedCall(
                context.applicationContext,
                eventId = push.optString("event_id").ifEmpty { return null },
                roomId = push.optString("room_id").ifEmpty { return null },
                sender = sender.ifEmpty { return null },
                senderName = push.optString("sender_display_name").ifEmpty { sender },
                roomName = push.optString("room_name"),
                reference = relation.optString("event_id").ifEmpty { return null },
                content = content.takeIf { type == TYPE_RING },
            )
        }

        /** Tells the caller. Only where that needs no encryption keys. */
        fun decline(context: Context, ring: CallNotification.Ring) {
            if (ring.encrypted) return
            Thread {
                val body = JSONObject()
                    .put("m.relates_to", JSONObject().put("rel_type", REFERENCE).put("event_id", ring.eventId))
                PushSession.request(
                    context, "PUT",
                    "v3/rooms/${Uri.encode(ring.roomId)}/send/$TYPE_DECLINE/${ring.token}", body,
                )
            }.start()
        }
    }

    /**
     * Rings, and stops ringing when the call is over. Blocks for as long as it
     * rings. `onOther` gets a push that was no call after all; `onSettled` runs
     * once it is known what this is and something is on the screen.
     */
    fun handle(onOther: () -> Unit, onSettled: () -> Unit) {
        try {
            if (MessageNotificationPlugin.isRoomSuppressed(context, roomId)) return
            if (MainActivity.hasPage && shownByPage()) return
            val expiresAt = when {
                content != null -> ringExpiry(content)
                isCall() -> System.currentTimeMillis() + DEFAULT_LIFETIME_MS
                else -> null
            }
            if (expiresAt == null) {
                onOther()
                return
            }
            if (expiresAt <= System.currentTimeMillis() || !mentionsUs() || isOver()) return
            if (!MessageNotificationPlugin.claimEvent(eventId)) return
            ring(expiresAt)
            onSettled()
            watch(expiresAt)
        } finally {
            onSettled()
        }
    }

    private fun shownByPage(): Boolean {
        val until = System.currentTimeMillis() + PAGE_WAIT_MS
        while (System.currentTimeMillis() < until) {
            if (CallNotification.isRinging(context, eventId)) return true
            Thread.sleep(200)
        }
        return false
    }

    private var video = false

    private fun ringExpiry(content: JSONObject): Long {
        video = content.optString("m.call.intent") == "video"
        val now = System.currentTimeMillis()
        val lifetime = content.optLong("lifetime", DEFAULT_LIFETIME_MS)
        return minOf(content.optLong("sender_ts", now) + lifetime, now + MAX_LIFETIME_MS)
    }

    private fun isCall(): Boolean {
        val answer = PushSession.request(
            context, "GET", "v3/rooms/${Uri.encode(roomId)}/event/${Uri.encode(reference)}",
        )
        val event = answer?.takeIf { it.ok }?.body ?: return false
        if (event.optString("type") != TYPE_MEMBER || event.optString("sender") != sender) return false
        video = event.optJSONObject("content")?.optString("m.call.intent") == "video"
        return true
    }

    /** An encrypted ring cannot be asked; its push rule already chose us. */
    private fun mentionsUs(): Boolean {
        val mentions = content?.optJSONObject("m.mentions") ?: return content == null
        if (mentions.optBoolean("room")) return true
        val users = mentions.optJSONArray("user_ids") ?: return false
        val me = PushSession.userId(context)
        return (0 until users.length()).any { users.optString(it) == me }
    }

    /** As the page does it: a direct chat rings, a group only shows it. */
    private fun rings(): Boolean {
        val type = content?.optString("notification_type").orEmpty()
        if (type.isNotEmpty()) return type == "ring"
        val me = PushSession.userId(context) ?: return false
        val direct = PushSession.request(
            context, "GET", "v3/user/${Uri.encode(me)}/account_data/m.direct",
        )?.takeIf { it.ok }?.body ?: return false
        return direct.keys().asSequence().any { user ->
            val rooms = direct.optJSONArray(user)
            rooms != null && (0 until rooms.length()).any { rooms.optString(it) == roomId }
        }
    }

    private fun ring(expiresAt: Long) {
        val preferences = CallNotification.Preferences.read(context)
        val name = when {
            preferences.hideCaller -> "Incoming call"
            roomName.isNotEmpty() && roomName != senderName -> "$senderName ($roomName)"
            else -> senderName
        }
        CallNotification.post(
            context,
            CallNotification.Call(
                eventId, roomId, name, video,
                silent = preferences.silent || !rings(),
                timeoutMs = expiresAt - System.currentTimeMillis(),
                avatar = null,
                pushed = true,
                encrypted = content == null,
            ),
        )
    }

    /**
     * Nothing is pushed when the caller gives up or we answer elsewhere, so ask.
     * If Android stops this process first, the notification still times out.
     */
    private fun watch(expiresAt: Long) {
        while (System.currentTimeMillis() < expiresAt) {
            Thread.sleep(CHECK_EVERY_MS)
            // Answered, declined, or taken over by the page.
            if (!CallNotification.isRinging(context, eventId, pushed = true)) return
            if (isOver()) {
                CallNotification.cancel(context, eventId)
                return
            }
        }
    }

    /** Whether what happened in the room since the ring ended it. */
    private fun isOver(): Boolean {
        val filter = JSONObject().put(
            "types",
            JSONArray(listOf(TYPE_MEMBER, TYPE_RING, TYPE_ENCRYPTED, TYPE_DECLINE, TYPE_REDACTION)),
        )
        val events = PushSession.request(
            context, "GET",
            "v3/rooms/${Uri.encode(roomId)}/messages?dir=b&limit=20&filter=${Uri.encode(filter.toString())}",
        )?.takeIf { it.ok }?.body?.optJSONArray("chunk") ?: return false
        val me = PushSession.userId(context)

        // Newest first.
        for (i in 0 until events.length()) {
            val event = events.optJSONObject(i) ?: continue
            if (event.optString("event_id") == eventId) return event.optJSONObject("content")?.length() == 0
            val body = event.optJSONObject("content") ?: JSONObject()
            val by = event.optString("sender")
            val over = when (event.optString("type")) {
                TYPE_MEMBER -> (by == sender && body.length() == 0) || (by == me && body.length() > 0)
                TYPE_REDACTION -> event.optString("redacts", body.optString("redacts")) == eventId
                TYPE_DECLINE, TYPE_ENCRYPTED -> by == me && refersToRing(body)
                else -> false
            }
            if (over) {
                Log.i(TAG, "The call is over: ${event.optString("type")}")
                return true
            }
        }
        return false
    }

    private fun refersToRing(body: JSONObject): Boolean {
        val relation = body.optJSONObject("m.relates_to") ?: return false
        return relation.optString("rel_type") == REFERENCE && relation.optString("event_id") == eventId
    }
}
