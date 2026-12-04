package com.yingbox.yingbox_core.download

import java.net.URI

/**
 * 用户提供的网络地址只接受有效的 HTTPS URL。
 *
 * Android 9+ 默认阻止明文 HTTP；与其在全局放开 cleartext，不如从入口和下载器
 * 两层统一拒绝 http://，避免播放和下载在不同版本上表现不一致。
 */
object YbNetworkUrl {

    fun normalize(raw: String): String? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return null
        val uri = runCatching { URI(trimmed) }.getOrNull() ?: return null
        if (!uri.scheme.equals("https", ignoreCase = true)) return null
        if (uri.host.isNullOrBlank()) return null
        return trimmed
    }

    fun isHttps(raw: String): Boolean = normalize(raw) != null

    /** DASH(mpd) 可在线播放，但当前下载链路只支持直链与 HLS。 */
    fun isDash(raw: String): Boolean {
        val normalized = normalize(raw) ?: return false
        return runCatching { URI(normalized).path.orEmpty().lowercase().endsWith(".mpd") }
            .getOrDefault(false)
    }

    fun supportsDownload(raw: String): Boolean =
        isHttps(raw) && !isDash(raw)
}
