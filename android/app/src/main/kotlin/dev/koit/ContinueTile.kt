package dev.koit.abs_wear

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import androidx.wear.tiles.TileService
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import java.io.File

/**
 * The "Continue listening" tile's link to Dart: the book a tap asked for, and tile refreshes.
 * booksync (todo 41zn): also tells Dart when the app was opened (see [appOpened]), so it can
 * play the last book.
 */
object ContinueTile {
    const val EXTRA_ITEM = "dev.koit.abs_wear.tile_item"
    const val EXTRA_EPISODE = "dev.koit.abs_wear.tile_episode"

    private var channel: MethodChannel? = null
    private var pending: Map<String, String?>? = null

    /** booksync (41zn): when the app was last opened ([SystemClock.elapsedRealtime]); 0 = taken. */
    private var openedAt = 0L

    /** An open older than this is dropped (e.g. one that came while signed out). */
    private const val OPEN_VALID_MS = 15_000L

    /** The activity left the foreground with the screen on (the user went elsewhere). */
    private var leftWhileInteractive = false

    private val main = Handler(Looper.getMainLooper())
    private var openQueued = false
    private var openSuppressed = false

    fun register(flutterEngine: FlutterEngine, context: Context) {
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "continue_tile").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "take" -> {
                        result.success(pending)
                        pending = null
                    }
                    "takeLaunch" -> {
                        val at = openedAt
                        openedAt = 0L
                        result.success(at != 0L && SystemClock.elapsedRealtime() - at < OPEN_VALID_MS)
                    }
                    "refresh" -> {
                        requestUpdate(context)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    /** Keeps a tile tap's book for Dart and tells a running app; [fresh] is false for a restored activity. */
    fun onLaunch(context: Context, intent: Intent?, fresh: Boolean) {
        // booksync (41zn): every activity start and new intent (launcher, media notification,
        // recents) opens the app; a tile tap's book, below, is the open instead (queueOpen skips
        // while it is pending). Not the tailnet adb hooks.
        queueOpen(context, suppress = intent?.hasExtra(Tailnet.EXTRA) == true)
        val id = intent?.getStringExtra(EXTRA_ITEM) ?: return
        val episode = intent.getStringExtra(EXTRA_EPISODE)
        intent.removeExtra(EXTRA_ITEM)
        intent.removeExtra(EXTRA_EPISODE)
        if (!fresh || intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return
        // booksync (41zn): on the charger the book opens without playing (see queueOpen).
        pending = mapOf(
            "id" to id,
            "episodeId" to episode,
            "plugged" to if (isPluggedIn(context)) "1" else null,
        )
        channel?.invokeMethod("open", null)
    }

    /**
     * booksync (41zn): the activity stopped. Only a stop with the screen on counts as leaving
     * the app (the crown button, another app, [leavingForWatchFace]); the screen going off does not, so a wrist raise
     * that brings the app back is not an open.
     */
    fun onStop(context: Context, changingConfigurations: Boolean) {
        val power = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
        leftWhileInteractive = !changingConfigurations &&
            (leavingForWatchFace || (power?.isInteractive ?: false))
        leavingForWatchFace = false
    }

    /**
     * booksync (7vf7): MainActivity moved itself behind the watch face as the screen dimmed.
     * That stop happens with the screen off, but it is a leave: the app no longer comes back
     * on a wrist raise, so the next return is the user opening it.
     */
    var leavingForWatchFace = false

    /** booksync (41zn): the stopped activity is back; an open if the user had left the app. */
    fun onRestart(context: Context) {
        if (leftWhileInteractive) queueOpen(context, suppress = false)
        leftWhileInteractive = false
    }

    /**
     * Marks an app open for Dart ("takeLaunch") and tells a running app ("open"), once the
     * activity's lifecycle step is over: a restart and the new intent that caused it are one open,
     * and a suppressed intent cancels it.
     *
     * Never while the watch is on its charger: that is when agents have adb (and install,
     * launch and test the app), and nobody listens on the charger. So a test launch never
     * starts audio on the real watch.
     */
    private fun queueOpen(context: Context, suppress: Boolean) {
        if (suppress) openSuppressed = true
        if (openQueued) return
        openQueued = true
        val app = context.applicationContext
        main.post {
            openQueued = false
            val skip = openSuppressed || pending != null || isPluggedIn(app)
            openSuppressed = false
            if (skip) return@post
            openedAt = SystemClock.elapsedRealtime()
            channel?.invokeMethod("open", null)
        }
    }

    private fun isPluggedIn(context: Context): Boolean = try {
        val battery = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        (battery?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0) != 0
    } catch (e: Exception) {
        false
    }

    fun requestUpdate(context: Context) {
        TileService.getUpdater(context).requestUpdate(ContinueTileService::class.java)
    }

    data class Book(val id: String, val episodeId: String?, val title: String, val author: String)

    /** First book of the cached Continue Listening shelf (JsonCache in Dart), or null when logged out or empty. */
    fun cachedBook(context: Context): Book? = try {
        readCachedBook(context)
    } catch (e: Exception) {
        null
    }

    private fun readCachedBook(context: Context): Book? {
        // Legacy shared_preferences: this file, keys prefixed "flutter.".
        val prefs = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        if (prefs.getString("flutter.token", null).isNullOrEmpty()) return null
        // The signed-in user's JsonCache key, set by LibraryPage and removed on logout and login.
        val key = prefs.getString("flutter.tileShelf", null)
        if (key.isNullOrEmpty()) return null
        // File name as in JsonCache._fileName.
        val file = File(File(context.filesDir, "json_cache"), key.replace(Regex("[^A-Za-z0-9_-]"), "_") + ".json")
        if (!file.isFile) return null
        val books = JSONArray(file.readText())
        for (i in 0 until books.length()) {
            val book = books.optJSONObject(i) ?: continue
            val id = book.optString("i")
            if (id.isEmpty()) continue
            return Book(
                id = id,
                episodeId = book.optString("e").ifEmpty { null },
                title = book.optString("t"),
                author = book.optString("a"),
            )
        }
        return null
    }
}
