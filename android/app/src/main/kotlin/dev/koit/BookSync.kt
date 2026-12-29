package dev.koit.abs_wear

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.TrafficStats
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.StatFs
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

/**
 * booksync fork additions (see README "booksync fork"):
 * - transport: how the default network reaches the server, for the
 *   streaming indicator ("wifi", "cellular", "bluetooth" (phone proxy),
 *   "other", or "none").
 * - freeBytes: free space on the filesystem holding a path (download check).
 * - uidRxBytes / uidTxBytes: this app's network bytes since boot (metrics).
 * - tailnetStatus: the 127.0.0.1 bridge's state as JSON (see [Tailnet]).
 * - event channel "booksync/network": one event each time the app gets a
 *   usable default network again (available and not blocked by Android),
 *   so a sync that failed offline is retried right away (BSYNC-e9ner3).
 */
object BookSync {
    fun register(engine: FlutterEngine, context: Context) {
        val app = context.applicationContext
        // The 127.0.0.1:13378 server listener, before Dart's first request.
        Tailnet.start(app)
        MethodChannel(engine.dartExecutor.binaryMessenger, "booksync")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "transport" -> result.success(transport(app))
                    "freeBytes" -> {
                        val path = call.argument<String>("path") ?: app.filesDir.path
                        result.success(
                            try {
                                StatFs(path).availableBytes
                            } catch (e: IllegalArgumentException) {
                                -1L
                            },
                        )
                    }
                    "uidRxBytes" -> result.success(TrafficStats.getUidRxBytes(Process.myUid()))
                    "uidTxBytes" -> result.success(TrafficStats.getUidTxBytes(Process.myUid()))
                    "tailnetStatus" -> result.success(Tailnet.status())
                    // Where a touch must not start the system swipe-back
                    // (the chapter seek bar): [left, top, right, bottom] in
                    // window pixels, or empty for nowhere.
                    "noSwipeBack" -> {
                        val r = call.arguments as? List<*>
                        MainActivity.noSwipeBack =
                            if (r == null || r.size != 4) null
                            else android.graphics.RectF(
                                (r[0] as Number).toFloat(),
                                (r[1] as Number).toFloat(),
                                (r[2] as Number).toFloat(),
                                (r[3] as Number).toFloat(),
                            )
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        EventChannel(engine.dartExecutor.binaryMessenger, "booksync/network")
            .setStreamHandler(NetworkUps(app))
    }

    /** Emits "up" when the default network becomes usable for this app. */
    private class NetworkUps(private val context: Context) : EventChannel.StreamHandler {
        private val main = Handler(Looper.getMainLooper())
        private var callback: ConnectivityManager.NetworkCallback? = null

        override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
            val manager = context.getSystemService(ConnectivityManager::class.java) ?: return
            val cb = object : ConnectivityManager.NetworkCallback() {
                private var current: Network? = null
                private var blocked = false
                private var usable = false

                private fun update() {
                    val now = current != null && !blocked
                    if (now && !usable) main.post { events.success("up") }
                    usable = now
                }

                override fun onAvailable(network: Network) {
                    current = network
                    // onBlockedStatusChanged follows right away (API 29+).
                    blocked = false
                    update()
                }

                override fun onLost(network: Network) {
                    if (network == current) {
                        current = null
                        update()
                    }
                }

                override fun onBlockedStatusChanged(network: Network, blocked: Boolean) {
                    this.blocked = blocked
                    update()
                }
            }
            try {
                manager.registerDefaultNetworkCallback(cb)
                callback = cb
            } catch (e: RuntimeException) {
                events.error("unavailable", e.toString(), null)
            }
        }

        override fun onCancel(arguments: Any?) {
            val cb = callback ?: return
            callback = null
            val manager = context.getSystemService(ConnectivityManager::class.java) ?: return
            try {
                manager.unregisterNetworkCallback(cb)
            } catch (e: IllegalArgumentException) {
                // Not registered.
            }
        }
    }

    private fun transport(context: Context): String {
        val manager = context.getSystemService(ConnectivityManager::class.java) ?: return "none"
        val network = manager.activeNetwork ?: return "none"
        val caps = manager.getNetworkCapabilities(network) ?: return "none"
        return when {
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_BLUETOOTH) -> "bluetooth"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "wifi"
            else -> "other"
        }
    }
}
