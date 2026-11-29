package com.yingbox.yingbox_core.player

import android.content.Context
import android.graphics.SurfaceTexture
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.view.Surface
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.exoplayer.ExoPlayer
import io.flutter.view.TextureRegistry

/**
 * 一个 Flutter 纹理承载的播放器实例。
 *
 * 画面走 [TextureRegistry.SurfaceTextureEntry]（老设备兼容性优于 SurfaceProducer：
 * 华为 Android 10 的 OMX 解码器在 ImageReader 通路上会 start failed），
 * Flutter 侧只负责控件、手势与旋转。
 */
internal class YbTexturePlayer(
    context: Context,
    textureRegistry: TextureRegistry,
    private val emit: (Map<String, Any?>) -> Unit,
) : YbPlayerHandle {
    private val entry: TextureRegistry.SurfaceTextureEntry =
        textureRegistry.createSurfaceTexture()
    private val texture: SurfaceTexture = entry.surfaceTexture()
    private val surface: Surface = Surface(texture)
    private val player: ExoPlayer = ExoPlayer.Builder(context)
        // handleAudioFocus = true：来电/通知音时自动暂停，中断结束自动续播
        .setAudioAttributes(
            AudioAttributes.Builder()
                .setUsage(C.USAGE_MEDIA)
                .setContentType(C.AUDIO_CONTENT_TYPE_MOVIE)
                .build(),
            true,
        )
        .build()
    private val mainHandler = Handler(Looper.getMainLooper())
    private var ticker: Runnable? = null
    private var released = false

    /** 同时作为纹理 ID 与播放器 ID 使用 */
    override val id: Long = entry.id()

    var videoWidth: Int = 0
        private set
    var videoHeight: Int = 0
        private set

    /** 视频自带的旋转角（0/90/180/270），由 Flutter 侧负责旋转显示 */
    var rotationDegrees: Int = 0
        private set

    init {
        texture.setDefaultBufferSize(DEFAULT_WIDTH, DEFAULT_HEIGHT)
        player.setVideoSurface(surface)
        player.addListener(object : Player.Listener {
            override fun onPlaybackStateChanged(playbackState: Int) {
                send(
                    mapOf(
                        "type" to "state",
                        "state" to stateName(playbackState),
                    )
                )
                if (playbackState == Player.STATE_READY) emitProgress()
            }

            override fun onIsPlayingChanged(isPlaying: Boolean) {
                android.util.Log.d(
                    "YbTexturePlayer",
                    "onIsPlayingChanged=$isPlaying state=${player.playbackState} " +
                        "playWhenReady=${player.playWhenReady} " +
                        "suppression=${player.playbackSuppressionReason}",
                )
                send(mapOf("type" to "playing", "playing" to isPlaying))
                if (isPlaying) startTicker() else stopTicker()
            }

            override fun onVideoSizeChanged(videoSize: VideoSize) {
                if (videoSize.width <= 0 || videoSize.height <= 0) return
                videoWidth = videoSize.width
                videoHeight = videoSize.height
                rotationDegrees = videoSize.unappliedRotationDegrees
                // SurfaceTexture 按 buffer 尺寸缩放画面，不重建 Surface，无需重新挂载
                texture.setDefaultBufferSize(videoWidth, videoHeight)
                send(
                    mapOf(
                        "type" to "videoSize",
                        "width" to videoWidth,
                        "height" to videoHeight,
                        "rotation" to rotationDegrees,
                    )
                )
            }

            override fun onPlayerError(error: PlaybackException) {
                send(
                    mapOf(
                        "type" to "error",
                        "message" to (error.message ?: "播放失败"),
                    )
                )
            }
        })
    }

    override fun open(uri: String) {
        if (released) return
        player.setMediaItem(MediaItem.fromUri(Uri.parse(uri)))
        player.prepare()
        player.playWhenReady = true
    }

    override fun play() {
        if (!released) player.play()
    }

    override fun pause() {
        if (!released) player.pause()
    }

    override fun seekTo(positionMs: Long) {
        if (released) return
        player.seekTo(positionMs.coerceAtLeast(0L))
        emitProgress()
    }

    override fun setSpeed(speed: Float) {
        if (released) return
        player.playbackParameters = PlaybackParameters(speed.coerceIn(0.25f, 8f))
    }

    override fun release() {
        if (released) return
        released = true
        stopTicker()
        player.clearVideoSurface()
        player.release()
        surface.release()
        entry.release()
    }

    private fun startTicker() {
        if (ticker != null) return
        val runnable = object : Runnable {
            override fun run() {
                emitProgress()
                mainHandler.postDelayed(this, PROGRESS_INTERVAL_MS)
            }
        }
        ticker = runnable
        mainHandler.postDelayed(runnable, PROGRESS_INTERVAL_MS)
    }

    private fun stopTicker() {
        ticker?.let { mainHandler.removeCallbacks(it) }
        ticker = null
    }

    private fun send(event: Map<String, Any?>) {
        if (released) return
        emit(event + mapOf("playerId" to id))
    }

    private fun emitProgress() {
        if (released) return
        send(
            mapOf(
                "type" to "progress",
                "positionMs" to player.currentPosition,
                "durationMs" to player.duration.coerceAtLeast(0L),
                "bufferedMs" to player.bufferedPosition,
            )
        )
    }

    private fun stateName(state: Int): String = when (state) {
        Player.STATE_IDLE -> "idle"
        Player.STATE_BUFFERING -> "buffering"
        Player.STATE_READY -> "ready"
        Player.STATE_ENDED -> "ended"
        else -> "unknown"
    }

    private companion object {
        const val PROGRESS_INTERVAL_MS = 250L
        const val DEFAULT_WIDTH = 1280
        const val DEFAULT_HEIGHT = 720
    }
}
