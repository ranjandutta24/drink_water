package com.example.drink_water

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.widget.RemoteViews
import java.util.Locale

/**
 * Today's step count on the home screen.
 *
 * Read-only: there is nothing to log by hand, so the whole widget is one tap
 * target that opens the Steps page. It reads [StepLedger] directly, which is
 * the same in-process copy the counter service writes to, so a redraw from the
 * service never shows a figure older than the one it just recorded.
 */
class StepsWidgetProvider : AppWidgetProvider() {

    companion object {
        private const val REQUEST_OPEN = 7420

        fun refreshAll(context: Context) {
            val manager = AppWidgetManager.getInstance(context) ?: return
            val ids = manager.getAppWidgetIds(
                ComponentName(context, StepsWidgetProvider::class.java)
            )
            if (ids.isEmpty()) return
            for (id in ids) render(context, manager, id)
        }

        private fun render(context: Context, manager: AppWidgetManager, id: Int) {
            val views = RemoteViews(context.packageName, R.layout.widget_steps)

            val today = StepLedger.today(context)
            val goal = StepLedger.goal(context)
            val metres = today * StepLedger.strideCm(context) / 100.0
            // Capped for the bar, not the label — 130% of the goal is worth seeing.
            val percent = (today * 100L / goal).toInt()

            views.setTextViewText(R.id.steps_total, StepNotifications.grouped(today))
            views.setTextViewText(
                R.id.steps_percent,
                String.format(Locale.US, "%d%%", percent),
            )
            views.setProgressBar(R.id.steps_progress, 100, percent.coerceIn(0, 100), false)
            views.setTextViewText(R.id.steps_subtitle, subtitle(context, today, goal, metres))
            views.setOnClickPendingIntent(R.id.steps_root, openSteps(context))

            manager.updateAppWidget(id, views)
        }

        /**
         * A widget that silently reads zero forever is the worst outcome here, so
         * the two reasons it might — no sensor, no permission yet — say so.
         */
        private fun subtitle(context: Context, today: Int, goal: Int, metres: Double): String =
            when {
                !StepSensor.available(context) ->
                    context.getString(R.string.widget_steps_no_sensor)
                !StepSensor.permitted(context) || !StepLedger.started(context) ->
                    context.getString(R.string.widget_steps_needs_app)
                today >= goal ->
                    context.getString(
                        R.string.widget_steps_reached,
                        StepNotifications.distance(metres),
                    )
                else -> context.getString(
                    R.string.widget_steps_detail,
                    StepNotifications.distance(metres),
                    StepNotifications.grouped(goal),
                )
            }

        private fun openSteps(context: Context): PendingIntent {
            val intent = Intent(context, MainActivity::class.java).apply {
                action = Intent.ACTION_MAIN
                addCategory(Intent.CATEGORY_LAUNCHER)
                putExtra(MainActivity.EXTRA_DESTINATION, MainActivity.DESTINATION_STEPS)
            }
            return PendingIntent.getActivity(
                context,
                REQUEST_OPEN,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }
    }

    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        for (id in appWidgetIds) render(context, appWidgetManager, id)
    }

    override fun onReceive(context: Context, intent: Intent) {
        super.onReceive(context, intent)
        when (intent.action) {
            Intent.ACTION_DATE_CHANGED,
            Intent.ACTION_TIME_CHANGED,
            Intent.ACTION_TIMEZONE_CHANGED,
            -> refreshAll(context)
        }
        // If the counter should be running and is not (an OEM task killer took
        // it), a widget update is a cheap moment to try again. Android 8–11 allow
        // the restart from here; 12 and later usually refuse a foreground start
        // from the background, which StepCounterService.start catches and logs,
        // and the next time the app opens puts it right.
        if (intent.action == AppWidgetManager.ACTION_APPWIDGET_UPDATE && !StepCounterService.running) {
            StepCounterService.sync(context)
        }
    }
}
