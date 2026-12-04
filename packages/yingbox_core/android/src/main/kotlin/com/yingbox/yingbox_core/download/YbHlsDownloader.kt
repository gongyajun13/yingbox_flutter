package com.yingbox.yingbox_core.download

import android.content.Context
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import java.io.File
import java.net.HttpURLConnection
import java.net.URI
import java.net.URL
import java.security.MessageDigest
import javax.crypto.Cipher
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec
import org.json.JSONArray
import org.json.JSONObject

/**
 * HLS(m3u8) 下载合并：两阶段（与直链下载体验对齐）。
 *
 * 阶段 1「下载分片」：自管理分片文件 + manifest 持久化
 * - 分片级断点：已完成分片直接跳过；当前分片 .dl 支持 Range 续传
 * - 进度 = 已下字节 / 动态估算总量（随已下分片平均大小实时校准），暂停/恢复即时
 * - AES-128 分片落盘前解密（密钥本地缓存），BYTERANGE / EXT-X-MAP(fMP4) 均支持
 *
 * 阶段 2「本地合并」：按源容器纯 IO 拼接——fMP4(init+分片顺序追加)=完整 fMP4 文件
 * （.mp4），TS 分片顺序拼接（.ts）。拼接产物即标准媒体流，ExoPlayer/系统直接可播；
 * 不经 Transformer：实测其对 TS 源 transmux 产物 NAL 格式错乱、fMP4 源报 Muxer error。
 *
 * 含独立音轨组（EXT-X-MEDIA TYPE=AUDIO）的流走 [YbHlsLegacyExporter]（在线转码混音）。
 */
@OptIn(UnstableApi::class)
object YbHlsDownloader {

    private const val TAG = "YbHls"
    private const val UA = "Mozilla/5.0 (Linux; Android 14) Yingbox/1.0"
    private const val CHUNK = 64 * 1024
    private const val MANIFEST = "segments.json"
    private const val MERGE_TMP = ".merge"
    private val FMP4_EXTS = setOf("mp4", "m4s", "cmf")

    /** HLS 专用进度回调：下载阶段按字节，合并阶段按百分比 */
    interface HlsListener {
        fun onDownloadProgress(downloaded: Long, total: Long)
        fun onMergeProgress(percent: Int)

        /** 阶段 2 解析出源容器后回调产物扩展名（".mp4" / ".ts"），供保存名联动 */
        fun onOutputExt(ext: String) {}
    }

    /** 旧版边下边封装的缓存目录（仅 legacy 路径与历史清理使用） */
    fun cacheDirFor(outFile: File): File = File(outFile.parentFile, outFile.name + ".cache")

    /** 两阶段分片目录 */
    fun segmentsDirFor(outFile: File): File = File(outFile.parentFile, outFile.name + ".segments")

    /** 清理某任务的全部 HLS 中间产物（任务完成/删除/重新下载时调用） */
    fun clearCache(outFile: File?) {
        outFile ?: return
        runCatching { cacheDirFor(outFile).deleteRecursively() }
        runCatching { segmentsDirFor(outFile).deleteRecursively() }
    }

    fun clearCacheForPart(partPath: String?) {
        if (partPath.isNullOrBlank()) return
        clearCache(File(partPath))
    }

    /** 同一输出文件的合并串行锁：快速暂停→恢复时等旧合并退出，避免并发写同一输出 */
    private val mergeLocks = java.util.concurrent.ConcurrentHashMap<String, Any>()

    fun download(
        context: Context,
        url: String,
        outFile: File,
        listener: HlsListener?,
        isCancelled: () -> Boolean,
        onConnection: (HttpURLConnection?) -> Unit = {},
    ): File {
        if (!YbNetworkUrl.isHttps(url)) {
            throw YbDownloadException("仅支持 HTTPS 视频链接")
        }
        outFile.parentFile?.mkdirs()
        val segmentsDir = segmentsDirFor(outFile)
        // 有 manifest 且同源 → 直接续传；否则预检并生成下载计划
        var plan: Plan? = null
        val manifestFile = File(segmentsDir, MANIFEST)
        if (manifestFile.exists()) {
            runCatching { readPlan(manifestFile) }.getOrNull()?.let { saved ->
                if (saved.sourceUrl == url) {
                    Log.d(
                        TAG,
                        "resume from manifest: ${saved.segments.count { it.done }}/${saved.segments.size} done",
                    )
                    plan = saved
                }
            }
        }
        if (plan == null) {
            val info = validatePlaylist(url, isCancelled)
            if (info.hasAudioGroup) {
                // 含独立音轨组：走旧路径（在线转码混音）
                Log.d(TAG, "audio group detected, fallback to legacy exporter")
                return YbHlsLegacyExporter.download(
                    context,
                    info.masterUrl ?: info.mediaUrl,
                    outFile,
                    info.estimatedBytes,
                    object : YbHttpDownloader.ProgressListener {
                        override fun onProgress(downloaded: Long, total: Long) {
                            listener?.onDownloadProgress(downloaded, total)
                        }

                        override fun onYieldWait() = Unit
                    },
                    isCancelled,
                )
            }
            if (info.estimatedBytes > 0 &&
                !YbDownloadStorage.hasCacheSpaceFor(
                    context,
                    YbDownloadStorage.hlsRequiredBytes(info.estimatedBytes),
                )
            ) {
                throw YbDownloadException("存储空间不足")
            }
            plan = parsePlan(info)
            runCatching { segmentsDir.mkdirs() }
            writePlan(plan, segmentsDir)
        }

        // 1) 分片下载（已完成的跳过；支持分片内 Range 续传）
        downloadSegments(plan, segmentsDir, listener, isCancelled, onConnection)
        if (isCancelled()) throw YbDownloadCancelledException()

        // 2) 按源容器纯 IO 拼接（fMP4→.mp4 / TS→.ts）
        val outputExt = if (plan.isFmp4) ".mp4" else ".ts"
        listener?.onOutputExt(outputExt)
        Log.d(TAG, "all segments ready (${plan.segments.size}), start concat $outputExt")
        val lock = mergeLocks.getOrPut(outFile.absolutePath) { Any() }
        synchronized(lock) {
            concatSegments(plan, segmentsDir, outFile, listener, isCancelled)
        }
        if (!outFile.exists() || outFile.length() <= 0L) {
            throw YbDownloadException("HLS 合并失败（输出为空）")
        }
        if (!YbMediaFileType.isLikelyVideo(outFile)) {
            outFile.delete()
            throw YbDownloadException("HLS 合并产物不是可识别的视频文件")
        }
        // 合并成功：分片与本地清单已无用，清掉避免占双份空间
        runCatching { segmentsDir.deleteRecursively() }
        clearCache(outFile)
        return outFile
    }

    // ---------------------------------------------------------------------
    // 清单与下载计划
    // ---------------------------------------------------------------------

    private class Segment(
        val uri: String,
        val fileName: String,
        val extinf: String,
        val rangeStart: Long,   // -1 = 无 BYTERANGE
        val rangeEnd: Long,
        val keyUri: String?,
        val ivHex: String?,
        val mediaSequence: Long,
        var bytes: Long = 0L,
        var done: Boolean = false,
    )

    private class Plan(
        val sourceUrl: String,
        val mediaUrl: String,
        val bandwidth: Long,
        val durationSec: Double,
        val estimatedBytes: Long,
        val targetDuration: String,
        val initUri: String?,
        val initFileName: String?,
        val initKeyUri: String?,
        val initIvHex: String?,
        val isFmp4: Boolean,
        var initBytes: Long,
        var initDone: Boolean,
        val segments: MutableList<Segment>,
    ) {
        val doneBytes: Long get() = segments.filter { it.done }.sumOf { it.bytes } +
            (if (initDone) initBytes else 0L)

        /** 动态估算总量：已下分片平均大小 × 分片数；样本少时与码率估算取大，避免低估 */
        fun estimateTotal(): Long {
            val doneCount = segments.count { it.done }
            val byAvg = if (doneCount > 0) {
                segments.filter { it.done }.sumOf { it.bytes } / doneCount * segments.size +
                    (if (initDone) initBytes else 0L)
            } else {
                0L
            }
            return if (doneCount >= 3) byAvg else maxOf(estimatedBytes, byAvg)
        }
    }

    private data class PlaylistInfo(
        val sourceUrl: String,
        val mediaUrl: String,
        val mediaText: String,
        val hasAudioGroup: Boolean,
        val masterUrl: String?,
        val bandwidth: Long,
        val durationSec: Double,
        val estimatedBytes: Long,
    )

    private data class Variant(val bandwidth: Long, val attrs: String, val uri: String)

    /** 播放列表预检：只放行"点播 + 无加密或 AES-128"；选最高 BANDWIDTH 变体 */
    private fun validatePlaylist(url: String, isCancelled: () -> Boolean): PlaylistInfo {
        val text = fetchText(url, isCancelled)
        val isMaster = text.contains("#EXT-X-STREAM-INF")
        val variants = if (isMaster) parseVariants(text, url) else emptyList()
        val chosen = variants.maxByOrNull { it.bandwidth }
        val mediaUrl = chosen?.uri ?: url
        val mediaText = if (chosen != null) fetchText(mediaUrl, isCancelled) else text
        if (chosen == null && isMaster) throw YbDownloadException("m3u8 变体列表为空")

        if (!mediaText.contains("#EXT-X-ENDLIST")) {
            throw YbDownloadException("直播流暂不支持下载，仅支持点播（VOD）m3u8")
        }
        mediaText.lineSequence().forEach { raw ->
            val line = raw.trim()
            if (!line.startsWith("#EXT-X-KEY") && !line.startsWith("#EXT-X-SESSION-KEY")) return@forEach
            val method = Regex("METHOD=([A-Za-z0-9-]+)").find(line)?.groupValues?.getOrNull(1)
            val keyFormat = Regex("KEYFORMAT=\"([^\"]*)\"").find(line)?.groupValues?.getOrNull(1)
            if (method != null && method != "NONE" && method != "AES-128") {
                throw YbDownloadException("该 m3u8 使用 $method 加密，暂不支持（仅支持 AES-128）")
            }
            if (keyFormat != null && keyFormat.isNotBlank() && keyFormat != "identity") {
                throw YbDownloadException("该 m3u8 为 DRM 加密流（$keyFormat），暂不支持")
            }
        }

        val audioGroup = chosen?.attrs?.let { attrs ->
            Regex("AUDIO=\"([^\"]+)\"").find(attrs)?.groupValues?.getOrNull(1)
        }
        val hasAudioGroup = audioGroup != null && Regex(
            "#EXT-X-MEDIA:TYPE=AUDIO[^\\n]*GROUP-ID=\"${Regex.escape(audioGroup)}\"",
        ).containsMatchIn(text)

        val durationSec = Regex("^#EXTINF:([0-9.]+)", RegexOption.MULTILINE)
            .findAll(mediaText)
            .sumOf { it.groupValues[1].toDoubleOrNull() ?: 0.0 }
        val bitrateAvgKbps = Regex("^#EXT-X-BITRATE:(\\d+)", RegexOption.MULTILINE)
            .findAll(mediaText)
            .mapNotNull { it.groupValues[1].toLongOrNull() }
            .takeIf { it.any() }
            ?.average()
        val bandwidth = chosen?.bandwidth ?: ((bitrateAvgKbps ?: 0.0) * 1000).toLong()
        val estimated = if (bandwidth > 0 && durationSec > 0) {
            (durationSec * bandwidth / 8).toLong()
        } else {
            0L
        }
        return PlaylistInfo(
            sourceUrl = url,
            mediaUrl = mediaUrl,
            mediaText = mediaText,
            hasAudioGroup = hasAudioGroup,
            masterUrl = if (isMaster) url else null,
            bandwidth = bandwidth,
            durationSec = durationSec,
            estimatedBytes = estimated,
        )
    }

    private fun parseVariants(masterText: String, baseUrl: String): List<Variant> {
        val list = mutableListOf<Variant>()
        var pendingAttrs: String? = null
        masterText.lineSequence().forEach { raw ->
            val line = raw.trim()
            when {
                line.startsWith("#EXT-X-STREAM-INF") -> {
                    pendingAttrs = line.substringAfter(":", "")
                }
                line.isBlank() || line.startsWith("#") -> Unit
                pendingAttrs != null -> {
                    val attrs = pendingAttrs.orEmpty()
                    val bandwidth = Regex("BANDWIDTH=(\\d+)")
                        .find(attrs)?.groupValues?.getOrNull(1)?.toLongOrNull() ?: 0L
                    list += Variant(bandwidth, attrs, resolveUrl(baseUrl, line))
                    pendingAttrs = null
                }
            }
        }
        return list
    }

    /** 把媒体清单解析为有序分片计划（KEY 区间轮换 / BYTERANGE / MAP / 媒体序号） */
    private fun parsePlan(info: PlaylistInfo): Plan {
        val segments = mutableListOf<Segment>()
        var mediaSequence = 0L
        var targetDuration = "10"
        var initUri: String? = null
        var initKeyUri: String? = null
        var initIvHex: String? = null
        var pendingExtinf = "10.0"
        var pendingRange: LongRange? = null
        var lastRangeEnd = -1L
        var keyUri: String? = null
        var ivHex: String? = null
        var seq = 0L

        info.mediaText.lineSequence().forEach { raw ->
            val line = raw.trim()
            when {
                line.startsWith("#EXT-X-MEDIA-SEQUENCE:") -> {
                    mediaSequence = line.substringAfter(":").trim().toLongOrNull() ?: 0L
                }
                line.startsWith("#EXT-X-TARGETDURATION:") -> {
                    targetDuration = line.substringAfter(":").trim()
                }
                line.startsWith("#EXT-X-KEY:") -> {
                    val attrs = line.substringAfter(":")
                    val method = Regex("METHOD=([A-Za-z0-9-]+)").find(attrs)?.groupValues?.getOrNull(1)
                    if (method == "NONE") {
                        keyUri = null
                        ivHex = null
                    } else if (method == "AES-128") {
                        keyUri = Regex("URI=\"([^\"]+)\"").find(attrs)?.groupValues?.getOrNull(1)
                            ?.let { resolveUrl(info.mediaUrl, it) }
                        ivHex = Regex("IV=0x([0-9a-fA-F]+)").find(attrs)?.groupValues?.getOrNull(1)
                    }
                }
                line.startsWith("#EXT-X-MAP:") -> {
                    initUri = Regex("URI=\"([^\"]+)\"").find(line)?.groupValues?.getOrNull(1)
                        ?.let { resolveUrl(info.mediaUrl, it) }
                    initKeyUri = keyUri
                    initIvHex = ivHex
                }
                line.startsWith("#EXTINF:") -> {
                    pendingExtinf = line.substringAfter(":").substringBefore(",").trim()
                }
                line.startsWith("#EXT-X-BYTERANGE:") -> {
                    val spec = line.substringAfter(":").trim()
                    val len = spec.substringBefore("@").toLongOrNull() ?: 0L
                    val start = if (spec.contains("@")) {
                        spec.substringAfter("@").toLongOrNull() ?: 0L
                    } else {
                        lastRangeEnd + 1
                    }
                    if (len > 0) {
                        pendingRange = start until (start + len)
                        lastRangeEnd = start + len - 1
                    }
                }
                line.isBlank() || line.startsWith("#") -> Unit
                else -> {
                    val uri = resolveUrl(info.mediaUrl, line)
                    val range = pendingRange
                    segments += Segment(
                        uri = uri,
                        fileName = "seg_%06d.${extOf(uri)}".format(segments.size),
                        extinf = pendingExtinf,
                        rangeStart = range?.first ?: -1L,
                        rangeEnd = range?.last ?: -1L,
                        keyUri = keyUri,
                        ivHex = ivHex,
                        mediaSequence = mediaSequence + seq,
                    )
                    seq++
                    pendingRange = null
                }
            }
        }
        if (segments.isEmpty()) throw YbDownloadException("m3u8 分片列表为空")
        // fMP4：有 EXT-X-MAP 或分片为 .mp4/.m4s；否则按 TS 处理
        val isFmp4 = initUri != null || extOf(segments.first().uri) in FMP4_EXTS
        return Plan(
            sourceUrl = info.sourceUrl,
            mediaUrl = info.mediaUrl,
            bandwidth = info.bandwidth,
            durationSec = info.durationSec,
            estimatedBytes = info.estimatedBytes,
            targetDuration = targetDuration,
            initUri = initUri,
            initFileName = initUri?.let { "init.${extOf(it)}" },
            initKeyUri = initKeyUri,
            initIvHex = initIvHex,
            isFmp4 = isFmp4,
            initBytes = 0L,
            initDone = false,
            segments = segments,
        )
    }

    // ---------------------------------------------------------------------
    // manifest 持久化（分片级断点）
    // ---------------------------------------------------------------------

    private fun writePlan(plan: Plan, dir: File) {
        val o = JSONObject()
            .put("version", 1)
            .put("sourceUrl", plan.sourceUrl)
            .put("mediaUrl", plan.mediaUrl)
            .put("bandwidth", plan.bandwidth)
            .put("durationSec", plan.durationSec)
            .put("estimatedBytes", plan.estimatedBytes)
            .put("targetDuration", plan.targetDuration)
            .put("initUri", plan.initUri ?: "")
            .put("initFileName", plan.initFileName ?: "")
            .put("initKeyUri", plan.initKeyUri ?: "")
            .put("initIvHex", plan.initIvHex ?: "")
            .put("isFmp4", plan.isFmp4)
            .put("initBytes", plan.initBytes)
            .put("initDone", plan.initDone)
        val arr = JSONArray()
        plan.segments.forEach { s ->
            arr.put(
                JSONObject()
                    .put("uri", s.uri)
                    .put("fileName", s.fileName)
                    .put("extinf", s.extinf)
                    .put("rangeStart", s.rangeStart)
                    .put("rangeEnd", s.rangeEnd)
                    .put("keyUri", s.keyUri ?: "")
                    .put("ivHex", s.ivHex ?: "")
                    .put("mediaSequence", s.mediaSequence)
                    .put("bytes", s.bytes)
                    .put("done", s.done),
            )
        }
        o.put("segments", arr)
        runCatching { File(dir, MANIFEST).writeText(o.toString()) }
    }

    private fun readPlan(file: File): Plan {
        val o = JSONObject(file.readText())
        val arr = o.getJSONArray("segments")
        val segments = mutableListOf<Segment>()
        for (i in 0 until arr.length()) {
            val s = arr.getJSONObject(i)
            segments += Segment(
                uri = s.getString("uri"),
                fileName = s.getString("fileName"),
                extinf = s.optString("extinf", "10.0"),
                rangeStart = s.optLong("rangeStart", -1L),
                rangeEnd = s.optLong("rangeEnd", -1L),
                keyUri = s.optString("keyUri").ifBlank { null },
                ivHex = s.optString("ivHex").ifBlank { null },
                mediaSequence = s.optLong("mediaSequence", 0L),
                bytes = s.optLong("bytes", 0L),
                done = s.optBoolean("done", false),
            )
        }
        return Plan(
            sourceUrl = o.getString("sourceUrl"),
            mediaUrl = o.optString("mediaUrl"),
            bandwidth = o.optLong("bandwidth", 0L),
            durationSec = o.optDouble("durationSec", 0.0),
            estimatedBytes = o.optLong("estimatedBytes", 0L),
            targetDuration = o.optString("targetDuration", "10"),
            initUri = o.optString("initUri").ifBlank { null },
            initFileName = o.optString("initFileName").ifBlank { null },
            initKeyUri = o.optString("initKeyUri").ifBlank { null },
            initIvHex = o.optString("initIvHex").ifBlank { null },
            // 旧 manifest 无 isFmp4：有 init 即 fMP4，保持行为一致
            isFmp4 = o.optBoolean("isFmp4", o.optString("initFileName").isNotBlank()),
            initBytes = o.optLong("initBytes", 0L),
            initDone = o.optBoolean("initDone", false),
            segments = segments,
        )
    }

    // ---------------------------------------------------------------------
    // 阶段 1：分片下载
    // ---------------------------------------------------------------------

    private fun downloadSegments(
        plan: Plan,
        dir: File,
        listener: HlsListener?,
        isCancelled: () -> Boolean,
        onConnection: (HttpURLConnection?) -> Unit,
    ) {
        // 恢复时先回填一次进度（已下分片直接计入，无需重跑任何封装）
        listener?.onDownloadProgress(plan.doneBytes, plan.estimateTotal())

        if (plan.initUri != null) {
            val target = File(dir, plan.initFileName!!)
            if (plan.initDone &&
                YbMediaFileType.hasCompleteCache(target, plan.initBytes)
            ) {
                // 初始化分片仍完整，直接复用。
            } else {
                plan.initDone = false
                plan.initBytes = 0L
                writePlan(plan, dir)
                fetchToFile(
                    uri = plan.initUri,
                    target = target,
                    rangeStart = -1L,
                    rangeEnd = -1L,
                    keyUri = plan.initKeyUri,
                    ivHex = plan.initIvHex,
                    mediaSequence = 0L,
                    dir = dir,
                    isCancelled = isCancelled,
                    onConnection = onConnection,
                ) { current ->
                    listener?.onDownloadProgress(plan.doneBytes + current, plan.estimateTotal())
                }
                plan.initBytes = target.length()
                plan.initDone = true
                writePlan(plan, dir)
            }
        }

        plan.segments.forEach { seg ->
            if (isCancelled()) throw YbDownloadCancelledException()
            val target = File(dir, seg.fileName)
            val wasDone = seg.done
            if (seg.done &&
                YbMediaFileType.hasCompleteCache(target, seg.bytes)
            ) {
                return@forEach
            }
            if (seg.done) {
                // 清单可能因清理/迁移而悬空，重置后按普通断点重新获取。
                seg.done = false
                seg.bytes = 0L
                writePlan(plan, dir)
            }
            // manifest 尚未标记完成，但正式分片已存在：直接回收为已完成。
            if (!wasDone && target.exists() && target.length() > 0 && seg.bytes <= 0) {
                seg.bytes = target.length()
                seg.done = true
                writePlan(plan, dir)
                return@forEach
            }
            fetchToFile(
                uri = seg.uri,
                target = target,
                rangeStart = seg.rangeStart,
                rangeEnd = seg.rangeEnd,
                keyUri = seg.keyUri,
                ivHex = seg.ivHex,
                mediaSequence = seg.mediaSequence,
                dir = dir,
                isCancelled = isCancelled,
                onConnection = onConnection,
            ) { current ->
                listener?.onDownloadProgress(plan.doneBytes + current, plan.estimateTotal())
            }
            seg.bytes = target.length()
            seg.done = true
            writePlan(plan, dir)
            listener?.onDownloadProgress(plan.doneBytes, plan.estimateTotal())
        }
    }

    /**
     * 单分片下载：先写 .dl 临时文件（支持 Range 续传），完成后解密/rename 为正式文件。
     * onProgress(current) 回调本分片已下字节（含断点偏移）。
     */
    private fun fetchToFile(
        uri: String,
        target: File,
        rangeStart: Long,
        rangeEnd: Long,
        keyUri: String?,
        ivHex: String?,
        mediaSequence: Long,
        dir: File,
        isCancelled: () -> Boolean,
        onConnection: (HttpURLConnection?) -> Unit,
        onProgress: (Long) -> Unit,
    ) {
        if (!YbNetworkUrl.isHttps(uri)) {
            throw YbDownloadException("HLS 分片或密钥使用了非 HTTPS 地址，已停止下载")
        }
        val tmp = File(dir, target.name + ".dl")
        val local = if (tmp.exists()) tmp.length() else 0L
        val conn = URL(uri).openConnection() as HttpURLConnection
        onConnection(conn)
        try {
            conn.connectTimeout = 15_000
            conn.readTimeout = 20_000
            conn.instanceFollowRedirects = true
            conn.setRequestProperty("User-Agent", UA)
            // Range：BYTERANGE 分片用固定区间；普通分片按本地 .dl 偏移续传
            val reqStart = if (rangeStart >= 0) rangeStart + local else local
            if (reqStart > 0 || rangeStart >= 0) {
                val rangeHeader = if (rangeEnd >= 0) "bytes=$reqStart-$rangeEnd" else "bytes=$reqStart-"
                conn.setRequestProperty("Range", rangeHeader)
            }
            val code = conn.responseCode
            if (!YbNetworkUrl.isHttps(conn.url.toString())) {
                throw YbDownloadException("HLS 重定向到了非 HTTPS 地址，已停止下载")
            }
            if (code == 403 || code == 410) {
                throw YbDownloadException("链接已过期，请重新粘贴后再下载")
            }
            if (code == 416) {
                // 本地 .dl 越过区间末尾：正式文件已在则视为完成，否则清掉断点交上层重试
                tmp.delete()
                if (target.exists() && target.length() > 0) return
                throw YbDownloadException("分片断点异常，请重试续传")
            } else if (code !in 200..299) {
                throw YbDownloadException("分片下载失败（HTTP $code）")
            }
            if (code == 206) {
                val expectedStart = if (rangeStart >= 0) rangeStart + local else local
                val actualStart = YbMediaFileType.contentRangeStart(
                    conn.getHeaderField("Content-Range"),
                ) ?: throw YbDownloadException("分片服务器缺少有效的续传范围")
                if (actualStart != expectedStart) {
                    throw YbDownloadException("分片服务器返回的续传范围异常，请重新下载")
                }
            }
            val append = code == 206 && local > 0
            val expectedLength = when {
                rangeEnd >= 0 -> rangeEnd - rangeStart + 1L
                code == 206 -> YbMediaFileType.contentRangeTotal(
                    conn.getHeaderField("Content-Range"),
                )
                code == 200 -> conn.contentLengthLong.takeIf { it > 0L }
                else -> null
            }
            // 服务端不识别 Range 时，BYTERANGE 分片需要从完整响应中裁出目标区间。
            val skipPrefix = if (code == 200 && rangeStart >= 0) rangeStart else 0L
            conn.inputStream.use { input ->
                java.io.FileOutputStream(tmp, append).use { out ->
                    val buf = ByteArray(CHUNK)
                    var current = if (append) local else 0L
                    var skipped = 0L
                    while (skipped < skipPrefix) {
                        if (isCancelled()) throw YbDownloadCancelledException()
                        val n = input.read(buf, 0, minOf(buf.size.toLong(), skipPrefix - skipped).toInt())
                        if (n == -1) throw YbDownloadException("分片响应短于 BYTERANGE 起点")
                        skipped += n
                    }
                    while (true) {
                        if (isCancelled()) throw YbDownloadCancelledException()
                        // 与直链一致：播放缓冲让路
                        while (YbHttpDownloader.PlaybackNet.buffering) {
                            Thread.sleep(400)
                            if (isCancelled()) throw YbDownloadCancelledException()
                        }
                        val n = input.read(buf)
                        if (n == -1) break
                        val remaining = expectedLength?.let { it - current } ?: Long.MAX_VALUE
                        if (remaining <= 0L) break
                        val writeCount = minOf(n.toLong(), remaining).toInt()
                        out.write(buf, 0, writeCount)
                        current += writeCount
                        onProgress(current)
                        if (expectedLength != null && current >= expectedLength) break
                    }
                    out.flush()
                }
            }
            if (expectedLength != null && tmp.length() != expectedLength) {
                val actualLength = tmp.length()
                tmp.delete()
                throw YbDownloadException(
                    "分片下载不完整（$actualLength/$expectedLength），可重试续传",
                )
            }
        } finally {
            conn.disconnect()
            onConnection(null)
        }
        if (isCancelled()) throw YbDownloadCancelledException()

        // 完成：AES-128 解密落盘，或直接改名
        if (keyUri != null) {
            val key = loadKey(keyUri, dir, isCancelled, onConnection)
            val iv = ivHex?.let { hexToBytes(it) } ?: defaultIv(mediaSequence)
            val cipher = Cipher.getInstance("AES/CBC/PKCS5Padding")
            cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), IvParameterSpec(iv))
            val plain = cipher.doFinal(tmp.readBytes())
            target.writeBytes(plain)
            tmp.delete()
        } else {
            if (target.exists()) target.delete()
            if (!tmp.renameTo(target)) {
                tmp.copyTo(target, overwrite = true)
                tmp.delete()
            }
        }
    }

    private fun loadKey(
        keyUri: String,
        dir: File,
        isCancelled: () -> Boolean,
        onConnection: (HttpURLConnection?) -> Unit,
    ): ByteArray {
        if (!YbNetworkUrl.isHttps(keyUri)) {
            throw YbDownloadException("HLS 解密密钥使用了非 HTTPS 地址，已停止下载")
        }
        val name = "key_" + sha256(keyUri).take(16) + ".bin"
        val file = File(dir, name)
        if (file.exists() && file.length() == 16L) return file.readBytes()
        val conn = URL(keyUri).openConnection() as HttpURLConnection
        onConnection(conn)
        try {
            conn.connectTimeout = 15_000
            conn.readTimeout = 20_000
            conn.instanceFollowRedirects = true
            conn.setRequestProperty("User-Agent", UA)
            if (isCancelled()) throw YbDownloadCancelledException()
            val code = conn.responseCode
            if (!YbNetworkUrl.isHttps(conn.url.toString())) {
                throw YbDownloadException("HLS 密钥重定向到了非 HTTPS 地址，已停止下载")
            }
            if (code !in 200..299) throw YbDownloadException("解密密钥获取失败（HTTP $code）")
            val key = conn.inputStream.use { it.readBytes() }
            if (key.size != 16) throw YbDownloadException("解密密钥格式异常")
            file.writeBytes(key)
            return key
        } finally {
            conn.disconnect()
            onConnection(null)
        }
    }

    private fun defaultIv(mediaSequence: Long): ByteArray {
        val iv = ByteArray(16)
        var v = mediaSequence
        for (i in 15 downTo 0) {
            iv[i] = (v and 0xFF).toByte()
            v = v ushr 8
        }
        return iv
    }

    private fun hexToBytes(hex: String): ByteArray {
        val clean = hex.trim().removePrefix("0x")
        val padded = clean.padStart(32, '0')
        return ByteArray(16) { i ->
            ((padded[i * 2].digitToInt(16) shl 4) or padded[i * 2 + 1].digitToInt(16)).toByte()
        }
    }

    // ---------------------------------------------------------------------
    // 阶段 2：本地拼接
    // ---------------------------------------------------------------------

    /**
     * 按源容器纯 IO 拼接：
     * - fMP4：init 段 + 媒体分片顺序追加 = 完整合法 fMP4 文件（.mp4）
     * - TS：分片顺序拼接 = 连续 MPEG-TS 流（.ts）
     * 分片已解密落盘，拼接即明文产物；不经 Transformer（其 TS transmux 产物
     * NAL 格式错乱、fMP4 报 Muxer error，实测均不可播）。
     */
    private fun concatSegments(
        plan: Plan,
        dir: File,
        outFile: File,
        listener: HlsListener?,
        isCancelled: () -> Boolean,
    ) {
        outFile.delete()
        val tmp = File(dir, outFile.name + MERGE_TMP)
        try {
            val total = plan.doneBytes.takeIf { it > 0L } ?: plan.estimateTotal()
            var written = 0L
            tmp.outputStream().buffered(CHUNK).use { out ->
                if (plan.initDone) {
                    File(dir, plan.initFileName!!).inputStream().buffered(CHUNK).use { it.copyTo(out) }
                    written += plan.initBytes
                }
                plan.segments.forEach { seg ->
                    if (isCancelled()) throw YbDownloadCancelledException()
                    File(dir, seg.fileName).inputStream().buffered(CHUNK).use { it.copyTo(out) }
                    written += seg.bytes
                    if (total > 0L) listener?.onMergeProgress((written * 100 / total).toInt().coerceIn(0, 100))
                }
                out.flush()
            }
        } catch (e: Throwable) {
            runCatching { tmp.delete() }
            throw e
        }
        if (isCancelled()) {
            runCatching { tmp.delete() }
            throw YbDownloadCancelledException()
        }
        if (!tmp.renameTo(outFile)) {
            tmp.copyTo(outFile, overwrite = true)
            tmp.delete()
        }
        Log.d(TAG, "concat done: ${outFile.length()} bytes -> ${outFile.name}")
    }

    // ---------------------------------------------------------------------
    // 基础工具
    // ---------------------------------------------------------------------

    private fun fetchText(url: String, isCancelled: () -> Boolean): String {
        if (!YbNetworkUrl.isHttps(url)) {
            throw YbDownloadException("HLS 播放列表必须使用 HTTPS")
        }
        val conn = URL(url).openConnection() as HttpURLConnection
        try {
            conn.connectTimeout = 15_000
            conn.readTimeout = 20_000
            conn.instanceFollowRedirects = true
            conn.setRequestProperty("User-Agent", UA)
            if (isCancelled()) throw YbDownloadCancelledException()
            val code = conn.responseCode
            if (!YbNetworkUrl.isHttps(conn.url.toString())) {
                throw YbDownloadException("HLS 播放列表重定向到了非 HTTPS 地址，已停止下载")
            }
            if (code !in 200..299) {
                throw YbDownloadException("m3u8 获取失败（HTTP $code）")
            }
            val text = conn.inputStream.bufferedReader().use { it.readText() }
            if (!text.trimStart().startsWith("#EXTM3U")) {
                throw YbDownloadException("链接返回的不是有效 m3u8 播放列表")
            }
            return text
        } finally {
            conn.disconnect()
        }
    }

    private fun resolveUrl(base: String, ref: String): String = runCatching {
        URI(base).resolve(ref.trim()).toString()
    }.getOrDefault(ref.trim())

    private fun extOf(uri: String): String {
        val path = runCatching { URI(uri).path.orEmpty() }.getOrDefault(uri)
        val ext = path.substringAfterLast('.', "").lowercase()
        return if (ext.length in 2..4 && ext.all { it.isLetterOrDigit() }) ext else "ts"
    }

    private fun sha256(text: String): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(text.toByteArray(Charsets.UTF_8))
        return digest.joinToString("") { "%02x".format(it) }
    }
}
