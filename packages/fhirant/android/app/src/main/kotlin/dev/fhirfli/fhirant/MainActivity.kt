package dev.fhirfli.fhirant

import android.content.ActivityNotFoundException
import android.content.Intent
import android.os.Bundle
import android.provider.Settings
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * A FragmentActivity, because the screen-lock prompt (BiometricPrompt) the
 * store lock asks for needs one (StoreVault.kt).
 */
class MainActivity : FlutterFragmentActivity() {
    private var vault: StoreVault? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        // FLAG_SECURE keeps patient data out of screenshots, screen recordings,
        // and the recent-apps thumbnail, and blocks non-secure external displays.
        window.setFlags(
            WindowManager.LayoutParams.FLAG_SECURE,
            WindowManager.LayoutParams.FLAG_SECURE,
        )
        super.onCreate(savedInstanceState)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val v = StoreVault(this)
        vault = v
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, StoreVault.CHANNEL)
            .setMethodCallHandler(v)
        // The date and time settings, for the dashboard's clock banner
        // (clock_banner.dart): the app cannot set the clock itself.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SETTINGS_CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method == "openDateSettings") {
                    try {
                        startActivity(Intent(Settings.ACTION_DATE_SETTINGS))
                        result.success(null)
                    } catch (e: ActivityNotFoundException) {
                        // A phone with no such screen: the banner says where
                        // the setting is instead.
                        result.error("noDateSettings", e.message, null)
                    }
                } else {
                    result.notImplemented()
                }
            }
    }

    companion object {
        const val SETTINGS_CHANNEL = "dev.fhirfli.fhirant/settings"
    }

    @Deprecated("The screen-lock confirmation below API 30 answers here.")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (vault?.onActivityResult(requestCode, resultCode) == true) return
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
    }
}
