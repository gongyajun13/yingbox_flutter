package com.yingbox.yingbox_core.player

/**
 * 一个由 Flutter 纹理承载的播放器实例。
 *
 * 两种内核实现同一套能力：ExoPlayer（[YbTexturePlayer]）与
 * ijkplayer（[YbIjkTexturePlayer]，负责 WMV/ASF/RM/RMVB 等容器）。
 * id 同时作为纹理 id 与播放器 id。
 */
internal interface YbPlayerHandle {
    val id: Long

    fun open(uri: String)

    fun play()

    fun pause()

    fun seekTo(positionMs: Long)

    fun setSpeed(speed: Float)

    /** 可切换的音轨；空列表表示只有一条或当前内核不支持。 */
    fun audioTracks(): List<Map<String, Any?>>

    /** 切到第 index 条音轨；index < 0 表示恢复自动选择。返回是否生效。 */
    fun selectAudioTrack(index: Int): Boolean

    fun release()
}
