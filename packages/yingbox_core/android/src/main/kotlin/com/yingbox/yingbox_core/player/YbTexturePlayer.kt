package com.yingbox.yingbox_core.player

import android.content.Context
import android.graphics.SurfaceTexture
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.view.Surface
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaMetadata
import androidx.media3.common.MimeTypes
import androidx.media3.common.text.CueGroup
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.common.TrackSelectionOverride
import androidx.media3.common.Tracks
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
    private val context: Context,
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

    private val sessionControls by lazy {
        YbSessionPlayer(player) { direction ->
            send(mapOf("type" to "mediaSkip", "direction" to direction))
        }
    }
    private var mediaControlsEnabled = false

    fun setMediaControls(enabled: Boolean, previous: Boolean, next: Boolean): Boolean {
        if (!enabled) {
            if (mediaControlsEnabled) YbPlaybackService.detach(context, sessionControls)
            mediaControlsEnabled = false
            return false
        }
        sessionControls.updateQueue(previous, next)
        mediaControlsEnabled = YbPlaybackService.attach(context, sessionControls)
        return mediaControlsEnabled
    }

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
        selectSubtitleTrack(null)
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

            override fun onPositionDiscontinuity(
                oldPosition: Player.PositionInfo, newPosition: Player.PositionInfo, reason: Int
            ) {
                emitProgress()
            }

            override fun onTracksChanged(tracks: Tracks) {
                send(mapOf("type" to "audioTracks", "tracks" to audioTracks()))
                send(mapOf("type" to "subtitleTracks", "tracks" to subtitleTracks()))
            }

            override fun onCues(cueGroup: CueGroup) {
                val text = cueGroup.cues.mapNotNull { it.text?.toString() }.joinToString("\n")
                send(mapOf("type" to "subtitleCue", "text" to text))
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
        open(uri, null)
    }

    fun open(uri: String, title: String?) {
        if (released) return
        val source = Uri.parse(uri)
        val item = MediaItem.Builder().setUri(source)
            .setMediaMetadata(MediaMetadata.Builder().setTitle(title).build())
        if (source.scheme.equals("https", ignoreCase = true)) {
            when (source.lastPathSegment?.substringAfterLast('.')?.lowercase()) {
                "m3u8" -> item.setMimeType(MimeTypes.APPLICATION_M3U8)
                "mpd" -> item.setMimeType(MimeTypes.APPLICATION_MPD)
            }
        }
        player.setMediaItem(item.build())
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

    override fun audioTracks(): List<Map<String, Any?>> {
        if (released) return emptyList()
        val result = mutableListOf<Map<String, Any?>>()
        for (group in player.currentTracks.groups) {
            if (group.type != C.TRACK_TYPE_AUDIO) continue
            for (i in 0 until group.length) {
                if (!group.isTrackSupported(i)) continue
                val format = group.getTrackFormat(i)
                result.add(
                    mapOf(
                        "index" to result.size,
                        "label" to trackLabel(format, result.size + 1),
                        "language" to format.language,
                        "channels" to format.channelCount,
                        "selected" to group.isTrackSelected(i),
                    )
                )
            }
        }
        return result
    }

    override fun selectAudioTrack(index: Int): Boolean {
        if (released) return false
        val target = if (index < 0) null else findAudioTrack(index) ?: return false
        val builder = player.trackSelectionParameters.buildUpon()
        if (target == null) {
            // 恢复自动：清掉音频类型的人工选择
            builder.clearOverridesOfType(C.TRACK_TYPE_AUDIO)
        } else {
            builder.setOverrideForType(
                TrackSelectionOverride(target.first, listOf(target.second))
            )
        }
        player.trackSelectionParameters = builder.build()
        return true
    }

    /** 与 audioTracks() 同一套遍历顺序，保证下标能对上 */
    private fun findAudioTrack(index: Int): Pair<androidx.media3.common.TrackGroup, Int>? {
        var cursor = 0
        for (group in player.currentTracks.groups) {
            if (group.type != C.TRACK_TYPE_AUDIO) continue
            for (i in 0 until group.length) {
                if (!group.isTrackSupported(i)) continue
                if (cursor == index) return group.mediaTrackGroup to i
                cursor++
            }
        }
        return null
    }

    private fun trackLabel(format: androidx.media3.common.Format, ordinal: Int): String {
        val explicit = format.label?.trim().orEmpty()
        val language = when (format.language?.lowercase()) {
            "zh", "chi", "zho", "cmn" -> "中文"
            "yue" -> "粤语"
            "en", "eng" -> "英语"
            "ja", "jpn" -> "日语"
            "ko", "kor" -> "韩语"
            "fr", "fra", "fre" -> "法语"
            "de", "deu", "ger" -> "德语"
            "es", "spa" -> "西班牙语"
            "ru", "rus" -> "俄语"
            "pt", "por" -> "葡萄牙语"
            "it", "ita" -> "意大利语"
            else -> format.language?.takeIf { it.isNotBlank() }?.uppercase()
        }
        val name = listOfNotNull(
            explicit.takeIf { it.isNotEmpty() },
            language,
        ).joinToString(" · ").ifEmpty { "音轨 $ordinal" }
        val suffix = when {
            format.channelCount >= 8 -> "7.1"
            format.channelCount == 6 -> "5.1"
            format.channelCount == 2 -> "立体声"
            format.channelCount == 1 -> "单声道"
            else -> null
        }
        return if (suffix == null) name else "$name · $suffix"
    }

    private data class TextTrack(val group: Tracks.Group, val index: Int, val key: String)

    private fun textTracks(): List<TextTrack> = buildList {
        for ((groupIndex, group) in player.currentTracks.groups.withIndex()) {
            if (group.type != C.TRACK_TYPE_TEXT) continue
            for (index in 0 until group.length) {
                if (!group.isTrackSupported(index)) continue
                val format = group.getTrackFormat(index)
                if (format.sampleMimeType in bitmapSubtitles) continue
                add(TextTrack(group, index, "$groupIndex:$index:${format.id.orEmpty()}"))
            }
        }
    }

    fun subtitleTracks(): List<Map<String, Any?>> =
        textTracks().map { track ->
            val format = track.group.getTrackFormat(track.index)
            mapOf("id" to track.key, "label" to format.label, "language" to format.language)
        }

    fun selectSubtitleTrack(key: String?): Boolean {
        val track = key?.let { value -> textTracks().firstOrNull { it.key == value } }
        val builder = player.trackSelectionParameters.buildUpon()
            .clearOverridesOfType(C.TRACK_TYPE_TEXT)
            .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, track == null)
        if (track != null) {
            builder.setOverrideForType(
                TrackSelectionOverride(track.group.mediaTrackGroup, listOf(track.index))
            )
        }
        player.trackSelectionParameters = builder.build()
        return key == null || track != null
    }

    override fun release() {
        if (released) return
        released = true
        setMediaControls(false, false, false)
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
        val bitmapSubtitles = setOf("application/pgs", "application/dvbsubs", "application/vobsub")
        const val PROGRESS_INTERVAL_MS = 250L
        const val DEFAULT_WIDTH = 1280
        const val DEFAULT_HEIGHT = 720
    }
}
