package com.yingbox.yingbox_core.player

import android.content.Context
import android.graphics.SurfaceTexture
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Surface
import io.flutter.view.TextureRegistry
import tv.danmaku.ijk.media.player.IjkMediaPlayer

/**
 * ijkplayer 内核 + Flutter 纹理（SurfaceTexture）渲染。
 *
 * 只接管 ExoPlayer 解不了的容器（WMV/ASF/RM/RMVB）。画面和 Exo 分支一样
 * 通过 [TextureRegistry.SurfaceTextureEntry] 直出纹理，Flutter 侧控件/手势共用。
 */
internal class YbIjkTexturePlayer(
    context: Context,
    textureRegistry: TextureRegistry,
    private val emit: (Map<String, Any?>) -> Unit,
) : YbPlayerHandle {

    private val appContext = context.applicationContext
    private val entry: TextureRegistry.SurfaceTextureEntry =
        textureRegistry.createSurfaceTexture()
    private val texture: SurfaceTexture = entry.surfaceTexture()
    private val surface: Surface = Surface(texture)
    private val mainHandler = Handler(Looper.getMainLooper())
    private var player: IjkMediaPlayer? = null
    private var ticker: Runnable? = null
    private var released = false
    private var paused = true

    /** 临时被中断（来电/语音）时记下是否要继续播，抢回焦点后恢复 */
    private var resumeOnGain = false

    private val audioFocus = YbAudioFocus(
        context,
        onLoss = {
            mainHandler.post {
                resumeOnGain = false
                if (!paused) pause()
            }
        },
        onTransientLoss = {
            mainHandler.post {
                resumeOnGain = !paused
                if (!paused) pause()
            }
        },
        onGain = {
            mainHandler.post {
                runCatching { player?.setVolume(1f, 1f) }
                if (resumeOnGain) {
                    resumeOnGain = false
                    play()
                }
            }
        },
        onDuck = {
            mainHandler.post { runCatching { player?.setVolume(0.2f, 0.2f) } }
        },
    )

    override val id: Long = entry.id()

    var videoWidth: Int = 0
        private set
    var videoHeight: Int = 0
        private set

    init {
        texture.setDefaultBufferSize(DEFAULT_WIDTH, DEFAULT_HEIGHT)
    }

    override fun open(uri: String) {
        if (released || uri.isBlank()) return
        releasePlayer()
        val p = IjkMediaPlayer()
        // 与原项目 YbIjkEngine 保持一致的选项组合
        p.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, "mediacodec", 1)
        p.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, "mediacodec-auto-rotate", 1)
        p.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, "mediacodec-handle-resolution-change", 1)
        p.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, "reconnect", 1)
        p.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, "framedrop", 1)
        p.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, "start-on-prepared", 1)
        // 变速依赖 soundtouch 时间伸缩，不开启时 ijk 会禁用音频或忽略速率
        p.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, "soundtouch", 1)
        p.setOnPreparedListener { mp ->
            mainHandler.post {
                if (released || player !== mp) return@post
                paused = false
                emitState("ready")
                videoWidth = mp.videoWidth
                videoHeight = mp.videoHeight
                if (videoWidth > 0 && videoHeight > 0) {
                    texture.setDefaultBufferSize(videoWidth, videoHeight)
                    send(
                        mapOf(
                            "type" to "videoSize",
                            "width" to videoWidth,
                            "height" to videoHeight,
                            "rotation" to 0,
                        )
                    )
                }
                send(mapOf("type" to "playing", "playing" to true))
                emitProgress()
                startTicker()
            }
        }
        p.setOnCompletionListener { mp ->
            mainHandler.post {
                if (released || player !== mp) return@post
                paused = true
                stopTicker()
                send(mapOf("type" to "playing", "playing" to false))
                emitProgress()
                emitState("ended")
            }
        }
        p.setOnErrorListener { mp, what, extra ->
            mainHandler.post {
                if (released || player !== mp) return@post
                paused = true
                stopTicker()
                send(mapOf("type" to "playing", "playing" to false))
                send(
                    mapOf(
                        "type" to "error",
                        "message" to "ijk error what=$what extra=$extra",
                    )
                )
            }
            true
        }
        p.setOnSeekCompleteListener { mp ->
            mainHandler.post {
                if (released || player !== mp) return@post
                emitState("ready")
                emitProgress()
            }
        }
        p.setOnVideoSizeChangedListener { mp, w, h, _, _ ->
            mainHandler.post {
                if (released || player !== mp || w <= 0 || h <= 0) return@post
                videoWidth = w
                videoHeight = h
                texture.setDefaultBufferSize(w, h)
                send(
                    mapOf(
                        "type" to "videoSize",
                        "width" to w,
                        "height" to h,
                        "rotation" to 0,
                    )
                )
            }
        }
        p.setScreenOnWhilePlaying(true)
        audioFocus.request()
        player = p
        emitState("buffering")
        paused = false
        p.setSurface(surface)
        p.setDataSource(appContext, Uri.parse(uri))
        p.prepareAsync()
        startTicker()
    }

    override fun play() {
        val p = player ?: return
        runCatching { p.start() }
        paused = false
        send(mapOf("type" to "playing", "playing" to true))
        startTicker()
    }

    override fun pause() {
        val p = player ?: return
        runCatching { p.pause() }
        paused = true
        send(mapOf("type" to "playing", "playing" to false))
    }

    override fun seekTo(positionMs: Long) {
        val p = player ?: return
        emitState("buffering")
        runCatching { p.seekTo(positionMs.coerceAtLeast(0L)) }
        emitProgress()
    }

    override fun setSpeed(speed: Float) {
        val p = player ?: return
        val s = speed.coerceIn(0.25f, 6f)
        runCatching { p.setSpeed(s) }
            .onFailure { Log.w("YbIjk", "setSpeed($s) failed", it) }
        Log.i("YbIjk", "setSpeed -> $s")
    }

    /** ijk 只能靠重建时传 aid 选轨，运行中切不了，这里如实回报空列表 */
    override fun audioTracks(): List<Map<String, Any?>> = emptyList()

    override fun selectAudioTrack(index: Int): Boolean = false

    override fun release() {
        if (released) return
        released = true
        stopTicker()
        audioFocus.abandon()
        releasePlayer()
        surface.release()
        entry.release()
    }

    private fun releasePlayer() {
        val p = player ?: return
        player = null
        runCatching { p.setSurface(null) }
        runCatching { p.stop() }
        runCatching { p.release() }
    }

    private fun startTicker() {
        if (ticker != null || released) return
        val runnable = object : Runnable {
            override fun run() {
                if (!paused) emitProgress()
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

    private fun emitState(state: String) = send(mapOf("type" to "state", "state" to state))

    private fun emitProgress() {
        val p = player ?: return
        val position = runCatching { p.currentPosition }.getOrDefault(0L)
        val duration = runCatching { p.duration }.getOrDefault(0L)
        send(
            mapOf(
                "type" to "progress",
                "positionMs" to position,
                "durationMs" to duration.coerceAtLeast(0L),
            )
        )
    }

    private fun send(event: Map<String, Any?>) {
        if (released) return
        emit(event + mapOf("playerId" to id))
    }

    private companion object {
        const val PROGRESS_INTERVAL_MS = 250L
        const val DEFAULT_WIDTH = 1280
        const val DEFAULT_HEIGHT = 720
    }
}
