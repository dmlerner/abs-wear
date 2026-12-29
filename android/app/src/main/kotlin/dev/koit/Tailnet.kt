package dev.koit.abs_wear

import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.util.Log
import dev.koit.booksync.tsbridge.InterfaceSource
import dev.koit.booksync.tsbridge.Tsbridge
import java.net.Inet6Address
import java.net.NetworkInterface

/**
 * booksync fork: the server URL is http://127.0.0.1:13378, served by the Go
 * bridge in android/tsnet (tsbridge AAR). It forwards each connection to ABS
 * directly when reachable (home LAN, or a system VPN already up) and otherwise
 * through an embedded userspace Tailscale node that starts on demand and
 * stops after 2 min without tunnel traffic. Ticket BSYNC-fm7s7v.
 *
 * Test/maintenance hooks (adb, release build):
 *   am start -n dev.koit.abs_wear.booksync/dev.koit.abs_wear.MainActivity --es booksync_tailnet <cmd>
 * cmd: auto | tailnet (always tunnel) | direct (never) | login (bring the
 * node up; the login URL is logged) | status. Status goes to logcat tag
 * "booksync-tailnet"; events to <external files>/tsbridge.jsonl (mode 0660,
 * so adb shell can read it). While Android blocks the app's network
 * (background, Data Saver) the bridge fails connections fast and never starts
 * the node (BSYNC-yrd07l).
 */
object Tailnet {
    private const val TAG = "booksync-tailnet"
    private const val HOSTNAME = "booksync-watch"
    const val EXTRA = "booksync_tailnet"

    @Volatile private var started = false

    /** Starts the local listener once per process. Cheap; no node yet. */
    fun start(context: Context) {
        if (started) return
        synchronized(this) {
            if (started) return
            started = true
        }
        val app = context.applicationContext
        Tsbridge.setInterfaceSource(object : InterfaceSource {
            override fun interfaces(): String = interfacesString()
        })
        watchDefaultRoute(app)
        val logDir = (app.getExternalFilesDir(null) ?: app.filesDir).path
        try {
            Tsbridge.start(app.filesDir.path, logDir, hostname(app))
        } catch (e: Exception) {
            Log.w(TAG, "start failed: $e")
        }
        Log.i(TAG, "status ${Tsbridge.status()}")
    }

    fun status(): String = Tsbridge.status()

    /** Handles the adb hook extra, if present. */
    fun onIntent(context: Context, intent: Intent?) {
        val cmd = intent?.getStringExtra(EXTRA) ?: return
        start(context)
        when (cmd) {
            "auto", "tailnet", "direct" -> Tsbridge.setMode(cmd)
            "login" -> Tsbridge.login()
        }
        Log.i(TAG, "$cmd -> status ${Tsbridge.status()}")
    }

    /** The emulator gets its own node name so it never shares the watch's. */
    private fun hostname(context: Context): String =
        if (android.os.Build.FINGERPRINT.contains("generic") ||
            android.os.Build.HARDWARE.contains("ranchu")
        ) "$HOSTNAME-emu" else HOSTNAME

    // Fed to the bridge as "blocked" (BSYNC-yrd07l): Android blocks this
    // uid's network (in the background without a foreground service, Data
    // Saver) or there is no default network. Either way a failed direct dial
    // doesn't mean "away from home", so the tailnet node must not start.
    @Volatile private var uidBlocked = false
    @Volatile private var defaultNet: Network? = null

    @Synchronized private fun pushBlocked() {
        val why = when {
            uidBlocked -> "android"
            defaultNet == null -> "no network"
            else -> ""
        }
        Log.i(TAG, "network blocked=${why.isNotEmpty()} $why")
        Tsbridge.setNetworkBlocked(why.isNotEmpty(), why)
    }

    private fun watchDefaultRoute(context: Context) {
        val manager = context.getSystemService(ConnectivityManager::class.java) ?: return
        try {
            manager.registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    defaultNet = network
                    pushBlocked()
                }

                override fun onLost(network: Network) {
                    if (network == defaultNet) {
                        defaultNet = null
                        pushBlocked()
                    }
                }

                override fun onLinkPropertiesChanged(network: Network, lp: LinkProperties) {
                    Tsbridge.setDefaultRoute(lp.interfaceName ?: "")
                }

                // Delivered right after onAvailable and on every change.
                override fun onBlockedStatusChanged(network: Network, blocked: Boolean) {
                    uidBlocked = blocked
                    pushBlocked()
                }
            })
            // No callback comes while there is no network at all.
            if (manager.activeNetwork == null) pushBlocked()
        } catch (e: RuntimeException) {
            Log.w(TAG, "no default network callback: $e")
        }
    }

    /**
     * Same format as the Tailscale Android app: "name index mtu up broadcast
     * loopback pointToPoint multicast | addr/prefix ...", one per line.
     */
    private fun interfacesString(): String {
        val sb = StringBuilder()
        try {
            for (nif in NetworkInterface.getNetworkInterfaces() ?: return "") {
                try {
                    sb.append(nif.name).append(' ').append(nif.index).append(' ')
                        .append(nif.mtu).append(' ').append(nif.isUp).append(' ')
                        .append(nif.supportsMulticast()).append(' ')
                        .append(nif.isLoopback).append(' ').append(nif.isPointToPoint)
                        .append(' ').append(nif.supportsMulticast()).append(" |")
                    for (ia in nif.interfaceAddresses) {
                        val addr = ia.address ?: continue
                        val host = if (addr is Inet6Address) {
                            addr.hostAddress?.substringBefore('%')
                        } else {
                            addr.hostAddress
                        }
                        sb.append(' ').append(host).append('/').append(ia.networkPrefixLength.toInt())
                    }
                    sb.append('\n')
                } catch (e: Exception) {
                    // Interface went away mid-scan.
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "interfaces: $e")
        }
        return sb.toString()
    }
}
