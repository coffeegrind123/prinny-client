package `in`.prinny.app

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import app.tauri.annotation.Command
import app.tauri.annotation.InvokeArg
import app.tauri.annotation.TauriPlugin
import app.tauri.plugin.Invoke
import app.tauri.plugin.JSObject
import app.tauri.plugin.Plugin
import app.tauri.plugin.PluginManager

@InvokeArg
class SystemPermissionArgs {
    lateinit var permission: String
}

/**
 * Tells the page when Android has stopped showing a permission dialog, and
 * opens the settings page that is then the only way to allow it. The JS half is
 * `cinny/src/app/utils/system-permissions.ts`.
 *
 * It never requests a permission. That stays with the WebView's chrome client
 * (MainActivity), which checks the origin first.
 */
@TauriPlugin
class SystemPermissionsPlugin(private val activity: Activity) : Plugin(activity) {
    // Not `activity`: that is the one the plugin was created with, and the
    // process can outlive it (android_activity_handler in lib.rs).
    private val current: Activity
        get() = PluginManager.activity ?: activity

    @Command
    fun getStatus(invoke: Invoke) {
        val name = invoke.parseArgs(SystemPermissionArgs::class.java).permission
        val permissions = androidPermissions(name)
        if (permissions == null) {
            invoke.reject("unknown permission: $name")
            return
        }

        val result = JSObject()
        result.put("granted", isGranted(name, permissions))
        // Android has no "blocked" query. After a refusal the rationale flag
        // means "the dialog can be shown again", and it goes back to false once
        // the refusal is permanent.
        result.put(
            "canAskAgain",
            permissions.any { ActivityCompat.shouldShowRequestPermissionRationale(current, it) }
        )
        invoke.resolve(result)
    }

    @Command
    fun openSettings(invoke: Invoke) {
        val name = invoke.parseArgs(SystemPermissionArgs::class.java).permission
        if (androidPermissions(name) == null) {
            invoke.reject("unknown permission: $name")
            return
        }

        try {
            current.startActivity(settingsIntent(name))
            invoke.resolve()
        } catch (err: ActivityNotFoundException) {
            invoke.reject("no settings page for $name: ${err.message}")
        }
    }

    private fun settingsIntent(name: String): Intent {
        if (name == NOTIFICATIONS && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            return Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, current.packageName)
        }
        return Intent(
            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.fromParts("package", current.packageName, null)
        )
    }

    private fun isGranted(name: String, permissions: List<String>): Boolean {
        // Notifications can be switched off without a runtime permission, which
        // Android has only had for them since 13.
        if (name == NOTIFICATIONS) {
            return NotificationManagerCompat.from(current).areNotificationsEnabled()
        }
        return permissions.any {
            ContextCompat.checkSelfPermission(current, it) == PackageManager.PERMISSION_GRANTED
        }
    }

    /** Any one of the listed permissions is enough. */
    private fun androidPermissions(name: String): List<String>? = when (name) {
        "microphone" -> listOf(Manifest.permission.RECORD_AUDIO)
        "camera" -> listOf(Manifest.permission.CAMERA)
        "location" -> listOf(
            Manifest.permission.ACCESS_COARSE_LOCATION,
            Manifest.permission.ACCESS_FINE_LOCATION
        )
        NOTIFICATIONS -> listOf(Manifest.permission.POST_NOTIFICATIONS)
        else -> null
    }

    private companion object {
        const val NOTIFICATIONS = "notifications"
    }
}
