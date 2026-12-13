package com.example.drink_water

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.Build
import android.os.Handler
import android.os.Looper

/**
 * The hardware step counter, and the permission that guards it.
 *
 * TYPE_STEP_COUNTER rather than TYPE_STEP_DETECTOR: the counter is a running
 * total kept by the sensor hub itself, so it keeps counting while this app is
 * asleep or dead and nothing is lost between readings. The detector fires one
 * event per step and would miss every step taken while nobody was listening.
 */
internal object StepSensor {

    private fun manager(context: Context): SensorManager? =
        context.getSystemService(Context.SENSOR_SERVICE) as? SensorManager

    private fun sensor(context: Context): Sensor? =
        manager(context)?.getDefaultSensor(Sensor.TYPE_STEP_COUNTER)

    /** Plenty of budget phones and most tablets have no step counter at all. */
    fun available(context: Context): Boolean = sensor(context) != null

    /**
     * ACTIVITY_RECOGNITION became a runtime permission in Android 10. Before that
     * the step counter needed nothing, so older phones always count as granted.
     */
    fun permitted(context: Context): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.Q ||
            context.checkSelfPermission(Manifest.permission.ACTIVITY_RECOGNITION) ==
            PackageManager.PERMISSION_GRANTED

    /**
     * [maxLatencyUs] lets the sensor hub batch readings. The background service
     * asks for seconds of batching, which lets the main processor stay asleep
     * while walking; the on-screen counter asks for none so the number moves with
     * the feet.
     */
    fun register(context: Context, listener: SensorEventListener, maxLatencyUs: Int): Boolean {
        val manager = manager(context) ?: return false
        val counter = manager.getDefaultSensor(Sensor.TYPE_STEP_COUNTER) ?: return false
        return try {
            manager.registerListener(
                listener,
                counter,
                SensorManager.SENSOR_DELAY_NORMAL,
                maxLatencyUs,
            )
        } catch (_: Exception) {
            false
        }
    }

    fun unregister(context: Context, listener: SensorEventListener) {
        try {
            manager(context)?.unregisterListener(listener)
        } catch (_: Exception) {
            // Already gone; nothing to undo.
        }
    }

    /**
     * Takes one reading and hands it to [onDone], or null if none arrived in time.
     *
     * Most step counters deliver their current value the moment a listener is
     * registered, but nothing guarantees it — on some phones the first event only
     * comes with the next step. The timeout keeps a resume from hanging on that.
     *
     * Only valid while the app is in the foreground. From Android 9 a background
     * app gets no events from on-change sensors at all, which is the whole reason
     * the counter service exists.
     */
    fun readOnce(context: Context, timeoutMs: Long, onDone: (Long?) -> Unit) {
        val handler = Handler(Looper.getMainLooper())
        var finished = false

        val listener = object : SensorEventListener {
            override fun onSensorChanged(event: SensorEvent) {
                if (finished) return
                finished = true
                handler.removeCallbacksAndMessages(null)
                unregister(context, this)
                onDone(event.values.firstOrNull()?.toLong())
            }

            override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit
        }

        if (!register(context, listener, 0)) {
            onDone(null)
            return
        }

        handler.postDelayed({
            if (finished) return@postDelayed
            finished = true
            unregister(context, listener)
            onDone(null)
        }, timeoutMs)
    }
}
