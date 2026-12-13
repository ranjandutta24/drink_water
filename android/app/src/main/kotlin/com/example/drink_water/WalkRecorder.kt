package com.example.drink_water

import android.content.Context
import android.location.Location
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/**
 * The walk being recorded right now, if there is one.
 *
 * Held apart from [WalkService] so that finishing a walk does not depend on the
 * service still being alive. The app's "Finish" button, the notification's
 * "Finish" action and a service the system killed all end up calling [finish]
 * here, and all of them get the same saved route.
 *
 * The session is mirrored to `walk_active.json` every few seconds, so an OEM task
 * killer that takes the process down mid-walk costs at most those seconds, and the
 * app can offer to finish or carry on when it next opens.
 */
internal object WalkRecorder {

    private const val ACTIVE_FILE = "walk_active.json"

    /**
     * Fixes worse than this are dropped. GPS under open sky is 3–10 m; 35 m keeps
     * a walk between buildings usable while rejecting the cell-tower-grade fixes
     * that would draw the route through the middle of a block.
     */
    private const val MAX_ACCURACY_M = 35f

    /** The first point is held to a tighter bar, since everything is measured from it. */
    private const val FIRST_FIX_ACCURACY_M = 20f

    /**
     * Movement below this between kept points is GPS wander, not walking. Without
     * it, standing at a crossing for a minute adds tens of metres of zigzag.
     */
    private const val MIN_STEP_M = 4.0

    /** Faster than this between two fixes is a glitch. 72 km/h covers running easily. */
    private const val MAX_SPEED_MPS = 20.0

    /** A fix older than this means the signal is gone, for the status display. */
    private const val FIX_FRESH_MS = 15_000L

    private const val PERSIST_EVERY_MS = 10_000L

    /** A walk shorter than a minute with no route is a mis-tap, not a walk. */
    private const val MIN_KEEP_MS = 60_000L

    class Session(val id: String, val startedAt: Long) {
        /** lat, lng, wall-clock millis. */
        val points = ArrayList<DoubleArray>()
        var distanceM = 0.0
        var stepBase = -1L
        var stepLatest = -1L

        /** Steps carried over a reboot mid-walk, when the counter restarted at zero. */
        var stepsCarried = 0L
        var lastFixAt = 0L
        var lastAccuracy = -1f

        val steps: Int
            get() {
                val live = if (stepBase >= 0) stepLatest - stepBase else 0L
                return (stepsCarried + live).coerceIn(0L, Int.MAX_VALUE.toLong()).toInt()
            }
    }

    private var session: Session? = null
    private var loaded = false
    private var persistedAt = 0L

    @Synchronized
    fun current(context: Context): Session? {
        if (!loaded) {
            session = readActive(context)
            loaded = true
        }
        return session
    }

    /** Starts a walk, or returns the one already under way. */
    @Synchronized
    fun begin(context: Context): Session {
        current(context)?.let { return it }
        val now = System.currentTimeMillis()
        val fresh = Session("walk$now", now)
        session = fresh
        persist(context, fresh)
        return fresh
    }

    @Synchronized
    fun onLocation(context: Context, location: Location) {
        val active = current(context) ?: return
        val now = System.currentTimeMillis()
        val accuracy = if (location.hasAccuracy()) location.accuracy else Float.MAX_VALUE
        active.lastAccuracy = if (location.hasAccuracy()) location.accuracy else -1f

        val last = active.points.lastOrNull()
        val limit = if (last == null) FIRST_FIX_ACCURACY_M else MAX_ACCURACY_M
        if (accuracy > limit) return

        val lat = location.latitude
        val lng = location.longitude
        if (last != null) {
            val moved = distance(last[0], last[1], lat, lng)
            if (moved < MIN_STEP_M) {
                // Still a good fix — the signal is fine, the walker is just standing.
                active.lastFixAt = now
                return
            }
            val seconds = (now - last[2].toLong()) / 1000.0
            if (seconds > 0 && moved / seconds > MAX_SPEED_MPS) return
            active.distanceM += moved
        }

        active.points.add(doubleArrayOf(lat, lng, now.toDouble()))
        active.lastFixAt = now
        maybePersist(context, active, now)
    }

    @Synchronized
    fun onSteps(context: Context, counter: Long) {
        val active = current(context) ?: return
        when {
            active.stepBase < 0 -> {
                active.stepBase = counter
                active.stepLatest = counter
            }
            counter < active.stepLatest -> {
                // Rebooted mid-walk: bank what was counted, restart from zero.
                active.stepsCarried += active.stepLatest - active.stepBase
                active.stepBase = 0
                active.stepLatest = counter
            }
            else -> active.stepLatest = counter
        }
        maybePersist(context, active, System.currentTimeMillis())
    }

    /**
     * Ends the walk and saves it. Returns the saved summary, a `discarded` marker
     * for a walk too short to keep, or null when nothing was being recorded.
     */
    @Synchronized
    fun finish(context: Context): JSONObject? {
        val active = current(context) ?: return null
        session = null
        activeFile(context).delete()

        val now = System.currentTimeMillis()
        if (now - active.startedAt < MIN_KEEP_MS && active.points.size < 2) {
            return JSONObject().put("discarded", true)
        }

        val walk = toJson(active, end = now)
        return if (WalkStore.save(context, walk)) WalkStore.summaryOf(walk) else null
    }

    @Synchronized
    fun discard(context: Context) {
        current(context) ?: return
        session = null
        activeFile(context).delete()
    }

    /** Writes the session now; called as the service stops. */
    @Synchronized
    fun persistNow(context: Context) {
        val active = session ?: return
        persist(context, active)
    }

    @Synchronized
    fun status(context: Context, recording: Boolean, gpsEnabled: Boolean): Map<String, Any?> {
        val active = current(context) ?: return mapOf("active" to false)
        val now = System.currentTimeMillis()
        return mapOf(
            "active" to true,
            // False when a walk is on record but no service is listening: the
            // process was killed. The app offers to finish it or carry on.
            "recording" to recording,
            "id" to active.id,
            "start" to active.startedAt,
            "steps" to active.steps,
            "distanceM" to active.distanceM,
            "points" to active.points.size,
            "hasFix" to (active.lastFixAt > 0 && now - active.lastFixAt < FIX_FRESH_MS),
            "accuracyM" to active.lastAccuracy.toDouble(),
            "gpsEnabled" to gpsEnabled,
        )
    }

    // --- Persistence ----------------------------------------------------------

    private fun maybePersist(context: Context, active: Session, now: Long) {
        if (now - persistedAt < PERSIST_EVERY_MS) return
        persist(context, active)
    }

    private fun persist(context: Context, active: Session) {
        val json = toJson(active, end = System.currentTimeMillis())
            .put("stepBase", active.stepBase)
            .put("stepLatest", active.stepLatest)
            .put("stepsCarried", active.stepsCarried)
        try {
            val target = activeFile(context)
            val temp = File(target.parentFile, target.name + ".tmp")
            temp.writeText(json.toString())
            temp.renameTo(target)
        } catch (_: Exception) {
            // Disk full or similar; the walk carries on in memory.
        }
        persistedAt = System.currentTimeMillis()
    }

    private fun readActive(context: Context): Session? {
        val file = activeFile(context)
        if (!file.exists()) return null
        return try {
            val json = JSONObject(file.readText())
            val restored = Session(json.getString("id"), json.getLong("start"))
            val points = json.optJSONArray("points") ?: JSONArray()
            for (i in 0 until points.length()) {
                val point = points.optJSONArray(i) ?: continue
                restored.points.add(
                    doubleArrayOf(
                        point.getDouble(0),
                        point.getDouble(1),
                        restored.startedAt + point.getDouble(2) * 1000,
                    ),
                )
            }
            restored.distanceM = json.optDouble("distanceM", 0.0)
            restored.stepBase = json.optLong("stepBase", -1)
            restored.stepLatest = json.optLong("stepLatest", -1)
            restored.stepsCarried = json.optLong("stepsCarried", 0)
            restored
        } catch (_: Exception) {
            file.delete()
            null
        }
    }

    private fun toJson(active: Session, end: Long): JSONObject {
        val points = JSONArray()
        for (point in active.points) {
            points.put(
                JSONArray()
                    .put(round6(point[0]))
                    .put(round6(point[1]))
                    .put(Math.round((point[2] - active.startedAt) / 1000.0)),
            )
        }
        return JSONObject()
            .put("id", active.id)
            .put("start", active.startedAt)
            .put("end", end)
            .put("steps", active.steps)
            .put("distanceM", Math.round(active.distanceM * 10) / 10.0)
            .put("points", points)
    }

    private fun activeFile(context: Context): File = File(context.filesDir, ACTIVE_FILE)

    /** Six decimals is about 11 cm — far below GPS error, and a third of the text. */
    private fun round6(value: Double): Double = Math.round(value * 1e6) / 1e6

    private fun distance(lat1: Double, lng1: Double, lat2: Double, lng2: Double): Double {
        val result = FloatArray(1)
        Location.distanceBetween(lat1, lng1, lat2, lng2, result)
        return result[0].toDouble()
    }
}
