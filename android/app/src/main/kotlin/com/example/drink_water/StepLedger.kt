package com.example.drink_water

import android.content.Context
import android.content.SharedPreferences
import android.os.Build
import android.provider.Settings
import org.json.JSONObject
import java.util.Calendar
import java.util.Locale

/**
 * The day-by-day step history, and the only thing that ever writes it.
 *
 * Android's step counter is a single number: steps since the phone last booted.
 * It has no idea what a day is. This ledger turns readings of that number into
 * per-day totals by remembering the last reading and adding the difference to
 * the day it happened on.
 *
 * Several things read the sensor — the background counter service, the live
 * listener while the app is open, the walk recorder, a one-off read on resume —
 * and every one of them reports here rather than keeping its own tally. That is
 * what makes it safe for two of them to run at once: the second reading of the
 * same counter value finds a difference of zero.
 *
 * Kept in its own preferences file, not in `FlutterSharedPreferences`, because
 * Dart never touches it directly. Dart asks over the `drink_water/steps` channel,
 * so there is exactly one writer and no second in-memory copy to go stale.
 */
internal object StepLedger {

    private const val PREFS = "drink_water_steps"
    private const val KEY_LEDGER = "ledger_v1"
    private const val KEY_GOAL = "goal_v1"
    private const val KEY_STRIDE = "stride_cm_v1"
    private const val KEY_BACKGROUND = "background_v1"

    const val DEFAULT_GOAL = 8000
    const val MIN_GOAL = 500
    const val MAX_GOAL = 100_000
    const val DEFAULT_STRIDE_CM = 75
    /** Must match the Slider on the Steps page, which asserts outside its range. */
    const val MIN_STRIDE_CM = 40
    const val MAX_STRIDE_CM = 120

    /** About three years. A day is ~20 bytes, so this stays tiny. */
    private const val KEEP_DAYS = 1100

    /**
     * How often a live reading is written to disk. Skipping writes in between is
     * safe by construction: the memory copy and the disk copy each hold a
     * *matching* baseline and set of totals, so if the process dies with memory
     * ahead of disk, the next reading is simply measured against the older
     * baseline and the same steps get counted then. Nothing is lost and nothing
     * is counted twice — the one exception is a reboot inside the window, which
     * loses at most these fifteen seconds of steps.
     */
    private const val PERSIST_EVERY_MS = 15_000L

    /**
     * The fastest sustained cadence a person manages is around 200 steps a
     * minute. A difference far beyond that for the time that has passed is a
     * sensor glitch (some HALs report garbage after a firmware update), and is
     * dropped rather than dumped onto one day.
     */
    private const val MAX_STEPS_PER_MINUTE = 200L
    private const val GLITCH_ALLOWANCE = 1000L

    private class State(
        /** Last raw counter value seen, or -1 before the very first reading. */
        var counter: Long,
        /** Settings.Global.BOOT_COUNT at that reading, or -1 where unavailable. */
        var boot: Int,
        /** Wall-clock millis of that reading. */
        var at: Long,
        val days: MutableMap<String, Int>,
    )

    private var cached: State? = null
    private var persistedAt = 0L

    private fun prefs(context: Context): SharedPreferences =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    // --- Readings -------------------------------------------------------------

    /**
     * Folds one reading of the step counter into the history and returns today's
     * total afterwards.
     *
     * [durable] asks for a synchronous `commit()`. Receivers and one-off reads
     * want that, because their process can be gone the instant they return; the
     * live listeners pass false and are throttled to [PERSIST_EVERY_MS].
     */
    @Synchronized
    fun record(
        context: Context,
        counter: Long,
        durable: Boolean,
        now: Long = System.currentTimeMillis(),
    ): Int {
        val state = state(context)
        val boot = bootCount(context)

        // The first reading ever only sets the baseline. The counter may already
        // hold weeks of steps since the last boot, and none of them can be placed
        // on a day — so counting starts from here.
        if (state.counter < 0) {
            state.counter = counter
            state.boot = boot
            state.at = now
            write(context, state, durable = true, now = now)
            return todayOf(state, now)
        }

        // A changed boot count is the reliable signal; a counter that went
        // backwards catches the same thing on Android 6, which has no boot count.
        // Either way the counter restarted from zero, so all of it is new.
        val rebooted = (boot >= 0 && state.boot >= 0 && boot != state.boot) ||
            counter < state.counter
        var delta = if (rebooted) counter else counter - state.counter

        val minutes = ((now - state.at) / 60_000L).coerceAtLeast(1L)
        if (delta < 0 || delta > GLITCH_ALLOWANCE + minutes * MAX_STEPS_PER_MINUTE) {
            delta = 0
        }

        val dayChanged = dayKey(state.at) != dayKey(now)
        if (delta > 0) distribute(state.days, delta, state.at, now)

        state.counter = counter
        state.boot = boot
        state.at = now

        if (durable || rebooted || dayChanged || now - persistedAt >= PERSIST_EVERY_MS) {
            write(context, state, durable = durable || rebooted, now = now)
        }
        return todayOf(state, now)
    }

    /** Writes whatever the live listeners have held back. Called as they stop. */
    @Synchronized
    fun flush(context: Context) {
        val state = cached ?: return
        write(context, state, durable = true, now = System.currentTimeMillis())
    }

    /**
     * Spreads [delta] steps over the days between two readings, in proportion to
     * the time each day had in that span.
     *
     * Almost always the span sits inside one day and all of it lands there. It
     * only crosses midnight when readings were far apart — the counter service was
     * off, or the phone slept through — and then proportional is the honest
     * estimate: nobody knows when inside the gap the steps were taken.
     */
    private fun distribute(days: MutableMap<String, Int>, delta: Long, from: Long, to: Long) {
        if (to <= from || dayKey(from) == dayKey(to)) {
            add(days, dayKey(to), delta)
            return
        }

        val span = (to - from).toDouble()
        var cursor = from
        var remaining = delta
        // Bounded so a clock that jumped years cannot spin here; anything that old
        // is pruned anyway.
        var guard = KEEP_DAYS + 2
        while (cursor < to && guard-- > 0) {
            val boundary = startOfNextDay(cursor)
            val segmentEnd = if (boundary < to) boundary else to
            val share = if (segmentEnd >= to) {
                remaining
            } else {
                Math.round(delta * ((segmentEnd - cursor) / span))
                    .coerceIn(0L, remaining)
            }
            if (share > 0) add(days, dayKey(cursor), share)
            remaining -= share
            cursor = segmentEnd
        }
        if (remaining > 0) add(days, dayKey(to), remaining)
    }

    private fun add(days: MutableMap<String, Int>, key: String, steps: Long) {
        val total = (days[key] ?: 0).toLong() + steps
        days[key] = total.coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
    }

    // --- Reading the history --------------------------------------------------

    @Synchronized
    fun today(context: Context): Int = todayOf(state(context), System.currentTimeMillis())

    @Synchronized
    fun days(context: Context): Map<String, Int> = HashMap(state(context).days)

    /** Whether any reading has been taken yet — i.e. whether counting has begun. */
    @Synchronized
    fun started(context: Context): Boolean = state(context).counter >= 0

    // --- Backups --------------------------------------------------------------

    /**
     * Restores days from a backup.
     *
     * Merging keeps the larger of the two figures per day rather than adding
     * them, so importing the same backup twice — or a backup taken an hour ago —
     * cannot inflate anything. Replacing keeps the live baseline either way, so
     * steps walked since the last reading are still counted afterwards.
     */
    @Synchronized
    fun importDays(context: Context, incoming: Map<String, Int>, replace: Boolean) {
        val state = state(context)
        if (replace) state.days.clear()
        for ((key, value) in incoming) {
            if (!isDayKey(key) || value < 0) continue
            val existing = state.days[key] ?: 0
            state.days[key] = if (replace) value else maxOf(existing, value)
        }
        write(context, state, durable = true, now = System.currentTimeMillis())
    }

    /**
     * Forgets every day but keeps the baseline, so the history restarts at zero
     * from this moment instead of re-adding everything since the last reading.
     */
    @Synchronized
    fun clearDays(context: Context) {
        val state = state(context)
        state.days.clear()
        write(context, state, durable = true, now = System.currentTimeMillis())
    }

    // --- Preferences ----------------------------------------------------------

    fun goal(context: Context): Int =
        prefs(context).getInt(KEY_GOAL, DEFAULT_GOAL).coerceIn(MIN_GOAL, MAX_GOAL)

    fun setGoal(context: Context, goal: Int) {
        prefs(context).edit().putInt(KEY_GOAL, goal.coerceIn(MIN_GOAL, MAX_GOAL)).commit()
    }

    fun strideCm(context: Context): Int =
        prefs(context).getInt(KEY_STRIDE, DEFAULT_STRIDE_CM)
            .coerceIn(MIN_STRIDE_CM, MAX_STRIDE_CM)

    fun setStrideCm(context: Context, cm: Int) {
        prefs(context).edit()
            .putInt(KEY_STRIDE, cm.coerceIn(MIN_STRIDE_CM, MAX_STRIDE_CM))
            .commit()
    }

    /** On by default: the user asked for counting that survives the app closing. */
    fun backgroundEnabled(context: Context): Boolean =
        prefs(context).getBoolean(KEY_BACKGROUND, true)

    fun setBackgroundEnabled(context: Context, enabled: Boolean) {
        prefs(context).edit().putBoolean(KEY_BACKGROUND, enabled).commit()
    }

    // --- Storage --------------------------------------------------------------

    private fun state(context: Context): State {
        cached?.let { return it }
        val loaded = parse(prefs(context).getString(KEY_LEDGER, null))
        cached = loaded
        return loaded
    }

    /** Tolerant: a corrupt payload starts a fresh ledger rather than crashing a receiver. */
    private fun parse(raw: String?): State {
        if (raw.isNullOrEmpty()) return State(-1, -1, 0, HashMap())
        return try {
            val json = JSONObject(raw)
            val days = HashMap<String, Int>()
            val stored = json.optJSONObject("days")
            if (stored != null) {
                val keys = stored.keys()
                while (keys.hasNext()) {
                    val key = keys.next()
                    val value = stored.optInt(key, -1)
                    if (isDayKey(key) && value >= 0) days[key] = value
                }
            }
            State(
                counter = json.optLong("counter", -1),
                boot = json.optInt("boot", -1),
                at = json.optLong("at", 0),
                days = days,
            )
        } catch (_: Exception) {
            State(-1, -1, 0, HashMap())
        }
    }

    private fun write(context: Context, state: State, durable: Boolean, now: Long) {
        prune(state.days, now)
        val days = JSONObject()
        for ((key, value) in state.days) days.put(key, value)
        val json = JSONObject()
            .put("counter", state.counter)
            .put("boot", state.boot)
            .put("at", state.at)
            .put("days", days)

        val editor = prefs(context).edit().putString(KEY_LEDGER, json.toString())
        if (durable) editor.commit() else editor.apply()
        persistedAt = now
    }

    private fun prune(days: MutableMap<String, Int>, now: Long) {
        val cutoff = Calendar.getInstance().apply {
            timeInMillis = now
            add(Calendar.DAY_OF_YEAR, -KEEP_DAYS)
        }
        val oldest = dayKey(cutoff)
        // yyyy-MM-dd sorts as text in date order, so a string compare is enough.
        days.keys.removeAll { it < oldest }
    }

    // --- Calendar helpers -----------------------------------------------------

    private fun todayOf(state: State, now: Long): Int = state.days[dayKey(now)] ?: 0

    /**
     * The same `yyyy-MM-dd` local-time key Dart's `WaterEntry.dayKeyFor` builds,
     * with [Locale.US] so a Hindi or Arabic device still writes ASCII digits —
     * see [WidgetStore] for the bug that rule came from.
     */
    fun dayKey(millis: Long): String {
        val calendar = Calendar.getInstance().apply { timeInMillis = millis }
        return dayKey(calendar)
    }

    private fun dayKey(calendar: Calendar): String = String.format(
        Locale.US,
        "%04d-%02d-%02d",
        calendar.get(Calendar.YEAR),
        calendar.get(Calendar.MONTH) + 1,
        calendar.get(Calendar.DAY_OF_MONTH),
    )

    /**
     * Calendar arithmetic rather than adding 24 hours, so the boundary is the real
     * local midnight even on the two days a year that are 23 or 25 hours long.
     */
    fun startOfNextDay(millis: Long): Long {
        val calendar = Calendar.getInstance().apply {
            timeInMillis = millis
            set(Calendar.HOUR_OF_DAY, 0)
            set(Calendar.MINUTE, 0)
            set(Calendar.SECOND, 0)
            set(Calendar.MILLISECOND, 0)
            add(Calendar.DAY_OF_MONTH, 1)
        }
        return calendar.timeInMillis
    }

    private val dayKeyPattern = Regex("""\d{4}-\d{2}-\d{2}""")

    private fun isDayKey(key: String): Boolean = dayKeyPattern.matches(key)

    private fun bootCount(context: Context): Int {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return -1
        return try {
            Settings.Global.getInt(context.contentResolver, Settings.Global.BOOT_COUNT, -1)
        } catch (_: Exception) {
            -1
        }
    }
}
