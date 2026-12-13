package com.example.drink_water

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Restarts the step counter after a reboot or an app update.
 *
 * Both are on Android's short list of moments a background app may still start
 * a foreground service, which is the only reason this works from Android 12 on.
 * Not exported: these are protected system broadcasts and reach an unexported
 * receiver, the same way flutter_local_notifications' boot receiver does.
 *
 * The steps taken between the shutdown and this moment are not lost — the
 * counter restarted at zero on boot and has been counting since, and the first
 * reading the service takes adds all of it.
 */
class StepBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_MY_PACKAGE_REPLACED,
            "android.intent.action.QUICKBOOT_POWERON",
            "com.htc.intent.action.QUICKBOOT_POWERON",
            -> {
                StepCounterService.sync(context)
                StepsWidgetProvider.refreshAll(context)
            }
        }
    }
}
