package com.yingbox.player

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.media.AudioManager
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import kotlin.math.abs
import kotlin.math.roundToInt

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "yingbox/device")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "brightness" -> result.success(currentBrightness())
                    "setBrightness" -> {
                        val v = (call.arguments as? Number)?.toFloat() ?: 0.5f
                        val lp = window.attributes
                        lp.screenBrightness = v.coerceIn(0.02f, 1f)
                        window.attributes = lp
                        result.success(null)
                    }
                    "rotation" -> result.success(
                        windowManager.defaultDisplay.rotation
                    )
                    "autoRotate" -> result.success(
                        Settings.System.getInt(
                            contentResolver,
                            Settings.System.ACCELEROMETER_ROTATION,
                            1
                        ) == 1
                    )
                    "isLandscape" -> readLandscape(result)
                    "volume" -> result.success(currentVolume())
                    "setVolume" -> {
                        val v = (call.arguments as? Number)?.toFloat() ?: 0.5f
                        val am = getSystemService(Context.AUDIO_SERVICE) as AudioManager
                        val max = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
                        val idx = (v.coerceIn(0f, 1f) * max).roundToInt()
                        am.setStreamVolume(AudioManager.STREAM_MUSIC, idx, 0)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    /** 读一次重力方向：横向握持返回 true（与系统是否锁定无关，400ms 内无数据按竖屏） */
    private fun readLandscape(result: MethodChannel.Result) {
        val sm = getSystemService(Context.SENSOR_SERVICE) as SensorManager
        val sensor = sm.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)
        if (sensor == null) {
            result.success(false)
            return
        }
        var replied = false
        fun reply(land: Boolean) {
            if (replied) return
            replied = true
            result.success(land)
        }
        val listener = object : SensorEventListener {
            override fun onSensorChanged(event: SensorEvent) {
                sm.unregisterListener(this)
                reply(abs(event.values[0]) > abs(event.values[1]))
            }

            override fun onAccuracyChanged(s: Sensor?, accuracy: Int) {}
        }
        sm.registerListener(listener, sensor, SensorManager.SENSOR_DELAY_UI)
        Handler(Looper.getMainLooper()).postDelayed({
            sm.unregisterListener(listener)
            reply(false)
        }, 400)
    }

    private fun currentBrightness(): Double {
        val w = window.attributes.screenBrightness
        if (w >= 0f) return w.toDouble()
        return try {
            Settings.System.getInt(
                contentResolver,
                Settings.System.SCREEN_BRIGHTNESS
            ) / 255.0
        } catch (e: Exception) {
            0.5
        }
    }

    private fun currentVolume(): Double {
        val am = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val max = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
        if (max <= 0) return 0.5
        return am.getStreamVolume(AudioManager.STREAM_MUSIC).toDouble() / max
    }
}
