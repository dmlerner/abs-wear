package dev.koit.abs_wear

import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * Channel `media_volume` (booksync fork): the media stream in whole system
 * steps, so the crown and the Controls buttons move exactly one step at a time
 * (the watch speaker has 15) instead of a fraction the system rounds unevenly.
 *
 * Every reply also names the output media plays on now (`output`: "speaker"
 * or e.g. "bt:Pixel Buds Pro:XX:XX:XX:XX:AB:CD"), so the app can remember its
 * own volume per output (app_volume.dart).
 */
object MediaVolume {
    private val mediaAttributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_MEDIA)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
        .build()

    @SuppressLint("InlinedApi")
    private val bluetoothTypes = setOf(
        AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
        AudioDeviceInfo.TYPE_BLE_HEADSET,
        AudioDeviceInfo.TYPE_BLE_SPEAKER,
        AudioDeviceInfo.TYPE_HEARING_AID,
    )

    /** The device media is routed to now, or null if the system won't say. */
    private fun mediaDevice(manager: AudioManager): AudioDeviceInfo? {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            try {
                manager.getAudioDevicesForAttributes(mediaAttributes).firstOrNull()?.let { return it }
            } catch (_: RuntimeException) {
                // Fall through to the device list.
            }
        }
        // Older systems: a connected Bluetooth output takes media.
        val outputs = manager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        return outputs.firstOrNull { it.type in bluetoothTypes }
            ?: outputs.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
    }

    /** A stable name for the output: the same headset gives the same key. */
    private fun outputKey(device: AudioDeviceInfo?): String = when {
        device == null -> "unknown"
        device.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "speaker"
        device.type in bluetoothTypes -> "bt:${device.productName}:${device.address}"
        else -> "type${device.type}:${device.productName}:${device.address}"
    }

    private fun state(manager: AudioManager) = mapOf(
        "index" to manager.getStreamVolume(AudioManager.STREAM_MUSIC),
        "max" to manager.getStreamMaxVolume(AudioManager.STREAM_MUSIC),
        "output" to outputKey(mediaDevice(manager)),
    )

    fun register(engine: FlutterEngine, context: Context) {
        MethodChannel(engine.dartExecutor.binaryMessenger, "media_volume")
            .setMethodCallHandler { call, result ->
                val manager = context.getSystemService(AudioManager::class.java)
                if (manager == null) {
                    result.error("unavailable", "no AudioManager", null)
                    return@setMethodCallHandler
                }
                val max = manager.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
                val current = manager.getStreamVolume(AudioManager.STREAM_MUSIC)
                fun setTo(next: Int) {
                    if (next != current && !manager.isVolumeFixed) {
                        // No flags: no system volume panel, no sound.
                        manager.setStreamVolume(AudioManager.STREAM_MUSIC, next, 0)
                    }
                    result.success(state(manager))
                }
                when (call.method) {
                    "get" -> result.success(state(manager))
                    // Read, clamp and set in one go, so fast turns can't race.
                    "step" -> setTo((current + (call.argument<Int>("steps") ?: 0)).coerceIn(0, max))
                    // App volume restore: only while media still goes to the
                    // output Dart looked up the value for, and never above
                    // `atMost` (the saved value), whatever happened meanwhile.
                    "set" -> {
                        val index = call.argument<Int>("index") ?: current
                        val atMost = call.argument<Int>("atMost") ?: index
                        val output = call.argument<String>("output")
                        if (output != null && output != outputKey(mediaDevice(manager))) {
                            result.success(state(manager))
                        } else {
                            setTo(minOf(index, atMost).coerceIn(0, max))
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }
}
