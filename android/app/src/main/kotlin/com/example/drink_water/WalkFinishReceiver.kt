package com.example.drink_water

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * The "Finish walk" button on the recording notification.
 *
 * A broadcast rather than an intent aimed at [WalkService] itself: starting a
 * service from the background is refused from Android 8 on, while sending a
 * broadcast and then calling stopService is always allowed. Not exported, so the
 * only way in is the PendingIntent this app built.
 */
class WalkFinishReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        WalkRecorder.finish(context)
        WalkService.stop(context)
        StepsWidgetProvider.refreshAll(context)
    }
}
