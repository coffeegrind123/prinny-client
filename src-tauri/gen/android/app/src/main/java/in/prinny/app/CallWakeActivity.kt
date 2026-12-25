package `in`.prinny.app

import android.app.Activity
import android.os.Bundle
import android.view.WindowManager

/**
 * Turns the screen on for an incoming call, and nothing else: it is invisible
 * and gone again at once, which leaves the ringing notification on the lock
 * screen. Android starts it as that notification's full-screen intent, which
 * it only does while the phone is locked or its screen is off.
 *
 * MainActivity cannot do this. Android lights the screen only for an activity
 * that may show above the lock screen, and the app's rooms may not.
 */
class CallWakeActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // The flags and not setTurnScreenOn: those exist only since Android 8.1.
        @Suppress("DEPRECATION")
        window.addFlags(
            WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON or
                WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE,
        )
    }

    // Not earlier: the screen turns on once the window is there.
    override fun onResume() {
        super.onResume()
        window.decorView.postDelayed({ finish() }, VISIBLE_MS)
    }

    private companion object {
        const val VISIBLE_MS = 500L
    }
}
