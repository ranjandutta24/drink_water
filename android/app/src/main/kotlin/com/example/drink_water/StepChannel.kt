package com.example.drink_water

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray

/**
 * Everything Dart can ask of the step feature, over one method channel and one
 * event channel.
 *
 * Hand-written rather than pulled in from pedometer / geolocator /
 * permission_handler, for the same reason as the sound and widget code: the
 * native side has to own the history anyway (it is what the background service
 * writes), so a plugin would only have added a second copy of it.
 *
 * Route data crosses the channel as JSON text rather than as nested maps. A
 * route is thousands of points, and the standard codec would build a boxed
 * Double and a List for every one of them on both sides.
 */
internal class StepChannel(
    private val activity: Activity,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler, SensorEventListener {

    companion object {
        const val METHODS = "drink_water/steps"
        const val LIVE = "drink_water/steps/live"

        /** Distinct from anything flutter_local_notifications might use. */
        private const val REQUEST_ACTIVITY = 7320
        private const val REQUEST_LOCATION = 7321

        /** How long a resume waits for the sensor before answering without it. */
        private const val READ_TIMEOUT_MS = 1_500L
    }

    private val context = activity.applicationContext
    private val main = Handler(Looper.getMainLooper())

    private val methods = MethodChannel(messenger, METHODS)
    private val live = EventChannel(messenger, LIVE)

    private var pendingActivity: MethodChannel.Result? = null
    private var pendingLocation: MethodChannel.Result? = null

    private var sink: EventChannel.EventSink? = null
    private var liveRegistered = false
    private var lastEmitted = -1
    private var lastDay = ""

    /** Set by MainActivity from the launching intent; read once by Dart. */
    var launchDestination: String? = null

    init {
        methods.setMethodCallHandler(this)
        live.setStreamHandler(this)
    }

    fun dispose() {
        stopLive()
        methods.setMethodCallHandler(null)
        live.setStreamHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "snapshot" -> result.success(snapshot())
            "sync" -> sync(result)
            "requestActivityPermission" -> requestActivity(result)

            "setBackground" -> {
                StepLedger.setBackgroundEnabled(context, call.arguments as? Boolean ?: true)
                StepCounterService.sync(context)
                result.success(snapshot())
            }
            "setGoal" -> {
                (call.arguments as? Number)?.let { StepLedger.setGoal(context, it.toInt()) }
                StepCounterService.refresh(context)
                StepsWidgetProvider.refreshAll(context)
                result.success(snapshot())
            }
            "setStride" -> {
                (call.arguments as? Number)?.let { StepLedger.setStrideCm(context, it.toInt()) }
                StepsWidgetProvider.refreshAll(context)
                result.success(snapshot())
            }
            "importDays" -> {
                val raw = call.argument<Map<String, Any?>>("days") ?: emptyMap()
                val days = HashMap<String, Int>()
                for ((key, value) in raw) {
                    if (value is Number) days[key] = value.toInt()
                }
                StepLedger.importDays(context, days, call.argument<Boolean>("replace") ?: false)
                StepCounterService.refresh(context)
                StepsWidgetProvider.refreshAll(context)
                result.success(snapshot())
            }
            "clearDays" -> {
                StepLedger.clearDays(context)
                StepCounterService.refresh(context)
                StepsWidgetProvider.refreshAll(context)
                result.success(snapshot())
            }

            "openAppSettings" -> {
                open(
                    Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                        .setData(Uri.fromParts("package", context.packageName, null)),
                )
                result.success(null)
            }
            "openLocationSettings" -> {
                open(Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS))
                result.success(null)
            }

            "requestLocationPermission" -> requestLocation(result)
            "startWalk" -> startWalk(result)
            "finishWalk" -> background(result) {
                val summary = WalkRecorder.finish(context)
                WalkService.stop(context)
                summary?.toString()
            }
            "discardWalk" -> {
                WalkRecorder.discard(context)
                WalkService.stop(context)
                result.success(null)
            }
            "walkStatus" -> result.success(walkStatus())
            "listWalks" -> background(result) { WalkStore.list(context).toString() }
            "getWalk" -> {
                val id = call.arguments as? String ?: ""
                background(result) { WalkStore.get(context, id)?.toString() }
            }
            "deleteWalk" -> {
                val id = call.arguments as? String ?: ""
                background(result) { WalkStore.delete(context, id) }
            }
            "exportWalks" -> background(result) { WalkStore.all(context).toString() }
            "importWalks" -> {
                val raw = call.argument<String>("walks") ?: "[]"
                val replace = call.argument<Boolean>("replace") ?: false
                background(result) {
                    try {
                        WalkStore.import(context, JSONArray(raw), replace)
                    } catch (_: Exception) {
                        0
                    }
                }
            }
            "clearWalks" -> background(result) {
                WalkStore.clear(context)
                null
            }

            "takeLaunchDestination" -> {
                result.success(launchDestination)
                launchDestination = null
            }

            else -> result.notImplemented()
        }
    }

    // --- Step history ---------------------------------------------------------

    private fun snapshot(): Map<String, Any?> = mapOf(
        "sensor" to StepSensor.available(context),
        "permission" to if (StepSensor.permitted(context)) "granted" else "denied",
        "background" to StepLedger.backgroundEnabled(context),
        "serviceRunning" to StepCounterService.running,
        "goal" to StepLedger.goal(context),
        "strideCm" to StepLedger.strideCm(context),
        "started" to StepLedger.started(context),
        "today" to StepLedger.dayKey(System.currentTimeMillis()),
        "days" to StepLedger.days(context),
    )

    /**
     * Takes a fresh reading and answers with the history. Called on every resume,
     * which is also what restarts the counter service after a force-stop — the
     * one thing a boot receiver cannot recover from.
     */
    private fun sync(result: MethodChannel.Result) {
        StepCounterService.sync(context)
        if (!StepSensor.available(context) || !StepSensor.permitted(context)) {
            result.success(snapshot())
            return
        }
        StepSensor.readOnce(context, READ_TIMEOUT_MS) { counter ->
            if (counter != null) StepLedger.record(context, counter, durable = true)
            result.success(snapshot())
        }
    }

    // --- Live counting --------------------------------------------------------

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        sink = events
        lastEmitted = -1
        startLive()
        emit(StepLedger.today(context))
    }

    override fun onCancel(arguments: Any?) {
        stopLive()
        sink = null
    }

    private fun startLive() {
        if (liveRegistered || !StepSensor.permitted(context)) return
        // No batching: this is the number on screen, and it should move with the feet.
        liveRegistered = StepSensor.register(context, this, 0)
    }

    private fun stopLive() {
        if (!liveRegistered) return
        StepSensor.unregister(context, this)
        liveRegistered = false
        StepLedger.flush(context)
    }

    override fun onSensorChanged(event: SensorEvent) {
        val counter = event.values.firstOrNull()?.toLong() ?: return
        emit(StepLedger.record(context, counter, durable = false))
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit

    private fun emit(today: Int) {
        val day = StepLedger.dayKey(System.currentTimeMillis())
        if (today == lastEmitted && day == lastDay) return
        lastEmitted = today
        lastDay = day
        sink?.success(mapOf("day" to day, "steps" to today))
    }

    // --- Permissions ----------------------------------------------------------

    private fun requestActivity(result: MethodChannel.Result) {
        if (StepSensor.permitted(context)) {
            onActivityGranted()
            result.success("granted")
            return
        }
        if (pendingActivity != null) {
            result.error("busy", "A permission request is already showing.", null)
            return
        }
        pendingActivity = result
        activity.requestPermissions(
            arrayOf(Manifest.permission.ACTIVITY_RECOGNITION),
            REQUEST_ACTIVITY,
        )
    }

    private fun requestLocation(result: MethodChannel.Result) {
        val state = locationState()
        if (state == "granted") {
            result.success(state)
            return
        }
        if (pendingLocation != null) {
            result.error("busy", "A permission request is already showing.", null)
            return
        }
        pendingLocation = result
        activity.requestPermissions(
            arrayOf(
                Manifest.permission.ACCESS_FINE_LOCATION,
                Manifest.permission.ACCESS_COARSE_LOCATION,
            ),
            REQUEST_LOCATION,
        )
    }

    /** Returns true when the result was one of ours. */
    fun onRequestPermissionsResult(requestCode: Int): Boolean {
        when (requestCode) {
            REQUEST_ACTIVITY -> {
                val result = pendingActivity ?: return true
                pendingActivity = null
                if (StepSensor.permitted(context)) {
                    onActivityGranted()
                    result.success("granted")
                } else {
                    result.success(refusal(Manifest.permission.ACTIVITY_RECOGNITION))
                }
                return true
            }
            REQUEST_LOCATION -> {
                val result = pendingLocation ?: return true
                pendingLocation = null
                val state = locationState()
                result.success(
                    if (state == "denied") {
                        refusal(Manifest.permission.ACCESS_FINE_LOCATION)
                    } else {
                        state
                    },
                )
                return true
            }
        }
        return false
    }

    /**
     * After a refusal, "should show rationale" false means Android will not show
     * the dialog again — the user chose "don't ask again", or refused twice on
     * Android 11+. Only the system settings page can change it from there, so the
     * app has to say so instead of offering a button that does nothing.
     */
    private fun refusal(permission: String): String =
        if (activity.shouldShowRequestPermissionRationale(permission)) "denied" else "blocked"

    /**
     * "approximate" is its own answer because a route needs precise location:
     * with only coarse access every fix is kilometres wide and the recorder's
     * accuracy filter would drop all of them, leaving an empty map.
     */
    private fun locationState(): String = when {
        context.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED -> "granted"
        context.checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED -> "approximate"
        else -> "denied"
    }

    /** Counting starts the moment access is granted, not at the next resume. */
    private fun onActivityGranted() {
        StepCounterService.sync(context)
        if (sink != null) startLive()
        StepSensor.readOnce(context, READ_TIMEOUT_MS) { counter ->
            if (counter != null) emit(StepLedger.record(context, counter, durable = true))
        }
    }

    // --- Walks ----------------------------------------------------------------

    private fun startWalk(result: MethodChannel.Result) {
        if (locationState() != "granted") {
            result.success(mapOf("error" to "permission"))
            return
        }
        // Begun here, synchronously, rather than in the service's onStartCommand,
        // so the status Dart asks for a moment later already shows the walk.
        WalkRecorder.begin(context)
        if (!WalkService.start(activity)) {
            WalkRecorder.discard(context)
            result.success(mapOf("error" to "failed"))
            return
        }
        result.success(WalkRecorder.status(context, recording = true, gpsEnabled = WalkService.gpsOn(context)))
    }

    private fun walkStatus(): Map<String, Any?> {
        val recording = WalkService.running
        val gps = if (recording) WalkService.gpsEnabled else WalkService.gpsOn(context)
        return WalkRecorder.status(context, recording, gps)
    }

    // --- Helpers --------------------------------------------------------------

    private fun open(intent: Intent) {
        try {
            activity.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        } catch (error: Exception) {
            Log.w("StepChannel", "Could not open settings", error)
        }
    }

    /**
     * Runs file work off the main thread and answers on it. Route files can be
     * hundreds of kilobytes, and parsing them on the UI thread is a visible stall.
     */
    private fun background(result: MethodChannel.Result, work: () -> Any?) {
        Thread {
            val value = try {
                Result.success(work())
            } catch (error: Exception) {
                Result.failure(error)
            }
            main.post {
                value.fold(
                    onSuccess = { result.success(it) },
                    onFailure = { result.error("io", it.message, null) },
                )
            }
        }.start()
    }
}
