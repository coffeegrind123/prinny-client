package `in`.prinny.app

import android.app.Activity
import android.graphics.Color
import android.graphics.drawable.ColorDrawable
import androidx.core.graphics.ColorUtils
import androidx.core.view.WindowCompat
import app.tauri.annotation.Command
import app.tauri.annotation.InvokeArg
import app.tauri.annotation.TauriPlugin
import app.tauri.plugin.Invoke
import app.tauri.plugin.Plugin
import app.tauri.plugin.PluginManager

@InvokeArg
class WindowBackgroundArgs {
    lateinit var color: String
}

/**
 * Paints the Activity window in the app's theme background, and picks dark or
 * light icons for the system bars to match. The JS half is
 * `cinny/src/app/hooks/useAndroidWindowBackground.ts`.
 *
 * While the IME opens or closes, Android resizes the WebView a frame or more
 * after the window, and the window background shows in the gap. Left at the
 * DayNight theme default it is white or black by the *system* night mode, so
 * an in-app theme unlike the system one flashed a wrong-colour band above the
 * keyboard.
 */
@TauriPlugin
class WindowBackgroundPlugin(private val activity: Activity) : Plugin(activity) {
    private companion object {
        /** Above this, black text has more contrast than white (WCAG). */
        const val LIGHT_LUMINANCE = 0.179
    }

    @Command
    fun setColor(invoke: Invoke) {
        val args = invoke.parseArgs(WindowBackgroundArgs::class.java)
        val color = try {
            Color.parseColor(args.color)
        } catch (err: IllegalArgumentException) {
            invoke.reject("not a colour: ${args.color}")
            return
        }

        // Not `activity`: that is the one the plugin was created with, and the
        // process can outlive it (android_activity_handler in lib.rs).
        val current = PluginManager.activity ?: activity
        current.runOnUiThread {
            current.window.setBackgroundDrawable(ColorDrawable(color))
            // enableEdgeToEdge() goes by the system's night mode, once. The app
            // can have the other theme, and then the clock was dark on dark.
            val lightTheme = ColorUtils.calculateLuminance(color) > LIGHT_LUMINANCE
            WindowCompat.getInsetsController(current.window, current.window.decorView).apply {
                isAppearanceLightStatusBars = lightTheme
                isAppearanceLightNavigationBars = lightTheme
            }
            invoke.resolve()
        }
    }
}
