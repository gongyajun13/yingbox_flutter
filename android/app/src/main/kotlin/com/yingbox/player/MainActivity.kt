package com.yingbox.player

import android.app.PictureInPictureParams
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Rect
import android.os.Build
import android.util.Rational
import android.os.Handler
import android.os.Looper
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.media.AudioManager
import android.net.Uri
import android.provider.OpenableColumns
import android.provider.Settings
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import kotlin.math.abs
import kotlin.math.roundToInt

class MainActivity : FlutterActivity() {
    private var pipChannel: MethodChannel? = null
    private var pipRatio: Rational? = null
    private var autoPip = false

    private fun supportsPip(): Boolean = Build.VERSION.SDK_INT >= 26 &&
        packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)

    override fun getInitialRoute(): String? {
        externalVideoRoute(intent)?.let { return it }
        if (intent?.action == OPEN_DOWNLOADS) return "/downloads"
        return super.getInitialRoute()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        externalVideoRoute(intent)?.let {
            flutterEngine?.navigationChannel?.pushRouteInformation(it)
            return
        }
        if (intent.action == OPEN_DOWNLOADS) {
            flutterEngine?.navigationChannel?.pushRouteInformation("/downloads")
        }
    }

    /**
     * 第三方 ACTION_VIEW 打开本地视频：把外部 uri 转成播放页路由。
     *
     * 优先用 ContentResolver 查显示名（content:// 地址无后缀，播放侧按
     * 显示名判断 rmvb 等格式是否走 ijk）。读权限由来源方临时授予，若
     * 同时给了持久授权则一并保存。
     */
    private fun externalVideoRoute(intent: Intent?): String? {
        if (intent?.action != Intent.ACTION_VIEW) return null
        val uri = intent.data
            ?: intent.clipData?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.uri
            ?: return null
        if (uri.scheme != "content" && uri.scheme != "file") return null
        if (intent.flags and Intent.FLAG_GRANT_READ_URI_PERMISSION != 0 &&
            intent.flags and Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION != 0
        ) {
            runCatching {
                contentResolver.takePersistableUriPermission(
                    uri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION,
                )
            }
        }
        val name = runCatching {
            contentResolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    cursor.getString(cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME))
                } else null
            }
        }.getOrNull()?.takeIf { it.isNotBlank() }
            ?: uri.lastPathSegment
                ?.substringAfterLast('/')
                ?.substringAfterLast(':')
                ?.takeIf { it.isNotBlank() }
            ?: "外部视频"
        return "/player?uri=${Uri.encode(uri.toString())}&title=${Uri.encode(name)}"
    }

    private companion object {
        const val OPEN_DOWNLOADS = "com.yingbox.player.download.OPEN_DOWNLOADS"
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        pipChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "yingbox/pip").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "supported" -> result.success(supportsPip())
                    "active" -> result.success(supportsPip() && isInPictureInPictureMode)
                    "configure" -> {
                        val width = call.argument<Int>("width") ?: 0
                        val height = call.argument<Int>("height") ?: 0
                        autoPip = call.argument<Boolean>("auto") == true && width > 0 && height > 0
                        pipRatio = if (width > 0 && height > 0) {
                            val ratio = width.toDouble() / height
                            when {
                                ratio > 2.39 -> Rational(239, 100)
                                ratio < 1 / 2.39 -> Rational(100, 239)
                                else -> Rational(width, height)
                            }
                        } else null
                        if (supportsPip()) runCatching { setPictureInPictureParams(pipParams()) }
                        result.success(null)
                    }
                    "enter" -> result.success(enterPip())
                    else -> result.notImplemented()
                }
            }
        }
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
                    // 离开播放页时清掉手势期覆盖的窗口亮度，回到系统亮度
                    "resetBrightness" -> {
                        val lp = window.attributes
                        lp.screenBrightness = WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
                        window.attributes = lp
                        result.success(null)
                    }
                    // 播放页常亮：FLAG_KEEP_SCREEN_ON 只作用于本 Activity，退出即失效
                    "keepScreenOn" -> {
                        val on = call.arguments as? Boolean ?: false
                        if (on) {
                            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        } else {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        }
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

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        pipChannel?.setMethodCallHandler(null)
        pipChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        if (Build.VERSION.SDK_INT < 31 && autoPip) enterPip()
    }

    override fun onPictureInPictureModeChanged(active: Boolean, config: Configuration) {
        super.onPictureInPictureModeChanged(active, config)
        pipChannel?.invokeMethod("changed", active)
    }

    private fun enterPip(): Boolean {
        if (!supportsPip() || pipRatio == null) return false
        return runCatching { enterPictureInPictureMode(pipParams()) }.getOrDefault(false)
    }

    private fun pipParams(): PictureInPictureParams {
        val builder = PictureInPictureParams.Builder()
        pipRatio?.let { ratio ->
            builder.setAspectRatio(ratio)
            val bounds = Rect()
            if (window.decorView.getGlobalVisibleRect(bounds)) {
                val aspect = ratio.toDouble()
                val width = minOf(bounds.width(), (bounds.height() * aspect).roundToInt())
                val height = minOf(bounds.height(), (bounds.width() / aspect).roundToInt())
                if (width > 0 && height > 0) {
                    val left = bounds.centerX() - width / 2
                    val top = bounds.centerY() - height / 2
                    builder.setSourceRectHint(Rect(left, top, left + width, top + height))
                }
            }
        }
        if (Build.VERSION.SDK_INT >= 31) builder.setAutoEnterEnabled(autoPip)
        return builder.build()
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
