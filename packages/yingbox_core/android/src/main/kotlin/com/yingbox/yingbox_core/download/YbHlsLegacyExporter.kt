package com.yingbox.yingbox_core.download

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.MediaItem
import androidx.media3.common.util.BitmapLoader
import androidx.media3.common.util.Clock
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSourceBitmapLoader
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.TransferListener
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.datasource.cache.NoOpCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.transformer.Composition
import androidx.media3.transformer.DefaultAssetLoaderFactory
import androidx.media3.transformer.DefaultDecoderFactory
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.ProgressHolder
import androidx.media3.transformer.Transformer
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * HLS 旧路径：边下边封装（Transformer 直接消费网络清单 + SimpleCache 分片缓存）。
 *
 * 仅用于"含独立音轨组（EXT-X-MEDIA TYPE=AUDIO）"的流：
 * 新两阶段下载器只拉单变体（视频内嵌音轨），独立音轨需要 Transformer 在线合并。
 * 常规流走 [YbHlsDownloader] 的两阶段（先下分片、后本地合并）。
 */
@OptIn(UnstableApi::class)
object YbHlsLegacyExporter {

    private const val TAG = "YbHls"
    private const val UA = "Mozilla/5.0 (Linux; Android 14) Yingbox/1.0"
    private const val POLL_MS = 300L
    private const val CANCEL_GRACE_MS = 2000L

    /** 同一输出文件的导出串行锁：防止暂停收尾未释放 SimpleCache 时新一轮导出抢先建缓存 */
    private val exportLocks = java.util.concurrent.ConcurrentHashMap<String, Any>()

    fun download(
        context: Context,
        masterUrl: String,
        outFile: File,
        estimatedBytes: Long,
        listener: YbHttpDownloader.ProgressListener?,
        isCancelled: () -> Boolean,
    ): File {
        val exportLock = exportLocks.getOrPut(outFile.absolutePath) { Any() }
        synchronized(exportLock) {
            while (true) {
                val outcome = exportOnce(
                    context, masterUrl, outFile, estimatedBytes, listener, isCancelled,
                )
                if (outcome.cancelled) {
                    outFile.delete()
                    throw YbDownloadCancelledException()
                }
                val err = outcome.error
                if (err == null) {
                    if (!outFile.exists() || outFile.length() <= 0L) {
                        throw YbDownloadException("HLS 合并失败（输出为空）")
                    }
                    return outFile
                }
                outFile.delete()
                throw err
            }
        }
    }

    /** 数据源包装：累计统计从缓存/网络消费的字节（进度依据） */
    private class CountingDataSource(
        private val upstream: DataSource,
        private val counter: AtomicLong,
    ) : DataSource {
        override fun addTransferListener(transferListener: TransferListener) {
            upstream.addTransferListener(transferListener)
        }

        override fun open(dataSpec: DataSpec): Long = upstream.open(dataSpec)

        override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
            val n = upstream.read(buffer, offset, length)
            if (n > 0) counter.addAndGet(n.toLong())
            return n
        }

        override fun getUri(): Uri? = upstream.uri

        override fun getResponseHeaders(): Map<String, List<String>> = upstream.responseHeaders

        override fun close() {
            upstream.close()
        }
    }

    private class CountingDataSourceFactory(
        private val upstream: DataSource.Factory,
        private val counter: AtomicLong,
    ) : DataSource.Factory {
        override fun createDataSource(): DataSource =
            CountingDataSource(upstream.createDataSource(), counter)
    }

    private class ExportOutcome(val cancelled: Boolean, val error: Exception?)

    private fun exportOnce(
        context: Context,
        inputUrl: String,
        outFile: File,
        estimatedBytes: Long,
        listener: YbHttpDownloader.ProgressListener?,
        isCancelled: () -> Boolean,
    ): ExportOutcome {
        outFile.delete()
        val thread = HandlerThread("yb-hls-export").apply { start() }
        val handler = Handler(thread.looper)
        val done = CountDownLatch(1)
        val consumed = AtomicLong(0)
        var error: Exception? = null
        val cancelled = AtomicBoolean(false)
        val cancelRequested = AtomicBoolean(false)
        var cancelAtMs = 0L
        var transformer: Transformer? = null
        var cache: SimpleCache? = null

        handler.post {
            try {
                val httpFactory = DefaultHttpDataSource.Factory()
                    .setUserAgent(UA)
                    .setAllowCrossProtocolRedirects(true)
                val cacheDir = YbHlsDownloader.cacheDirFor(outFile)
                runCatching { cacheDir.mkdirs() }
                val simpleCache = run {
                    var created: SimpleCache? = null
                    var lastError: Exception? = null
                    repeat(8) {
                        if (created == null) {
                            try {
                                created = SimpleCache(cacheDir, NoOpCacheEvictor())
                            } catch (e: Exception) {
                                lastError = e
                                Thread.sleep(250)
                            }
                        }
                    }
                    created ?: throw YbDownloadException(
                        "HLS 分片缓存初始化失败：${lastError?.message ?: "未知错误"}",
                    )
                }
                cache = simpleCache
                val cacheFactory = CacheDataSource.Factory()
                    .setCache(simpleCache)
                    .setUpstreamDataSourceFactory(httpFactory)
                    .setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)
                val mediaSourceFactory = DefaultMediaSourceFactory(
                    DefaultDataSource.Factory(
                        context,
                        CountingDataSourceFactory(cacheFactory, consumed),
                    ),
                )
                val assetLoaderFactory = DefaultAssetLoaderFactory(
                    context,
                    DefaultDecoderFactory.Builder(context).build(),
                    Clock.DEFAULT,
                    mediaSourceFactory,
                    DataSourceBitmapLoader(context) as BitmapLoader,
                )
                val t = Transformer.Builder(context)
                    .setAssetLoaderFactory(assetLoaderFactory)
                    .addListener(object : Transformer.Listener {
                        override fun onCompleted(
                            composition: Composition,
                            exportResult: ExportResult,
                        ) {
                            done.countDown()
                        }

                        override fun onError(
                            composition: Composition,
                            exportResult: ExportResult,
                            exportException: ExportException,
                        ) {
                            error = mapExportError(exportException)
                            done.countDown()
                        }
                    })
                    .build()
                transformer = t

                val edited = EditedMediaItem.Builder(MediaItem.fromUri(inputUrl)).build()
                // 独立音轨组必须转码（Transformer 需要把外部音轨混入）
                val composition = Composition.Builder(
                    EditedMediaItemSequence.Builder(edited).build(),
                ).build()
                t.start(composition, outFile.absolutePath)

                val poll = object : Runnable {
                    override fun run() {
                        if (done.count == 0L) return
                        val bytes = consumed.get()
                        val pctFromBytes = if (estimatedBytes > 0) {
                            bytes * 100.0 / estimatedBytes
                        } else {
                            -1.0
                        }
                        val holder = ProgressHolder()
                        val state = runCatching { t.getProgress(holder) }.getOrDefault(-1)
                        val official = if (state == Transformer.PROGRESS_STATE_AVAILABLE) {
                            holder.progress.toDouble()
                        } else {
                            -1.0
                        }
                        val percent = maxOf(pctFromBytes, official, 0.0)
                        Log.d(TAG, "legacy progress state=$state bytes=$bytes official=$official")
                        if (estimatedBytes > 0) {
                            val shownBytes = maxOf(
                                bytes,
                                (percent / 100.0 * estimatedBytes).toLong(),
                            ).coerceAtMost(estimatedBytes - 1)
                            listener?.onProgress(shownBytes, estimatedBytes)
                        } else {
                            listener?.onProgress(bytes, 0L)
                        }
                        handler.postDelayed(this, POLL_MS)
                    }
                }
                handler.postDelayed(poll, POLL_MS)
            } catch (e: Exception) {
                error = if (e is YbDownloadException) {
                    e
                } else {
                    YbDownloadException("HLS 合并失败：${e.message ?: "导出初始化异常"}")
                }
                done.countDown()
            }
        }

        while (true) {
            if (done.await(POLL_MS, TimeUnit.MILLISECONDS)) break
            if (isCancelled() && cancelRequested.compareAndSet(false, true)) {
                cancelAtMs = SystemClock.elapsedRealtime()
                handler.post { runCatching { transformer?.cancel() } }
            }
            if (cancelAtMs > 0 && SystemClock.elapsedRealtime() - cancelAtMs > CANCEL_GRACE_MS) {
                cancelled.set(true)
                break
            }
        }
        thread.quitSafely()
        runCatching { cache?.release() }
        cache = null

        if (cancelled.get()) return ExportOutcome(true, null)
        val err = error
        if (err != null) {
            outFile.delete()
            if (cancelRequested.get() || isCancelled()) {
                return ExportOutcome(true, null)
            }
            return ExportOutcome(false, err)
        }
        return ExportOutcome(false, null)
    }

    /** Transformer 导出异常 → 用户可读的失败原因（与新路径共用） */
    fun mapExportError(e: ExportException): YbDownloadException {
        val raw = e.message.orEmpty()
        val msg = when {
            raw.contains("DRM", true) ->
                "该流受 DRM 保护，暂不支持下载"
            e.errorCode == ExportException.ERROR_CODE_MUXING_FAILED ->
                "合并封装失败（音视频格式不受支持）"
            e.errorCode == ExportException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED ||
                e.errorCode == ExportException.ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT ->
                "网络异常，可稍后重试"
            e.errorCode == ExportException.ERROR_CODE_IO_BAD_HTTP_STATUS ->
                "m3u8/分片请求被拒绝（HTTP 状态异常），链接可能已失效"
            e.errorCode == ExportException.ERROR_CODE_IO_INVALID_HTTP_CONTENT_TYPE ->
                "该链接返回的不是可下载的视频流"
            else -> "HLS 合并失败：${raw.ifBlank { "未知错误" }}"
        }
        return YbDownloadException(msg)
    }
}
