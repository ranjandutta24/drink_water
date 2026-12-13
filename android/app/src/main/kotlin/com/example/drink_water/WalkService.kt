package com.example.drink_water

import android.Manifest
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.os.Looper
import android.util.Log

/**
 * Records the route of a walk the user started, for as long as it lasts.
 *
 * A foreground service of the `location` type, started while the app is on
 * screen. That combination is what lets it keep receiving GPS fixes with the
 * screen off and the app closed while needing only "while using the app"
 * location permission — Android counts a location service started from the
 * foreground as the app still being in use.
 *
 * GPS only, through the platform LocationManager, rather than Play services'
 * fused provider: one fewer dependency, and for a walking route the fused
 * provider would be reading the same GPS chip anyway.
 */
class WalkService : Service(), LocationListener, SensorEventListener {

    companion object {
        private const val TAG = "WalkService"
        private const val ACTION_START = "com.example.drink_water.WALK_START"

        /** Two seconds between fixes: smooth enough for a route, gentle on the battery. */
        private const val FIX_INTERVAL_MS = 2_000L
        private const val NOTIFY_EVERY_MS = 5_000L

        @Volatile
        var running = false
            private set

        @Volatile
        var gpsEnabled = true
            private set

        fun hasLocationPermission(context: Context): Boolean =
            context.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) ==
                PackageManager.PERMISSION_GRANTED

        /** Only valid while the app is in the foreground — see the class comment. */
        fun start(context: Context): Boolean {
            if (!hasLocationPermission(context)) return false
            val intent = Intent(context, WalkService::class.java).setAction(ACTION_START)
            return try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
                true
            } catch (error: Exception) {
                Log.w(TAG, "Could not start the walk recorder", error)
                false
            }
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, WalkService::class.java))
        }

        fun gpsOn(context: Context): Boolean {
            val manager = context.getSystemService(Context.LOCATION_SERVICE) as? LocationManager
            return try {
                manager?.isProviderEnabled(LocationManager.GPS_PROVIDER) == true
            } catch (_: Exception) {
                false
            }
        }
    }

    private var listeningLocation = false
    private var listeningSteps = false
    private var lastNotifyAt = 0L

    override fun onCreate() {
        super.onCreate()
        running = true
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val session = if (intent?.action == ACTION_START) {
            WalkRecorder.begin(this)
        } else {
            // A sticky restart after the process was killed: carry on with the walk
            // on record if there is one.
            WalkRecorder.current(this)
        }

        // startForeground has to come before any early return, or a service
        // started with startForegroundService crashes the app five seconds later.
        val shown = goForeground(
            session?.startedAt ?: System.currentTimeMillis(),
            session?.distanceM ?: 0.0,
            session?.steps ?: 0,
        )
        if (!shown || session == null) {
            stopSelf()
            return START_NOT_STICKY
        }

        startListening()
        return START_STICKY
    }

    private fun goForeground(startedAt: Long, distanceM: Double, steps: Int): Boolean {
        val notification = StepNotifications.walk(this, startedAt, distanceM, steps)
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    StepNotifications.ID_WALK,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION,
                )
            } else {
                startForeground(StepNotifications.ID_WALK, notification)
            }
            true
        } catch (error: Exception) {
            // Most often a sticky restart from the background, which Android 14
            // will not let take location access. The walk stays on record and the
            // app offers to finish it.
            Log.w(TAG, "startForeground refused", error)
            false
        }
    }

    private fun startListening() {
        if (!listeningLocation) {
            val manager = getSystemService(Context.LOCATION_SERVICE) as? LocationManager
            gpsEnabled = gpsOn(this)
            try {
                manager?.requestLocationUpdates(
                    LocationManager.GPS_PROVIDER,
                    FIX_INTERVAL_MS,
                    0f,
                    this,
                    Looper.getMainLooper(),
                )
                listeningLocation = manager != null
            } catch (error: SecurityException) {
                Log.w(TAG, "Location permission withdrawn", error)
            } catch (error: IllegalArgumentException) {
                // No GPS provider on this device at all.
                Log.w(TAG, "No GPS provider", error)
                gpsEnabled = false
            }
        }

        if (!listeningSteps && StepSensor.permitted(this)) {
            listeningSteps = StepSensor.register(this, this, 0)
        }
    }

    // --- LocationListener -----------------------------------------------------
    //
    // All four are implemented even though newer Android gives three of them
    // defaults. On Android 10 and below the interface has no default methods, the
    // framework calls them regardless, and a missing one is an AbstractMethodError
    // the moment the user turns GPS off mid-walk.

    override fun onLocationChanged(location: Location) {
        WalkRecorder.onLocation(this, location)
        updateNotification()
    }

    override fun onProviderEnabled(provider: String) {
        if (provider == LocationManager.GPS_PROVIDER) gpsEnabled = true
    }

    override fun onProviderDisabled(provider: String) {
        if (provider == LocationManager.GPS_PROVIDER) gpsEnabled = false
    }

    @Deprecated("Deprecated in Android 10; still called by older releases.")
    override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) = Unit

    // --- SensorEventListener --------------------------------------------------

    override fun onSensorChanged(event: SensorEvent) {
        val counter = event.values.firstOrNull()?.toLong() ?: return
        WalkRecorder.onSteps(this, counter)
        // The daily history gets the same reading, so a walk counts towards today
        // even with the background counter switched off.
        StepLedger.record(this, counter, durable = false)
        updateNotification()
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit

    private fun updateNotification() {
        val now = System.currentTimeMillis()
        if (now - lastNotifyAt < NOTIFY_EVERY_MS) return
        lastNotifyAt = now
        val session = WalkRecorder.current(this) ?: return
        StepNotifications.post(
            this,
            StepNotifications.ID_WALK,
            StepNotifications.walk(this, session.startedAt, session.distanceM, session.steps),
        )
    }

    override fun onDestroy() {
        running = false
        if (listeningLocation) {
            try {
                (getSystemService(Context.LOCATION_SERVICE) as? LocationManager)
                    ?.removeUpdates(this)
            } catch (_: Exception) {
                // Nothing left to remove.
            }
            listeningLocation = false
        }
        if (listeningSteps) {
            StepSensor.unregister(this, this)
            listeningSteps = false
        }
        // A walk the user finished is already saved and gone from the recorder;
        // anything still there was stopped by the system and must survive.
        WalkRecorder.persistNow(this)
        StepLedger.flush(this)
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
