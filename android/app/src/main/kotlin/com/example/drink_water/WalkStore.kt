package com.example.drink_water

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/**
 * Finished walks, one JSON file each, plus a small index of their summaries.
 *
 * Files rather than SharedPreferences because a route is big — a two-hour walk is
 * a couple of thousand points — and SharedPreferences rewrites its entire file on
 * every change. The index exists so the list of walks never has to open the route
 * files: the Steps page and the reports only ever want dates, distances and step
 * counts, and only the map wants the points.
 *
 * A walk on disk, which is also exactly what goes into a backup:
 *
 *     {"id": "walk1734012345678", "start": <epoch ms>, "end": <epoch ms>,
 *      "steps": 1540, "distanceM": 1210.4,
 *      "points": [[lat, lng, secondsSinceStart], ...]}
 *
 * Times are epoch milliseconds rather than ISO strings so there is no time-zone
 * question to get wrong between Kotlin and Dart. Point times are offsets from the
 * start, which keeps a long route a third smaller.
 */
internal object WalkStore {

    private const val DIR = "walks"
    private const val INDEX = "index.json"

    /** An id becomes a file name, so it may only ever be this. */
    private val idPattern = Regex("""[A-Za-z0-9_-]{1,64}""")

    private fun dir(context: Context): File =
        File(context.filesDir, DIR).apply { if (!exists()) mkdirs() }

    private fun fileFor(context: Context, id: String): File? {
        if (!idPattern.matches(id) || id == "index") return null
        return File(dir(context), "$id.json")
    }

    // --- Writing --------------------------------------------------------------

    @Synchronized
    fun save(context: Context, walk: JSONObject): Boolean {
        if (!isValid(walk)) return false
        val file = fileFor(context, walk.getString("id")) ?: return false
        if (!writeAtomically(file, walk.toString())) return false

        val index = readIndex(context)
        val summary = summaryOf(walk)
        val merged = JSONArray()
        for (i in 0 until index.length()) {
            val item = index.optJSONObject(i) ?: continue
            if (item.optString("id") != summary.getString("id")) merged.put(item)
        }
        merged.put(summary)
        writeIndex(context, merged)
        return true
    }

    @Synchronized
    fun delete(context: Context, id: String): Boolean {
        val file = fileFor(context, id) ?: return false
        val removed = !file.exists() || file.delete()
        val index = readIndex(context)
        val kept = JSONArray()
        for (i in 0 until index.length()) {
            val item = index.optJSONObject(i) ?: continue
            if (item.optString("id") != id) kept.put(item)
        }
        writeIndex(context, kept)
        return removed
    }

    @Synchronized
    fun clear(context: Context) {
        dir(context).listFiles()?.forEach { it.delete() }
    }

    /**
     * Restores walks from a backup and returns how many were taken.
     *
     * A walk whose id already exists is overwritten rather than duplicated: the
     * id is the start time, so a re-imported backup lands on the same files.
     */
    @Synchronized
    fun import(context: Context, items: JSONArray, replace: Boolean): Int {
        if (replace) clear(context)
        var count = 0
        for (i in 0 until items.length()) {
            val walk = items.optJSONObject(i) ?: continue
            if (!isValid(walk)) continue
            val file = fileFor(context, walk.getString("id")) ?: continue
            if (writeAtomically(file, walk.toString())) count++
        }
        rebuildIndex(context)
        return count
    }

    // --- Reading --------------------------------------------------------------

    /** Every walk's summary, newest first. */
    @Synchronized
    fun list(context: Context): JSONArray {
        val index = readIndex(context)
        val items = (0 until index.length()).mapNotNull { index.optJSONObject(it) }
            .sortedByDescending { it.optLong("start") }
        return JSONArray().apply { items.forEach { put(it) } }
    }

    @Synchronized
    fun get(context: Context, id: String): JSONObject? {
        val file = fileFor(context, id) ?: return null
        if (!file.exists()) return null
        return try {
            JSONObject(file.readText())
        } catch (_: Exception) {
            null
        }
    }

    /** Every walk in full, for a backup. Oldest first, so a file reads in order. */
    @Synchronized
    fun all(context: Context): JSONArray {
        val result = JSONArray()
        val summaries = list(context)
        for (i in summaries.length() - 1 downTo 0) {
            val id = summaries.optJSONObject(i)?.optString("id") ?: continue
            get(context, id)?.let { result.put(it) }
        }
        return result
    }

    // --- Shape ----------------------------------------------------------------

    fun summaryOf(walk: JSONObject): JSONObject = JSONObject()
        .put("id", walk.getString("id"))
        .put("start", walk.getLong("start"))
        .put("end", walk.getLong("end"))
        .put("steps", walk.optInt("steps", 0).coerceAtLeast(0))
        .put("distanceM", walk.optDouble("distanceM", 0.0).let { if (it.isNaN()) 0.0 else it })
        .put("pointCount", walk.optJSONArray("points")?.length() ?: 0)

    /**
     * The gate for anything coming in from a backup file, which is user-supplied
     * input: a bad entry is skipped, never allowed to become a file name or a
     * coordinate the map then chokes on.
     */
    private fun isValid(walk: JSONObject): Boolean {
        val id = walk.optString("id")
        if (!idPattern.matches(id) || id == "index") return false
        val start = walk.optLong("start", -1)
        val end = walk.optLong("end", -1)
        if (start <= 0 || end < start) return false
        val points = walk.optJSONArray("points") ?: return true
        for (i in 0 until points.length()) {
            val point = points.optJSONArray(i) ?: return false
            if (point.length() < 3) return false
            val lat = point.optDouble(0)
            val lng = point.optDouble(1)
            if (lat.isNaN() || lng.isNaN()) return false
            if (lat < -90 || lat > 90 || lng < -180 || lng > 180) return false
        }
        return true
    }

    // --- Index ----------------------------------------------------------------

    private fun readIndex(context: Context): JSONArray {
        val file = File(dir(context), INDEX)
        if (!file.exists()) return rebuildIndex(context)
        return try {
            JSONArray(file.readText())
        } catch (_: Exception) {
            rebuildIndex(context)
        }
    }

    /** Recreated from the route files themselves if it is missing or corrupt. */
    private fun rebuildIndex(context: Context): JSONArray {
        val index = JSONArray()
        dir(context).listFiles()?.forEach { file ->
            if (file.name == INDEX || !file.name.endsWith(".json")) return@forEach
            try {
                val walk = JSONObject(file.readText())
                if (isValid(walk)) index.put(summaryOf(walk))
            } catch (_: Exception) {
                // A half-written file from a crash; leave it out of the list.
            }
        }
        writeIndex(context, index)
        return index
    }

    private fun writeIndex(context: Context, index: JSONArray) {
        writeAtomically(File(dir(context), INDEX), index.toString())
    }

    /**
     * Write to a sibling and rename over the target, so a crash mid-write leaves
     * the old file intact instead of half a route. On Android's filesystems
     * `renameTo` is rename(2), which replaces an existing target in one step —
     * deleting the target first would reopen exactly the window this closes.
     */
    private fun writeAtomically(target: File, text: String): Boolean {
        val temp = File(target.parentFile, target.name + ".tmp")
        return try {
            temp.writeText(text)
            temp.renameTo(target)
        } catch (_: Exception) {
            temp.delete()
            false
        }
    }
}
