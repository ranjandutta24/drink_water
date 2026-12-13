package com.example.drink_water

import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log

/**
 * Keeps the step history accurate while the app is closed.
 *
 * Why a foreground service at all: from Android 9, an app in the background
 * gets no events from on-change sensors, and the step counter is one. The
 * hardware keeps counting regardless, but nobody could read it — so steps would
 * only be collected the next time the app opened, with no way of telling which
 * day they belonged to, and a reboot in between would lose them outright. A
 * foreground service is the one thing Android lets keep listening.
 *
 * The cost is kept low on purpose. The listener asks for ten seconds of batching,
 * so the sensor hub collects steps on its own and wakes the main processor only
 * to hand them over; there is no wakelock and no polling. The notification shows
 * today's count, which turns an obligation into something worth seeing.
 *
 * Declared with the `health` foreground type, which Android 14 requires for
 * step counting and which in turn requires ACTIVITY_RECOGNITION to be granted.
 */
class StepCounterService : Service(), SensorEventListener {

    companion object {
        private const val TAG = "StepCounterService"

        /** Ten seconds: long enough to let the processor sleep, short for a human. */
        private const val BATCH_LATENCY_US = 10_000_000

        private const val NOTIFY_EVERY_MS = 3_000L
        private const val WIDGET_EVERY_MS = 60_000L

        @Volatile
        var running = false
            private set

        fun shouldRun(context: Context): Boolean =
            StepLedger.backgroundEnabled(context) &&
                StepSensor.available(context) &&
                StepSensor.permitted(context)

        /**
         * Brings the service in line with the setting and the permission: starts it
         * if it should be running and is not, stops it if it should not.
         *
         * Safe to call often — from every resume, from boot, after a permission
         * change — because both directions are no-ops when already settled.
         */
        fun sync(context: Context) {
            val app = context.applicationContext
            if (shouldRun(app)) {
                start(app)
            } else if (running) {
                app.stopService(Intent(app, StepCounterService::class.java))
            }
        }

        /** Re-posts the notification, e.g. after the goal changed. */
        fun refresh(context: Context) {
            if (running) start(context.applicationContext)
        }

        private fun start(context: Context) {
            val intent = Intent(context, StepCounterService::class.java)
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (error: Exception) {
                // Android 12+ refuses foreground starts from the background outside
                // its exemptions (boot, a notification tap, the app being visible).
                // Every caller here is one of those, but an OEM that disagrees must
                // not crash a resume over it — the next resume tries again.
                Log.w(TAG, "Could not start the step counter", error)
            }
        }
    }

    private val handler = Handler(Looper.getMainLooper())
    private var listening = false
    private var lastNotified = -1
    private var lastNotifyAt = 0L
    private var lastWidgetAt = 0L
    private var shutdownReceiver: BroadcastReceiver? = null

    /** Redraws at midnight, when today's count drops to zero with no step to trigger it. */
    private val midnight = object : Runnable {
        override fun run() {
            val today = StepLedger.today(this@StepCounterService)
            showCount(today, force = true)
            StepsWidgetProvider.refreshAll(this@StepCounterService)
            scheduleMidnight()
        }
    }

    override fun onCreate() {
        super.onCreate()
        running = true
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Called first, before any check that might stop the service: a service
        // started with startForegroundService that does not reach startForeground
        // in time takes the whole app down with it.
        if (!goForeground()) {
            stopSelf()
            return START_NOT_STICKY
        }

        if (!StepSensor.available(this) || !StepSensor.permitted(this)) {
            // Permission revoked from system settings while we were running.
            stopSelf()
            return START_NOT_STICKY
        }

        if (!listening) {
            listening = StepSensor.register(this, this, BATCH_LATENCY_US)
            if (!listening) {
                stopSelf()
                return START_NOT_STICKY
            }
            registerShutdown()
            scheduleMidnight()
        }

        // Sticky, so an OEM task killer that takes the process down gets it back.
        return START_STICKY
    }

    /**
     * Note on failure: if this throws for a service started with
     * startForegroundService, Android still treats the start as unanswered and
     * stops the app. The preconditions are checked by [shouldRun] before any such
     * start, so in practice this only catches OEM-specific refusals.
     */
    private fun goForeground(): Boolean {
        val notification = StepNotifications.counter(this, StepLedger.today(this))
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                startForeground(
                    StepNotifications.ID_COUNTER,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_HEALTH,
                )
            } else {
                startForeground(StepNotifications.ID_COUNTER, notification)
            }
            true
        } catch (error: Exception) {
            // A SecurityException here means the health type's prerequisite
            // permission is missing; anything else is an OEM refusing the start.
            Log.w(TAG, "startForeground refused", error)
            false
        }
    }

    override fun onSensorChanged(event: SensorEvent) {
        val counter = event.values.firstOrNull()?.toLong() ?: return
        val today = StepLedger.record(this, counter, durable = false)
        showCount(today, force = false)

        val now = System.currentTimeMillis()
        if (now - lastWidgetAt >= WIDGET_EVERY_MS) {
            lastWidgetAt = now
            StepsWidgetProvider.refreshAll(this)
        }
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit

    /**
     * Throttled because a notification update is a cross-process call into the
     * system UI, and the system rate-limits apps that post too often anyway.
     */
    private fun showCount(today: Int, force: Boolean) {
        val now = System.currentTimeMillis()
        if (!force && (today == lastNotified || now - lastNotifyAt < NOTIFY_EVERY_MS)) return
        lastNotified = today
        lastNotifyAt = now
        StepNotifications.post(
            this,
            StepNotifications.ID_COUNTER,
            StepNotifications.counter(this, today),
        )
    }

    private fun scheduleMidnight() {
        handler.removeCallbacks(midnight)
        val now = System.currentTimeMillis()
        // Two seconds past, so the day key has certainly turned over.
        val delay = StepLedger.startOfNextDay(now) - now + 2_000L
        handler.postDelayed(midnight, delay)
    }

    /**
     * Two jobs on one runtime receiver, both of which only a running process can
     * do reliably.
     *
     * Shutdown: the counter restarts at zero on every boot, so anything held back
     * by the write throttle has to reach disk before the phone goes down. A
     * manifest receiver for ACTION_SHUTDOWN is not something every Android version
     * delivers; a live one is.
     *
     * The date and clock: the [midnight] runnable alone is not enough, because
     * Handler delays run on uptime, which stops in deep sleep — a phone left on
     * the bedside table would show yesterday's total until something woke it.
     * DATE_CHANGED is what the system itself sends at midnight, and runtime
     * receivers still get it from Android 8 on, unlike manifest ones. It arrives
     * at the latest when the screen comes on, which is the only time anyone can
     * see the notification anyway.
     */
    private fun registerShutdown() {
        if (shutdownReceiver != null) return
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                when (intent.action) {
                    Intent.ACTION_SHUTDOWN -> StepLedger.flush(context)
                    else -> midnight.run()
                }
            }
        }
        val filter = IntentFilter(Intent.ACTION_SHUTDOWN).apply {
            addAction(Intent.ACTION_DATE_CHANGED)
            addAction(Intent.ACTION_TIME_CHANGED)
            addAction(Intent.ACTION_TIMEZONE_CHANGED)
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                // EXPORTED is safe here and the unambiguous choice: all four are
                // protected broadcasts that only the system can send, so no other
                // app can forge them, and the flag cannot get in the way of the
                // system's own delivery.
                registerReceiver(receiver, filter, Context.RECEIVER_EXPORTED)
            } else {
                registerReceiver(receiver, filter)
            }
            shutdownReceiver = receiver
        } catch (error: Exception) {
            Log.w(TAG, "Could not watch for shutdown", error)
        }
    }

    override fun onDestroy() {
        running = false
        handler.removeCallbacksAndMessages(null)
        if (listening) {
            StepSensor.unregister(this, this)
            listening = false
        }
        shutdownReceiver?.let {
            try {
                unregisterReceiver(it)
            } catch (_: Exception) {
                // Never registered, or already gone.
            }
        }
        shutdownReceiver = null
        StepLedger.flush(this)
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
