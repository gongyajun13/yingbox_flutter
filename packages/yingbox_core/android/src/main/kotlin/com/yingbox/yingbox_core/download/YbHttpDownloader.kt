package com.yingbox.yingbox_core.download

import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest

/**
 * 直链下载核心：单任务、Range 断点续传、令牌桶限速、播放缓冲让路。
 *
 * 流程：
 * 1. GET Range 探测：206 → 续传（.part 存量有效）；200 → 服务端不支持 Range，从头重下
 * 2. 流式写 .part（应用私有目录），限速默认 4MB/s（简单窗口节流）
 * 3. 播放缓冲让路：YbPlaybackNet.buffering 时暂停读流，恢复后续下
 * 4. 完成后由服务层把 .part 拷贝到 SAF 目标目录
 *
 * 不支持的场景（明确失败而非静默错文件）：m3u8/mpd 清单、403 过期链接、空间不足。
 */
object YbHttpDownloader {

    /** 播放缓冲让路开关：由 YbPlaybackService 的播放器状态维护 */
    object PlaybackNet {
        @Volatile
        var buffering: Boolean = false
    }

    /** 限速：字节/秒；0 = 不限速（带宽保护交给"缓冲让路"机制兜底） */
    const val RATE_LIMIT_BPS = 0L
    private const val CHUNK = 64 * 1024
    private const val CONNECT_TIMEOUT = 15_000
    private const val READ_TIMEOUT = 20_000
    private const val UA = "Mozilla/5.0 (Linux; Android 14) Yingbox/1.0"

    /** 与播放缓存一致的归一化 key（同一视频播放缓存/下载任务/进度互通的基础） */
    fun taskKey(url: String): String {
        val uri = android.net.Uri.parse(url)
        val videoId = uri.getQueryParameter("video_id")
        val normalized = if (videoId.isNullOrBlank()) {
            uri.buildUpon().fragment(null).build().toString()
        } else {
            val ratio = uri.getQueryParameter("ratio")
            val base = "${uri.scheme}://${uri.encodedAuthority}${uri.encodedPath}?video_id=$videoId"
            if (ratio.isNullOrBlank()) base else "$base&ratio=$ratio"
        }
        val digest = MessageDigest.getInstance("SHA-256")
            .digest(normalized.toByteArray(Charsets.UTF_8))
        return digest.joinToString("") { "%02x".format(it) }
    }

    /** 下载过程中的进度回调 */
    interface ProgressListener {
        fun onProgress(downloaded: Long, total: Long)
        fun onYieldWait() // 正在为播放让路（用于通知文案）
    }

    data class ProbeResult(
        val contentType: String?,
        val totalSize: Long, // -1 = 未知
        val resumeSupported: Boolean,
        val responseCode: Int,
    )

    /**
     * 执行下载（阻塞，须在 IO 线程调用）。
     * @param context 用于磁盘空间检查
     * @param isCancelled 协程取消检查点
     * @param onConnection 当前连接上报（暂停/取消时主动 disconnect 打断阻塞读，
     *        否则要等 20s 读超时才能退出，表现为"暂停无效"）
     * @return 下载完成的 .part 文件（已校验长度），随后交由调用方拷贝到目标目录
     * @throws YbDownloadException 业务性失败（消息可直接展示）
     */
    fun download(
        context: android.content.Context,
        url: String,
        partFile: File,
        startOffset: Long,
        listener: ProgressListener?,
        isCancelled: () -> Boolean,
        onConnection: (HttpURLConnection?) -> Unit = {},
    ): File {
        if (!YbNetworkUrl.isHttps(url)) {
            throw YbDownloadException("仅支持 HTTPS 视频链接")
        }
        if (YbDownloadStorage.isPlaylistUrl(url, null)) {
            throw YbDownloadException("暂不支持 DASH（mpd）下载，仅支持直链与 m3u8")
        }
        val conn = URL(url).openConnection() as HttpURLConnection
        onConnection(conn)
        try {
            conn.connectTimeout = CONNECT_TIMEOUT
            conn.readTimeout = READ_TIMEOUT
            conn.instanceFollowRedirects = true
            conn.setRequestProperty("User-Agent", UA)
            val resume = startOffset > 0
            if (resume) conn.setRequestProperty("Range", "bytes=$startOffset-")
            conn.connect()
            if (!YbNetworkUrl.isHttps(conn.url.toString())) {
                throw YbDownloadException("重定向到了非 HTTPS 地址，已停止下载")
            }

            val code = conn.responseCode
            if (code == 403 || code == 410) {
                throw YbDownloadException("链接已过期，请重新粘贴后再下载")
            }
            if (code == 416 && resume) {
                // 断点已到文件末尾：说明上次已下完、只是保存环节失败。
                // Content-Range 形如 "bytes */<total>"，与断点一致即视为下载完成，
                // 直接交回 .part 进入保存流程；否则断点无效，清空重来
                val range = conn.getHeaderField("Content-Range")
                val totalIn416 = range?.substringAfterLast('/')?.toLongOrNull()
                if (totalIn416 != null && startOffset == totalIn416) {
                    return partFile
                }
                return download(
                    context, url, partFile.also { it.delete() }, 0, listener, isCancelled, onConnection,
                )
            }
            if (code !in 200..299) {
                throw YbDownloadException("服务器响应异常（HTTP $code）")
            }
            val contentType = conn.contentType
            if (YbDownloadStorage.isPlaylistUrl(url, contentType)) {
                throw YbDownloadException("暂不支持 DASH（mpd）下载，仅支持直链与 m3u8")
            }
            if (YbMediaFileType.isErrorDocument(contentType)) {
                throw YbDownloadException("链接返回的是网页或文本，不是视频文件")
            }
            val length = conn.contentLengthLong
            val contentRange = conn.getHeaderField("Content-Range")
            if (resume && code == 206) {
                val rangeStart = YbMediaFileType.contentRangeStart(contentRange)
                    ?: throw YbDownloadException("服务器缺少有效的续传范围，请重新下载")
                if (rangeStart != startOffset) {
                    throw YbDownloadException("服务器返回的续传范围异常，请重新下载")
                }
            }
            val total = if (code == 206) {
                YbMediaFileType.contentRangeTotal(contentRange) ?: (startOffset + length)
            } else {
                length
            }
            if (total > 0 && !YbDownloadStorage.hasSpaceFor(context, total - startOffset)) {
                throw YbDownloadException("存储空间不足")
            }
            val effectiveResume = resume && code == 206

            var written = if (effectiveResume) startOffset else 0
            if (!effectiveResume && partFile.exists()) partFile.delete()

            listener?.onProgress(written, total)
            if (effectiveResume && partFile.length() != startOffset) {
                throw YbDownloadException("本地缓存损坏，请取消后重新下载")
            }
            conn.inputStream.use { input ->
                // 续传追加写；非续传时截断覆盖
                java.io.FileOutputStream(partFile, effectiveResume).use { out ->
                    val buf = ByteArray(CHUNK)
                    var windowStart = System.currentTimeMillis()
                    var windowBytes = 0L
                    while (true) {
                        if (isCancelled()) throw YbDownloadCancelledException()
                        // 缓冲让路：播放器缓冲不足时暂停读流，恢复后再继续
                        while (PlaybackNet.buffering) {
                            listener?.onYieldWait()
                            Thread.sleep(400)
                            if (isCancelled()) throw YbDownloadCancelledException()
                        }
                        val n = input.read(buf)
                        if (n == -1) break
                        out.write(buf, 0, n)
                        written += n
                        windowBytes += n
                        listener?.onProgress(written, total)
                        // 简单窗口限速（RATE_LIMIT_BPS=0 时关闭）：窗口内写入超过配额则睡掉超出部分
                        if (RATE_LIMIT_BPS > 0) {
                            val elapsed = System.currentTimeMillis() - windowStart
                            val allowed = RATE_LIMIT_BPS * elapsed / 1000
                            if (windowBytes > allowed && allowed > 0) {
                                val sleepMs = (windowBytes - allowed) * 1000 / RATE_LIMIT_BPS
                                Thread.sleep(sleepMs.coerceIn(1L, 2000L))
                                windowStart = System.currentTimeMillis()
                                windowBytes = 0
                            }
                        }
                    }
                    out.flush()
                }
            }
            if (total > 0 && written != total) {
                throw YbDownloadException("下载不完整（$written/$total），可重试续传")
            }
            if (partFile.length() <= 0L) {
                throw YbDownloadException("下载内容为空（链接可能不是视频直链）")
            }
            if (!YbMediaFileType.isLikelyVideo(partFile)) {
                partFile.delete()
                throw YbDownloadException("下载内容不是可识别的视频文件")
            }
            return partFile
        } finally {
            conn.disconnect()
            onConnection(null)
        }
    }
}

/** 业务性下载失败：message 可直接展示给用户 */
open class YbDownloadException(message: String) : IOException(message)

/** 保存目录授权失效/目录不可用：触发清记忆目录，下次下载重新引导选目录 */
class YbDownloadAuthException(message: String) : YbDownloadException(message)

/** 主动取消（暂停）：断点已落盘，不作为失败处理 */
class YbDownloadCancelledException : YbDownloadException("已取消")
