package com.example.drink_water

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import java.util.Locale

/**
 * The two ongoing notifications the step feature needs: the quiet counter, and
 * the walk being recorded.
 *
 * Built with the platform [Notification.Builder] rather than NotificationCompat,
 * so the app picks up no AndroidX dependency for two notifications. The only
 * branch that costs is the pre-Oreo constructor.
 *
 * Both channels are IMPORTANCE_LOW: no sound, no vibration, no heads-up, and
 * collapsed in the shade. LOW rather than MIN because some Android versions
 * answer a MIN foreground notification with their own louder "app is running in
 * the background" one, which defeats the point.
 */
internal object StepNotifications {

    const val CHANNEL_COUNTER = "step_counter"
    const val CHANNEL_WALK = "walk_recording"

    const val ID_COUNTER = 7401
    const val ID_WALK = 7402

    /** Tells MainActivity which page to open; see [MainActivity.EXTRA_DESTINATION]. */
    private const val REQUEST_OPEN_STEPS = 7410
    private const val REQUEST_FINISH_WALK = 7411

    fun ensureChannels(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(NotificationManager::class.java) ?: return

        val counter = NotificationChannel(
            CHANNEL_COUNTER,
            context.getString(R.string.steps_channel_counter),
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = context.getString(R.string.steps_channel_counter_description)
            setShowBadge(false)
            enableVibration(false)
            setSound(null, null)
        }

        val walk = NotificationChannel(
            CHANNEL_WALK,
            context.getString(R.string.steps_channel_walk),
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = context.getString(R.string.steps_channel_walk_description)
            setShowBadge(false)
            enableVibration(false)
            setSound(null, null)
        }

        manager.createNotificationChannel(counter)
        manager.createNotificationChannel(walk)
    }

    fun counter(context: Context, today: Int): Notification {
        ensureChannels(context)
        val goal = StepLedger.goal(context)
        val percent = (today * 100L / goal).toInt()

        val title = context.getString(R.string.steps_notification_title, grouped(today))
        val text = if (today >= goal) {
            context.getString(R.string.steps_notification_reached, grouped(goal))
        } else {
            context.getString(R.string.steps_notification_progress, percent, grouped(goal))
        }

        return builder(context, CHANNEL_COUNTER)
            .setSmallIcon(R.drawable.ic_steps)
            .setContentTitle(title)
            .setContentText(text)
            .setProgress(goal, today.coerceIn(0, goal), false)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setCategory(Notification.CATEGORY_STATUS)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setContentIntent(openSteps(context))
            .build()
    }

    fun walk(context: Context, startedAt: Long, distanceM: Double, steps: Int): Notification {
        ensureChannels(context)
        val text = context.getString(
            R.string.walk_notification_progress,
            distance(distanceM),
            grouped(steps),
        )

        val finish = PendingIntent.getBroadcast(
            context,
            REQUEST_FINISH_WALK,
            Intent(context, WalkFinishReceiver::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        // The icon-resource constructor, deprecated in favour of one taking an
        // Icon. Same result, and an action shows no icon in a collapsed
        // notification anyway.
        @Suppress("DEPRECATION")
        val action = Notification.Action.Builder(
            0,
            context.getString(R.string.walk_notification_finish),
            finish,
        ).build()

        return builder(context, CHANNEL_WALK)
            .setSmallIcon(R.drawable.ic_steps)
            .setContentTitle(context.getString(R.string.walk_notification_title))
            .setContentText(text)
            // A running clock the system draws itself, so the notification does
            // not have to be reposted every second to keep the duration current.
            .setUsesChronometer(true)
            .setWhen(startedAt)
            .setShowWhen(true)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            // SERVICE rather than the newer WORKOUT, which does not exist on the
            // older releases this app still supports.
            .setCategory(Notification.CATEGORY_SERVICE)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setContentIntent(openSteps(context))
            .addAction(action)
            .build()
    }

    private fun builder(context: Context, channel: String): Notification.Builder =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, channel)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context).setPriority(Notification.PRIORITY_LOW)
        }

    private fun openSteps(context: Context): PendingIntent {
        val intent = Intent(context, MainActivity::class.java).apply {
            action = Intent.ACTION_MAIN
            addCategory(Intent.CATEGORY_LAUNCHER)
            putExtra(MainActivity.EXTRA_DESTINATION, MainActivity.DESTINATION_STEPS)
        }
        return PendingIntent.getActivity(
            context,
            REQUEST_OPEN_STEPS,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    fun post(context: Context, id: Int, notification: Notification) {
        try {
            context.getSystemService(NotificationManager::class.java)?.notify(id, notification)
        } catch (_: Exception) {
            // POST_NOTIFICATIONS denied on Android 13+: the service still runs and
            // the count is still kept, the shade just does not show it.
        }
    }

    /** `8,421` — the same grouping the app's own `formatSteps` uses. */
    fun grouped(value: Int): String = String.format(Locale.US, "%,d", value)

    fun distance(meters: Double): String = when {
        meters < 1000 -> String.format(Locale.US, "%d m", Math.round(meters))
        meters < 100_000 -> String.format(Locale.US, "%.1f km", meters / 1000)
        else -> String.format(Locale.US, "%d km", Math.round(meters / 1000))
    }
}
