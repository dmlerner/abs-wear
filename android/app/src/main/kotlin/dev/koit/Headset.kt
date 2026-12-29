package dev.koit.abs_wear

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel

/**
 * booksync fork (todo vyae): event channel `booksync/headset`, the battery of
 * the Bluetooth headphones connected now, for the player's top badge.
 *
 * Each event is null (no Bluetooth audio device) or a map:
 * `name` (the device's alias), `level` (0..100, or null when the device
 * doesn't report one), `permission` (false until BLUETOOTH_CONNECT is
 * granted; then name is the audio route's product name and level is null).
 *
 * The level is what the system Bluetooth stack last heard from the device
 * (HFP AT+IPHONEACCEV / XEVENT or the LE Battery Service), the same number
 * the system's Bluetooth settings show. There is no public API for it:
 * [BluetoothDevice.getBatteryLevel] is hidden but on the unsupported
 * (greylist) hidden-API list, so reflection works; the
 * `BATTERY_LEVEL_CHANGED` broadcast (also hidden, delivered to receivers
 * holding BLUETOOTH_CONNECT) keeps it current between reads. Nothing is
 * polled from the headphones: both just read the stack's cached value.
 *
 * Only while Dart listens (the player page is shown): a receiver, an audio
 * device callback and a 60 s refresh, all dropped on cancel.
 */
object Headset {
    private const val ACTION_BATTERY_LEVEL_CHANGED =
        "android.bluetooth.device.action.BATTERY_LEVEL_CHANGED"
    private const val EXTRA_BATTERY_LEVEL = "android.bluetooth.device.extra.BATTERY_LEVEL"
    private const val ACTION_LE_AUDIO_CONNECTION_STATE_CHANGED =
        "android.bluetooth.action.LE_AUDIO_CONNECTION_STATE_CHANGED"
    private const val ACTION_HEARING_AID_CONNECTION_STATE_CHANGED =
        "android.bluetooth.hearingaid.profile.action.CONNECTION_STATE_CHANGED"
    private const val ACTION_A2DP_CONNECTION_STATE_CHANGED =
        "android.bluetooth.a2dp.profile.action.CONNECTION_STATE_CHANGED"
    private const val ACTION_HEADSET_CONNECTION_STATE_CHANGED =
        "android.bluetooth.headset.profile.action.CONNECTION_STATE_CHANGED"
    private const val REFRESH_MS = 60_000L

    @SuppressLint("InlinedApi")
    private val audioTypes = setOf(
        AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
        AudioDeviceInfo.TYPE_BLE_HEADSET,
        AudioDeviceInfo.TYPE_BLE_SPEAKER,
        AudioDeviceInfo.TYPE_HEARING_AID,
    )

    // A2DP first: the profile that plays the book. LE_AUDIO = 22,
    // HEARING_AID = 21; HEADSET (call audio) last.
    private val profiles = listOf(BluetoothProfile.A2DP, 22, 21, BluetoothProfile.HEADSET)

    private var watcher: Watcher? = null
    private var engineRef: java.lang.ref.WeakReference<FlutterEngine>? = null

    /**
     * Once per engine: audio_service's cached engine outlives the activity
     * and Dart keeps its subscription, so a handler set by a later activity
     * would never see onListen (same as the crown channel).
     */
    fun register(engine: FlutterEngine, context: Context) {
        if (engineRef?.get() === engine) return
        engineRef = java.lang.ref.WeakReference(engine)
        // One line per start: whether this build lets us read the level
        // (hidden-API policy denies getMethod with NoSuchMethodException).
        val reflect = try {
            BluetoothDevice::class.java.getMethod("getBatteryLevel")
            "ok"
        } catch (e: Exception) {
            "blocked: $e"
        }
        android.util.Log.i("booksync.headset", "getBatteryLevel reflection $reflect")
        EventChannel(engine.dartExecutor.binaryMessenger, "booksync/headset")
            .setStreamHandler(Watcher(context.applicationContext).also { watcher = it })
    }

    /** BLUETOOTH_CONNECT was just granted (MainActivity). */
    fun onPermissionGranted() {
        watcher?.refresh()
    }

    fun hasPermission(context: Context): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            context.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) ==
            PackageManager.PERMISSION_GRANTED

    @SuppressLint("MissingPermission", "DiscouragedPrivateApi")
    private fun batteryLevel(device: BluetoothDevice): Int? = try {
        val v = BluetoothDevice::class.java.getMethod("getBatteryLevel").invoke(device) as Int
        if (v in 0..100) v else null
    } catch (e: Exception) {
        null
    }

    private class Watcher(private val context: Context) : EventChannel.StreamHandler {
        private val main = Handler(Looper.getMainLooper())
        private var events: EventChannel.EventSink? = null
        private var last: Any? = Unit
        private val proxies = mutableMapOf<Int, BluetoothProfile>()

        /** Levels from BATTERY_LEVEL_CHANGED, by address (fallback for reads). */
        private val heard = mutableMapOf<String, Int>()
        private var receiverOn = false

        private val receiver = object : BroadcastReceiver() {
            override fun onReceive(c: Context, intent: Intent) {
                if (intent.action == ACTION_BATTERY_LEVEL_CHANGED) {
                    @Suppress("DEPRECATION")
                    val d = intent.getParcelableExtra<BluetoothDevice>(BluetoothDevice.EXTRA_DEVICE)
                    val level = intent.getIntExtra(EXTRA_BATTERY_LEVEL, -1)
                    if (d != null) {
                        if (level in 0..100) heard[d.address] = level else heard.remove(d.address)
                    }
                }
                // Profile connections settle a moment after ACL events.
                refresh()
                main.postDelayed({ refresh() }, 1500)
            }
        }

        private val audioCallback = object : AudioDeviceCallback() {
            override fun onAudioDevicesAdded(added: Array<out AudioDeviceInfo>) = refresh()
            override fun onAudioDevicesRemoved(removed: Array<out AudioDeviceInfo>) = refresh()
        }

        private val tick = object : Runnable {
            override fun run() {
                refresh()
                main.postDelayed(this, REFRESH_MS)
            }
        }

        override fun onListen(arguments: Any?, sink: EventChannel.EventSink) {
            events = sink
            last = Unit
            context.getSystemService(AudioManager::class.java)
                ?.registerAudioDeviceCallback(audioCallback, main)
            startBluetooth()
            main.postDelayed(tick, REFRESH_MS)
            refresh()
        }

        override fun onCancel(arguments: Any?) {
            events = null
            main.removeCallbacksAndMessages(null)
            context.getSystemService(AudioManager::class.java)
                ?.unregisterAudioDeviceCallback(audioCallback)
            if (receiverOn) {
                try {
                    context.unregisterReceiver(receiver)
                } catch (_: IllegalArgumentException) {
                }
                receiverOn = false
            }
            val adapter = adapter()
            for ((profile, proxy) in proxies) {
                try {
                    adapter?.closeProfileProxy(profile, proxy)
                } catch (_: RuntimeException) {
                }
            }
            proxies.clear()
        }

        private fun adapter(): BluetoothAdapter? =
            context.getSystemService(BluetoothManager::class.java)?.adapter

        /** Receiver and profile proxies; both need BLUETOOTH_CONNECT. */
        @SuppressLint("UnspecifiedRegisterReceiverFlag")
        private fun startBluetooth() {
            if (!hasPermission(context) || events == null) return
            if (!receiverOn) {
                val filter = IntentFilter().apply {
                    addAction(ACTION_BATTERY_LEVEL_CHANGED)
                    addAction(BluetoothDevice.ACTION_ACL_CONNECTED)
                    addAction(BluetoothDevice.ACTION_ACL_DISCONNECTED)
                    addAction(BluetoothAdapter.ACTION_STATE_CHANGED)
                    addAction(ACTION_A2DP_CONNECTION_STATE_CHANGED)
                    addAction(ACTION_HEADSET_CONNECTION_STATE_CHANGED)
                    addAction(ACTION_LE_AUDIO_CONNECTION_STATE_CHANGED)
                    addAction(ACTION_HEARING_AID_CONNECTION_STATE_CHANGED)
                }
                // System broadcasts reach a not-exported receiver.
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    context.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
                } else {
                    context.registerReceiver(receiver, filter)
                }
                receiverOn = true
            }
            val adapter = adapter() ?: return
            for (profile in profiles) {
                if (proxies.containsKey(profile)) continue
                try {
                    adapter.getProfileProxy(
                        context,
                        object : BluetoothProfile.ServiceListener {
                            override fun onServiceConnected(p: Int, proxy: BluetoothProfile) {
                                main.post {
                                    if (events == null) {
                                        adapter.closeProfileProxy(p, proxy)
                                    } else {
                                        proxies[p] = proxy
                                        refresh()
                                    }
                                }
                            }

                            override fun onServiceDisconnected(p: Int) {
                                main.post {
                                    proxies.remove(p)
                                    refresh()
                                }
                            }
                        },
                        profile,
                    )
                } catch (_: RuntimeException) {
                    // Profile not supported on this build.
                }
            }
        }

        fun refresh() {
            if (Looper.myLooper() != Looper.getMainLooper()) {
                main.post { refresh() }
                return
            }
            val sink = events ?: return
            startBluetooth()
            val now = state()
            if (now != last) {
                last = now
                sink.success(now)
            }
        }

        private fun audioOutputs(): List<AudioDeviceInfo> =
            context.getSystemService(AudioManager::class.java)
                ?.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
                ?.filter { it.type in audioTypes }
                .orEmpty()

        @SuppressLint("MissingPermission")
        private fun state(): Map<String, Any?>? {
            val outputs = audioOutputs()
            if (!hasPermission(context)) {
                val out = outputs.firstOrNull() ?: return null
                MainActivity.askForBluetooth()
                return mapOf(
                    "name" to out.productName?.toString().orEmpty(),
                    "level" to null,
                    "permission" to false,
                )
            }
            if (adapter()?.isEnabled != true) return null
            val connected = profiles.flatMap { p ->
                try {
                    proxies[p]?.connectedDevices.orEmpty()
                } catch (_: RuntimeException) {
                    emptyList()
                }
            }.distinctBy { it.address }
            // The device media is routed to, if it is one of them.
            val routed = outputs.map { it.address }.toSet()
            val device = connected.firstOrNull { it.address in routed }
                ?: connected.firstOrNull()
            if (device == null) {
                // Proxies not bound yet, but an audio route exists: show the
                // name; the proxy callback refreshes.
                val out = outputs.firstOrNull() ?: return null
                return mapOf(
                    "name" to out.productName?.toString().orEmpty(),
                    "level" to null,
                    "permission" to true,
                )
            }
            val name = try {
                device.alias ?: device.name
            } catch (_: SecurityException) {
                null
            }
            return mapOf(
                "name" to (name ?: device.address),
                "level" to (batteryLevel(device) ?: heard[device.address]),
                "permission" to true,
            )
        }
    }
}
