package com.yingbox.yingbox_core.download

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.MediaMetadataRetriever
import android.media.MediaScannerConnection
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Build
import android.os.IBinder
import android.os.SystemClock
import android.provider.DocumentsContract
import android.util.Log
import androidx.core.app.NotificationCompat
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/**
 * 下载前台服务（dataSync 类型）：承载实际下载协程与独立通知通道的进度通知。
 *
 * - 同一时间只跑一个任务（⑥ 单任务）；后续 ⑦ 队列在此扩展
 * - 暂停 = 取消协程（.part 与断点已落盘，resume 续传）
 * - 没有运行中任务时自停（通知先撤）
 */
class YbDownloadService : Service() {

    private val TAG = "YbDownload"

    companion object {
        const val ACTION_ENQUEUE = "com.yingbox.player.download.ENQUEUE"
        const val ACTION_PAUSE = "com.yingbox.player.download.PAUSE"
        const val ACTION_RESUME = "com.yingbox.player.download.RESUME"
        const val ACTION_CANCEL = "com.yingbox.player.download.CANCEL"
        const val ACTION_RESTART = "com.yingbox.player.download.RESTART"
        /** 无 key：补位调度队列（并发空槽时启动下一个 WAITING 任务） */
        const val ACTION_PUMP = "com.yingbox.player.download.PUMP"
        /** 无 key：仅 Wi-Fi 开启且当前蜂窝，运行中任务全部转为排队 */
        const val ACTION_WIFI_PAUSE = "com.yingbox.player.download.WIFI_PAUSE"
        const val EXTRA_KEY = "key"
        private const val CHANNEL_NAME = "视频下载"
        private const val STATUS_CHANNEL_NAME = "下载进度与结果"
        private val activeJobs = ConcurrentHashMap<String, Job>()

        /**
         * pause/cancel 会先把 UI 状态改成 PAUSED/CANCELLED，再异步等协程退出。
         * 删除动作必须等这里清零，避免用户刚暂停就删除时仍与文件写入并发。
         */
        internal suspend fun awaitActiveJobsFinished(
            keys: Set<String>,
            timeoutMillis: Long = 20_000L,
        ): Set<String> = withTimeoutOrNull(timeoutMillis) {
            keys.toList().forEach { key ->
                activeJobs[key]?.join()
            }
            emptySet()
        } ?: keys.filterTo(mutableSetOf()) { activeJobs[it]?.isCompleted == false }
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val runningJobs = ConcurrentHashMap<String, Job>()
    // 各任务最近一次进度（让路等待时重发通知用，避免覆盖掉进度条）
    private val lastProgress = ConcurrentHashMap<String, LongArray>()
    // 各任务当前 HTTP 连接：暂停/取消时主动 disconnect，立即打断阻塞中的 read
    private val connections = ConcurrentHashMap<String, java.net.HttpURLConnection>()
    // 调度临界区：状态写入与 job 注册必须原子（否则暂停与补位调度交错会"复活"任务）
    private val schedulerLock = Any()
    private class ProgressThrottle {
        var lastPersistAt = -1000L
        var lastUiEmitAt = -250L
        var lastNotifyAt = -1000L
    }

    @Volatile
    private var latestStartId = 0

    /** 网络变化监听：Wi-Fi 恢复时补位，切换到计费网络时立即暂停。 */
    private val netCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            scope.launch { handleNetworkChanged() }
        }

        override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
            scope.launch { handleNetworkChanged() }
        }
    }
    private var netCallbackRegistered = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        val manager = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(
                NotificationChannel(
                    YbDownloadNotify.CHANNEL_ID,
                    CHANNEL_NAME,
                    NotificationManager.IMPORTANCE_LOW,
                ),
            )
            manager.createNotificationChannel(
                NotificationChannel(
                    YbDownloadNotify.STATUS_CHANNEL_ID,
                    STATUS_CHANNEL_NAME,
                    NotificationManager.IMPORTANCE_LOW,
                ),
            )
        }
        // 网络回调：仅 Wi-Fi 模式下 Wi-Fi 恢复自动续跑队列（服务因排队任务保活）
        runCatching {
            getSystemService(ConnectivityManager::class.java)
                .registerDefaultNetworkCallback(netCallback)
            netCallbackRegistered = true
        }
        // 前台化：Android 14 必须声明 dataSync 类型（core-ktx 1.10 无 ServiceCompat 三参版，
        // 直接用平台 API，startForeground(int,int) 自 API 29 起可用）
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(
                YbDownloadNotify.SERVICE_ID,
                buildNotification("准备下载…", 0, 0),
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
            )
        } else {
            startForeground(YbDownloadNotify.SERVICE_ID, buildNotification("准备下载…", 0, 0))
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        latestStartId = startId
        when (intent?.action) {
            // 补位调度：并发有空槽时从队列头启动下一个 WAITING 任务
            ACTION_PUMP -> pumpQueue()
            ACTION_WIFI_PAUSE -> pauseAllForWifi()
            else -> {
                val key = intent?.getStringExtra(EXTRA_KEY)
                if (key != null) {
                    when (intent.action) {
                        ACTION_ENQUEUE -> pumpQueue()
                        ACTION_RESUME -> {
                            markWaiting(key)
                            pumpQueue()
                        }
                        // 暂停/取消的收尾（join + 状态归位 + 通知）是异步的，
                        // 不能在这里同步 maybeStop（否则服务被销毁、scope.cancel
                        // 砍掉收尾协程，状态悬在 RUNNING——表现为"暂停无效"）
                        ACTION_PAUSE -> pauseTask(key)
                        ACTION_CANCEL -> cancelTask(key)
                        ACTION_RESTART -> restartTask(key)
                    }
                }
            }
        }
        YbDownloadManager.refresh(this)
        // 只有"留下能跑的任务"的操作才同步 maybeStop；
        // 暂停/取消的空槽补位由各自收尾协程的 pumpQueue + maybeStop 负责
        if (intent?.action == ACTION_ENQUEUE ||
            intent?.action == ACTION_RESUME ||
            intent?.action == ACTION_RESTART ||
            intent?.action == ACTION_PUMP
        ) {
            maybeStop()
        }
        return START_NOT_STICKY
    }

    /**
     * 队列调度：并发有空槽（默认 1，可配至 2）时按列表顺序启动 WAITING 任务。
     * 仅 Wi-Fi 开启且当前计费网络时保持排队，由网络回调在 Wi-Fi 恢复后重新触发。
     */
    private fun pumpQueue() {
        while (true) {
            val next = YbDownloadStore.load(this)
                .firstOrNull { it.status == YbDownloadStatus.WAITING } ?: break
            if (YbDownloadSettings.onlyWifi.value && !YbDownloadSettings.isUnmetered(this)) {
                updateServiceNotification() // 刷新"等待 Wi-Fi"聚合提示
                break
            }
            // 并发槽位在 startTaskInternal 的调度锁内再次校验，避免多个
            // PUMP（网络回调、任务收尾）交错时突破用户设置的并发上限。
            if (!startTaskInternal(next.key)) break
        }
        updateServiceNotification()
    }

    private fun handleNetworkChanged() {
        if (YbDownloadSettings.onlyWifi.value && !YbDownloadSettings.isUnmetered(this)) {
            pauseAllForWifi()
        } else {
            pumpQueue()
        }
    }

    /** 恢复/重试：非运行中任务归位 WAITING 进队，随后的 maybeStop/pump 触发调度 */
    private fun markWaiting(key: String) {
        // 允许在旧协程尚未退出时直接置 WAITING：调度锁保证不会并发启动同一任务。
        // 恢复到队列尾部，避免暂停前的旧位置插队。
        YbDownloadStore.resumeAtEnd(this, key)
    }

    /** 仅 Wi-Fi 开启且蜂窝网络：运行中任务全部取消协程并转为 WAITING（Wi-Fi 恢复自动续跑） */
    private fun pauseAllForWifi() {
        runningJobs.keys.toList().forEach { key ->
            val job = synchronized(schedulerLock) { runningJobs.remove(key) }
            job?.cancel()
            runCatching { connections.remove(key)?.disconnect() }
            scope.launch {
                job?.join()
                if (runningJobs.containsKey(key)) return@launch // 已被用户操作接管
                lastProgress.remove(key)
                YbDownloadStore.update(this@YbDownloadService, key) { t ->
                    if (t.status == YbDownloadStatus.RUNNING) {
                        t.copy(status = YbDownloadStatus.WAITING)
                    } else {
                        t
                    }
                }
                updateNotification(key, "等待 Wi-Fi（蜂窝网络已暂停下载）", 0, 0, ongoing = false)
                YbDownloadManager.refresh(this@YbDownloadService)
                updateServiceNotification()
                // 自停评估必须等各任务归位 WAITING 后逐个做，不能同步做
                // （否则 RUNNING 还没落盘成 WAITING，服务被提前销毁砍掉收尾协程）
                maybeStop()
            }
        }
        YbDownloadManager.refresh(this)
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        stopSelf()
    }

    override fun onDestroy() {
        // 逐个取消任务协程（而非 scope.cancel 连锅端）：让各协程走自己的
        // 取消收尾（catch 写 PAUSED / finally 刷状态），而不是被拦腰砍断
        runningJobs.values.forEach { it.cancel() }
        if (netCallbackRegistered) {
            runCatching {
                getSystemService(ConnectivityManager::class.java)
                    .unregisterNetworkCallback(netCallback)
            }
        }
        super.onDestroy()
    }

    /**
     * 启动单个任务（由 pumpQueue 在有空闲并发槽位时调用）。
     * 状态改 RUNNING 与 job 注册在调度锁内原子完成：
     * 若此刻已被暂停（状态非 WAITING）则放弃启动，杜绝"暂停后又被拉起来"
     */
    private fun startTaskInternal(key: String): Boolean = synchronized(schedulerLock) {
        if (runningJobs.size >= YbDownloadSettings.concurrency.value) {
            return@synchronized false
        }
        val task = YbDownloadStore.load(this).firstOrNull { it.key == key }
            ?: return@synchronized false
        if (runningJobs.containsKey(key)) return@synchronized false
        if (task.status != YbDownloadStatus.WAITING) return@synchronized false
        val treeUri = task.treeUri.takeIf { it.isNotBlank() }?.let { Uri.parse(it) }
            ?: YbDownloadStorage.savedTreeUri(this)
        if (treeUri == null) {
            markFailed(key, "未选择保存目录，请重新点按下载选择目录")
            return@synchronized false
        }
        val displayName = task.displayName.ifBlank {
            val ext = YbDownloadStorage.extFromUrl(task.url) ?: ".mp4"
            "${YbDownloadStorage.sanitizeTitle(task.title)}$ext"
        }
        // HLS 按源容器拼接：TS 源产物为 .ts，阶段 2 解析出容器后回填正确扩展名
        var saveName = displayName
        val part = YbDownloadStorage.partFile(this, key)
        // 断点以 .part 实际长度为准：把记录里的进度同步成文件真实大小，
        // 杜绝"记录 109MB / 文件 21MB"这类脱钩导致 UI 进度倒退
        val resumeBytes = runCatching { if (part.exists()) part.length() else 0L }.getOrDefault(0L)
        var launched = false
        YbDownloadStore.update(this, key) { t ->
            // 锁内二次校验：期间被暂停/取消的，放弃本次启动
            if (t.status != YbDownloadStatus.WAITING) {
                t
            } else {
                launched = true
                t.copy(
                    status = YbDownloadStatus.RUNNING,
                    treeUri = treeUri.toString(),
                    displayName = displayName,
                    partPath = part.absolutePath,
                    downloaded = resumeBytes,
                    errorMsg = "",
                )
            }
        }
        if (!launched) return@synchronized false
        YbDownloadManager.refresh(this)
        // LAZY 启动：先注册进运行表再真正开跑，避免协程先行结束导致注册表泄漏
        val job = scope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            updateServiceNotification()
            val myJob = coroutineContext[Job]!!
            val progressThrottle = ProgressThrottle()
            try {
                val result = if (YbDownloadStorage.isHlsUrl(task.url)) {
                    // m3u8：两阶段（分片下载 → 本地合并），暂停即时断流、分片级断点续传
                    YbHlsDownloader.download(
                        this@YbDownloadService,
                        task.url,
                        part,
                        object : YbHlsDownloader.HlsListener {
                            override fun onDownloadProgress(downloaded: Long, total: Long) {
                                if (total > 0) {
                                    updateHlsProgress(key, downloaded, total, progressThrottle)
                                } else {
                                    updateHlsBytes(key, downloaded)
                                }
                            }

                            override fun onMergeProgress(percent: Int) {
                                updateHlsMergeProgress(key, percent, progressThrottle)
                            }

                            override fun onOutputExt(ext: String) {
                                if (saveName.endsWith(".mp4") && ext != ".mp4") {
                                    saveName = saveName.removeSuffix(".mp4") + ext
                                    YbDownloadStore.update(this@YbDownloadService, key) {
                                        it.copy(displayName = saveName)
                                    }
                                }
                            }
                        },
                        isCancelled = { !myJob.isActive },
                        onConnection = { conn ->
                            if (conn == null) connections.remove(key) else connections[key] = conn
                        },
                    )
                } else {
                    YbHttpDownloader.download(
                        this@YbDownloadService,
                        task.url,
                        part,
                        resumeBytes,
                        object : YbHttpDownloader.ProgressListener {
                            override fun onProgress(downloaded: Long, total: Long) {
                                updateProgress(key, downloaded, total, progressThrottle)
                            }

                            override fun onYieldWait() {
                                val p = lastProgress[key]
                                val downloaded = p?.getOrNull(0) ?: 0L
                                val total = p?.getOrNull(1) ?: 0L
                                val percent = if (total > 0) (downloaded * 100 / total).toInt() else 0
                                updateNotification(
                                    key,
                                    "为播放让路，暂缓下载…（${
                                        YbDownloadStorage.formatBytes(this@YbDownloadService, downloaded)
                                    }${if (total > 0) "/" + YbDownloadStorage.formatBytes(this@YbDownloadService, total) else ""}）",
                                    percent,
                                    if (total > 0) 100 else 0,
                                    ongoing = true,
                                )
                            }
                        },
                        isCancelled = { !myJob.isActive },
                        onConnection = { conn ->
                            if (conn == null) connections.remove(key) else connections[key] = conn
                        },
                    )
                }
                val detectedExt = YbMediaFileType.detectExtension(result)
                if (detectedExt != null) {
                    val correctedName = YbDownloadStorage.replaceExtension(saveName, detectedExt)
                    if (correctedName != saveName) {
                        saveName = correctedName
                        YbDownloadStore.update(this@YbDownloadService, key) {
                            it.copy(displayName = correctedName)
                        }
                        YbDownloadManager.refresh(this@YbDownloadService)
                    }
                }
                saveToTarget(key, treeUri, saveName, result) { !myJob.isActive }
            } catch (e: YbDownloadCancelledException) {
                // 所有权校验：本协程仍是该任务的持有者才归位 PAUSED。
                // 若已被 pause/cancel/restart 抢先移除（快速恢复/重下场景），
                // 由对应操作的收尾协程负责归位——旧协程不得污染新任务的状态
                if (runningJobs[key] === myJob) {
                    YbDownloadStore.update(this@YbDownloadService, key) { t ->
                        // 用户已在退出过程中点了"续传"（状态已改 WAITING）时不覆盖，
                        // 否则旧协程会把刚排上的任务打回暂停，表现为"恢复没反应"
                        if (t.status == YbDownloadStatus.RUNNING) {
                            t.copy(status = YbDownloadStatus.PAUSED)
                        } else {
                            t
                        }
                    }
                }
            } catch (e: YbDownloadException) {
                if (runningJobs[key] === myJob) {
                    markFailed(key, e.message ?: "下载失败")
                }
            } catch (e: Exception) {
                if (runningJobs[key] === myJob) {
                    markFailed(key, e.message ?: "网络异常，可重试续传")
                }
            } finally {
                activeJobs.remove(key, myJob)
                // 同样的所有权校验：新任务已接管时不得把新 job 从运行表挤掉，
                // 也不得触发本任务的通知/自停（否则会打断新任务的前台服务）
                if (runningJobs[key] === myJob) {
                    runningJobs.remove(key)
                    lastProgress.remove(key)
                    connections.remove(key)
                    YbDownloadManager.refresh(this@YbDownloadService)
                    postNotificationForState(key)
                    updateServiceNotification()
                    // 空出的并发槽位补位调度下一个排队任务，随后再评估自停
                    pumpQueue()
                    maybeStop()
                }
            }
        }
        activeJobs[key] = job
        runningJobs[key] = job
        job.start()
        true
    }

    private fun pauseTask(key: String) {
        val job = synchronized(schedulerLock) {
            val j = runningJobs.remove(key)
            if (j == null) {
                // 无运行协程（WAITING 排队中 / 极端悬空态）：直接归位 PAUSED
                YbDownloadStore.update(this, key) { t ->
                    if (t.status == YbDownloadStatus.WAITING || t.status == YbDownloadStatus.RUNNING) {
                        t.copy(status = YbDownloadStatus.PAUSED)
                    } else {
                        t
                    }
                }
                YbDownloadManager.refresh(this)
            }
            j
        }
        if (job == null) return
        // 先取消：下载循环在下一个检查点抛出取消异常并落盘断点
        job.cancel()
        // 主动打断阻塞中的网络读（否则要等 20s 读超时才响应，表现为"暂停无效"）
        runCatching { connections.remove(key)?.disconnect() }
        // 立刻把状态落成 PAUSED 并刷新 UI：按钮/文案即时响应，
        // 不等导出线程收敛（HLS 取消最多还要 2s 宽限，等待期间用户会以为没点上）
        YbDownloadStore.update(this, key) { t ->
            if (t.status == YbDownloadStatus.RUNNING) t.copy(status = YbDownloadStatus.PAUSED) else t
        }
        YbDownloadManager.refresh(this)
        scope.launch {
            // 等写协程完全退出（滞后的一次进度回写不会盖掉这条通知）
            job.join()
            // 接管校验：等待期间用户已恢复/重下（新 job 已入表）则本操作作废
            if (runningJobs.containsKey(key)) return@launch
            // 权威归位：无论协程走 catch 路径、启动前被取消、还是卡在
            // read 超时后退出，只要落盘状态还是 RUNNING 一律归 PAUSED
            YbDownloadStore.update(this@YbDownloadService, key) { t ->
                if (t.status == YbDownloadStatus.RUNNING) {
                    t.copy(status = YbDownloadStatus.PAUSED)
                } else {
                    t
                }
            }
            lastProgress.remove(key)
            val task = YbDownloadStore.load(this@YbDownloadService)
                .firstOrNull { it.key == key }
            // 等待期间用户已点续传（状态已变 WAITING/新任务已启动）时不要覆盖成"已暂停"通知
            if (task?.status == YbDownloadStatus.PAUSED) {
                val downloaded = task.downloaded
                updateNotification(
                    key,
                    when {
                        task.phase == "merging" -> "已暂停（分片已就绪，可继续合并）"
                        downloaded > 0 ->
                            "已暂停（${YbDownloadStorage.formatBytes(this@YbDownloadService, downloaded)}），可在下载管理续传"
                        else -> "已暂停"
                    },
                    0, 0, ongoing = false,
                )
            }
            YbDownloadManager.refresh(this@YbDownloadService)
            updateServiceNotification()
            // 暂停腾出的并发槽位补位下一个排队任务
            pumpQueue()
            maybeStop()
        }
    }

    /**
     * 取消：停止任务并标记 CANCELLED，保留任务与 .part 断点（可续传/重下）。
     * join 后做状态权威归位，避免与进度回写竞态。
     */
    private fun cancelTask(key: String) {
        val job = synchronized(schedulerLock) { runningJobs.remove(key) }
        job?.cancel()
        runCatching { connections.remove(key)?.disconnect() }
        scope.launch {
            job?.join()
            // 接管校验：等待期间用户已恢复/重下（新 job 已入表）则本操作作废
            if (runningJobs.containsKey(key)) return@launch
            lastProgress.remove(key)
            // 以 .part 实际长度校准已下载量（进度落盘节流 1s，最多滞后一个窗口）。
            // HLS 任务跳过：下载阶段 .part 尚未生成，分片字节由 manifest 管理，校准会误清零
            val taskNow = YbDownloadStore.load(this@YbDownloadService).firstOrNull { it.key == key }
            val isHls = taskNow?.let { YbDownloadStorage.isHlsUrl(it.url) } == true
            val partBytes = if (isHls) {
                -1L
            } else {
                taskNow?.partPath
                    ?.takeIf { it.isNotBlank() }
                    ?.let { runCatching { File(it).length() }.getOrDefault(-1L) } ?: -1L
            }
            YbDownloadStore.update(this@YbDownloadService, key) { t ->
                // 已完成/已失败的保留原状态；其余一律归 CANCELLED
                when (t.status) {
                    YbDownloadStatus.DONE, YbDownloadStatus.FAILED -> t
                    else -> t.copy(
                        status = YbDownloadStatus.CANCELLED,
                        errorMsg = "",
                        downloaded = if (partBytes >= 0) partBytes else t.downloaded,
                    )
                }
            }
            updateNotification(key, "已取消（保留断点，可继续或重新下载）", 0, 0, ongoing = false)
            YbDownloadManager.refresh(this@YbDownloadService)
            updateServiceNotification()
            // 取消腾出的并发槽位补位下一个排队任务
            pumpQueue()
            maybeStop()
        }
    }

    /** 重新下载：丢弃 .part 断点与进度，回到队尾排队（等旧协程完全退出后再重置，防并发写 .part） */
    private fun restartTask(key: String) {
        val job = synchronized(schedulerLock) { runningJobs.remove(key) }
        job?.cancel()
        runCatching { connections.remove(key)?.disconnect() }
        scope.launch {
            job?.join()
            // 接管校验：等待期间已有新任务启动则本操作作废
            if (runningJobs.containsKey(key)) return@launch
            val task = YbDownloadStore.load(this@YbDownloadService)
                .firstOrNull { it.key == key } ?: return@launch
            if (task.partPath.isNotBlank()) {
                runCatching { File(task.partPath).delete() }
                YbHlsDownloader.clearCacheForPart(task.partPath)
            }
            YbDownloadStore.update(this@YbDownloadService, key) { t ->
                t.copy(downloaded = 0, total = 0, docUri = "", status = YbDownloadStatus.WAITING, phase = "")
            }
            YbDownloadManager.refresh(this@YbDownloadService)
            pumpQueue()
            maybeStop()
        }
    }

    /** HLS 分片下载进度：按"已下载字节 / 动态估算总量"落盘与展示（与直链同语义，总量为约值） */
    private fun updateHlsProgress(
        key: String,
        downloaded: Long,
        total: Long,
        throttle: ProgressThrottle,
    ) {
        YbDownloadManager.updateLiveProgress(key, downloaded, total)
        val now = SystemClock.elapsedRealtime()
        if (now - throttle.lastPersistAt >= 1000) {
            throttle.lastPersistAt = now
            YbDownloadStore.update(this, key) {
                it.copy(downloaded = downloaded, total = total, phase = "")
            }
        }
        lastProgress[key] = longArrayOf(downloaded, total)
        val percent = if (total > 0) {
            (downloaded * 100.0 / total).coerceIn(0.0, 99.0)
        } else {
            0.0
        }
        updateNotification(
            key,
            "下载中 ${YbDownloadStorage.hlsPercentText(downloaded, total)}%（HLS）",
            percent.toInt(),
            100,
            ongoing = true,
        )
    }

    /** HLS 本地合并进度：分片已就绪，纯本地封装（不耗流量），按百分比展示 */
    private fun updateHlsMergeProgress(
        key: String,
        percent: Int,
        throttle: ProgressThrottle,
    ) {
        val p = percent.coerceIn(0, 99)
        YbDownloadManager.updateLiveMergeProgress(key, p)
        val now = SystemClock.elapsedRealtime()
        if (now - throttle.lastPersistAt >= 1000) {
            throttle.lastPersistAt = now
            YbDownloadStore.update(this, key) {
                it.copy(downloaded = p.toLong(), total = 100L, phase = "merging")
            }
        }
        lastProgress[key] = longArrayOf(p.toLong(), 100L)
        updateNotification(key, "合并中 $p%（本地封装，不耗流量）", p, 100, ongoing = true)
    }

    /** HLS 无法估算总量时的进度：上报已下载字节，UI 走不确定进度 + 已下载量 */
    private fun updateHlsBytes(key: String, bytes: Long) {
        YbDownloadManager.updateLiveProgress(key, bytes, 0L)
        lastProgress[key] = longArrayOf(bytes, 0L)
        updateNotification(
            key,
            "下载中（已下载 ${YbDownloadStorage.formatBytes(this, bytes)}）",
            0, 0,
            ongoing = true,
        )
    }

    private fun updateProgress(
        key: String,
        downloaded: Long,
        total: Long,
        throttle: ProgressThrottle,
    ) {
        // 分块回调非常密（64KB/块，10MB/s ≈ 150 次/秒），三路出口全部节流，
        // 否则内存快照把 EventChannel 打成风暴、通知变成 Binder IPC 风暴，
        // 全 app（包括与下载无关的页面切换）都会跟着卡顿：
        // - UI 快照（StateFlow→Dart）：250ms 一次，进度条 4 帧/秒足够顺滑
        // - 落盘：维持 1s 一次（断点恢复以 .part 文件长度为准，不受影响）
        // - 通知：1s 一次，完成时立即发最终态
        val now = SystemClock.elapsedRealtime()
        val finished = total > 0 && downloaded >= total
        if (now - throttle.lastUiEmitAt >= 250 || finished) {
            throttle.lastUiEmitAt = now
            YbDownloadManager.updateLiveProgress(key, downloaded, total)
        }
        if (now - throttle.lastPersistAt >= 1000 || finished) {
            throttle.lastPersistAt = now
            YbDownloadStore.update(this, key) { t ->
                t.copy(downloaded = downloaded, total = total)
            }
        }
        lastProgress[key] = longArrayOf(downloaded, total)
        if (now - throttle.lastNotifyAt >= 1000 || finished) {
            throttle.lastNotifyAt = now
            val percent = if (total > 0) (downloaded * 100 / total).toInt() else 0
            updateNotification(
                key,
                "${YbDownloadStorage.formatBytes(this, downloaded)}/" +
                    "${YbDownloadStorage.formatBytes(this, total)}（$percent%）",
                percent,
                100,
                ongoing = true,
            )
        }
    }

    /** .part 拷贝到 SAF 目标目录，完成后删除 .part；拷贝中可被取消（保留 .part 供续传） */
    private fun saveToTarget(
        key: String,
        treeUri: Uri,
        displayName: String,
        part: File,
        isCancelled: () -> Boolean,
    ) {
        var createdDocUri: Uri? = null
        try {
            if (!YbDownloadStorage.hasSpaceInTarget(this, treeUri, part.length())) {
                throw YbDownloadException("保存目录存储空间不足，已下载内容仍保留，可清理空间后重试")
            }
            val (docUri, out) = YbDownloadStorage.createDocument(
                this, treeUri, displayName, YbDownloadStorage.mimeFromName(displayName),
            )
            createdDocUri = docUri
            // 手动计数拷贝：完成后比对字节数，不一致视为失败（保留 .part 可重试）
            var copied = 0L
            part.inputStream().use { input ->
                out.use { output ->
                    val buf = ByteArray(64 * 1024)
                    while (true) {
                        if (isCancelled()) throw YbDownloadCancelledException()
                        val n = input.read(buf)
                        if (n == -1) break
                        output.write(buf, 0, n)
                        copied += n
                    }
                    output.flush()
                }
            }
            if (copied != part.length()) {
                throw YbDownloadException("保存不完整（$copied/${part.length()}）")
            }
            if (isCancelled()) throw YbDownloadCancelledException()
            val finalName = runCatching {
                contentResolver.query(
                    docUri, arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                    null, null, null,
                )?.use { if (it.moveToFirst()) it.getString(0) else null }
            }.getOrNull() ?: displayName
            registerIntoLibrary(docUri, treeUri, finalName)
            YbDownloadStore.update(this, key) {
                it.copy(
                    status = YbDownloadStatus.DONE, docUri = docUri.toString(), treeUri = treeUri.toString(),
                    displayName = finalName, downloaded = copied, total = copied, phase = "", errorMsg = "",
                )
            }
            part.delete()
        } catch (e: Exception) {
            // 拷贝失败/取消保留 .part，可重试；已创建的残缺文档先删掉
            createdDocUri?.let { YbDownloadStorage.deleteDocument(this, it.toString()) }
            when (e) {
                is YbDownloadAuthException -> {
                    // 授权失效/目录不可用：清记忆目录与任务内嵌 treeUri，
                    // 下次点按下载会重新引导选目录，选完自动续传
                    YbDownloadStorage.clearSavedTreeUri(this, treeUri)
                    YbDownloadStore.update(this, key) {
                        if (it.treeUri == treeUri.toString()) it.copy(treeUri = "") else it
                    }
                    throw e
                }
                is SecurityException -> {
                    YbDownloadStorage.clearSavedTreeUri(this, treeUri)
                    YbDownloadStore.update(this, key) {
                        if (it.treeUri == treeUri.toString()) it.copy(treeUri = "") else it
                    }
                    throw YbDownloadAuthException("保存目录授权已失效，请重新选择下载目录")
                }
                is YbDownloadException -> throw e
                else -> throw YbDownloadException("保存失败：${e.message ?: "目标目录不可写（授权可能已失效）"}")
            }
        }
    }

    private fun markFailed(key: String, message: String) {
        YbDownloadStore.update(this, key) {
            it.copy(status = YbDownloadStatus.FAILED, errorMsg = message)
        }
        YbDownloadManager.refresh(this)
    }

    /**
     * ⑨ 下载完成自动入库：
     * - 主存储目标（primary:）：物理路径推得出来 → MediaScannerConnection 扫描，
     *   MediaStore 立即收录，视频库/相册/系统播放器可见；
     * - 同时登记 App 内索引表（所有目标都登记）：主存储条目展示时按 MediaStore
     *   路径去重兜底，SD 卡等 MediaStore 盲区则靠索引展示与删除。
     */
    private fun registerIntoLibrary(docUri: Uri, treeUri: Uri, displayName: String) {
        runCatching {
            val docId = DocumentsContract.getDocumentId(docUri)
            val mediaStorePath = YbDownloadStorage.externalDocumentPath(docUri, docId)
            val size = runCatching {
                contentResolver.query(
                    docUri,
                    arrayOf(DocumentsContract.Document.COLUMN_SIZE),
                    null, null, null,
                )?.use { c -> if (c.moveToFirst()) c.getLong(0) else 0L } ?: 0L
            }.getOrDefault(0L)
            // 一次性取时长/分辨率（保存目录本机 IO，开销可忽略；取不到按 0，卡片会自动补）
            var durationMs = 0L
            var width = 0
            var height = 0
            runCatching {
                val retriever = MediaMetadataRetriever()
                try {
                    retriever.setDataSource(this, docUri)
                    durationMs = retriever.extractMetadata(
                        MediaMetadataRetriever.METADATA_KEY_DURATION,
                    )?.toLongOrNull() ?: 0L
                    width = retriever.extractMetadata(
                        MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH,
                    )?.toIntOrNull() ?: 0
                    height = retriever.extractMetadata(
                        MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT,
                    )?.toIntOrNull() ?: 0
                } finally {
                    retriever.release()
                }
            }
            YbDownloadedIndex.register(
                this,
                YbDownloadedIndex.Entry(
                    docUri = docUri.toString(),
                    treeUri = treeUri.toString(),
                    displayName = displayName,
                    sizeBytes = size,
                    durationMs = durationMs,
                    width = width,
                    height = height,
                    mediaStorePath = mediaStorePath,
                    registeredAt = System.currentTimeMillis(),
                ),
            )
            if (mediaStorePath.isNotBlank()) {
                MediaScannerConnection.scanFile(
                    this,
                    arrayOf(mediaStorePath),
                    arrayOf(YbDownloadStorage.mimeFromName(displayName)),
                    null,
                )
            }
        }.onFailure { Log.w(TAG, "register into library failed: ${it.message}") }
    }

    private fun postNotificationForState(key: String) {
        val task = YbDownloadStore.load(this).firstOrNull { it.key == key } ?: return
        when (task.status) {
            YbDownloadStatus.DONE -> updateNotification(
                key, "「${task.displayName}」下载完成", 100, 100, ongoing = false,
            )
            YbDownloadStatus.FAILED -> updateNotification(
                key, task.errorMsg.ifBlank { "下载失败" }, 0, 0, ongoing = false,
            )
            else -> Unit
        }
        // 自停评估由调用方（finally 的 pumpQueue + maybeStop）统一处理
    }

    private fun maybeStop() {
        // 有排队任务时不自停：服务保持前台监听网络变化（仅 Wi-Fi 恢复自动续跑）
        val hasWaiting = YbDownloadStore.load(this).any { it.status == YbDownloadStatus.WAITING }
        if (runningJobs.isEmpty() && !hasWaiting) {
            // 用当前 startId 自停：暂停收尾的异步 maybeStop 不能误杀刚收到的续传请求。
            if (stopSelfResult(latestStartId)) {
                // REMOVE：服务保活通知撤掉；各任务的完成/失败结果是独立通知，不受影响
                stopForeground(Service.STOP_FOREGROUND_REMOVE)
            }
        } else if (runningJobs.isEmpty()) {
            updateServiceNotification() // 全部排队中：刷新聚合通知（等待原因）
        }
    }

    private fun updateNotification(
        key: String,
        text: String,
        progress: Int,
        max: Int,
        ongoing: Boolean,
    ) {
        val nm = getSystemService(NotificationManager::class.java)
        val id = YbDownloadNotify.idFor(key)
        if (!YbDownloadSettings.notificationsEnabled.value) {
            nm.cancel(id)
            return
        }
        nm.notify(
            id,
            buildNotification(
                text,
                progress,
                max,
                ongoing,
                channelId = YbDownloadNotify.STATUS_CHANNEL_ID,
            ),
        )
    }

    /** 服务保活通知显示聚合状态（"下载中 N 个 / 等待 M 个"），任务详情各自独立通知 */
    private fun updateServiceNotification() {
        val n = runningJobs.size
        val w = YbDownloadStore.load(this).count { it.status == YbDownloadStatus.WAITING }
        if (n == 0 && w == 0) return
        val text = buildString {
            if (n > 0) append("下载中 $n 个任务")
            if (w > 0) {
                if (isNotEmpty()) append("，")
                append("等待 $w 个")
                if (YbDownloadSettings.onlyWifi.value && !YbDownloadSettings.isUnmetered(this@YbDownloadService)) {
                    append("（Wi-Fi 未连接）")
                }
            }
        }
        val nm = getSystemService(NotificationManager::class.java)
        nm.notify(YbDownloadNotify.SERVICE_ID, buildNotification(text, 0, 0))
    }

    private fun buildNotification(
        text: String,
        progress: Int,
        max: Int,
        ongoing: Boolean = true,
        channelId: String = YbDownloadNotify.CHANNEL_ID,
    ): Notification {
        val openDownloads = packageManager.getLaunchIntentForPackage(packageName)?.apply {
            action = YbDownloadNotify.ACTION_OPEN_DOWNLOADS
            addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
        }
        val openIntent = openDownloads?.let {
            PendingIntent.getActivity(
                this, 0, it, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }
        return NotificationCompat.Builder(this, channelId)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentTitle("视频下载")
            .setContentText(text)
            .setContentIntent(openIntent)
            .setOngoing(ongoing)
            .setSilent(true)
            .setOnlyAlertOnce(true)
            .apply {
                if (max > 0) setProgress(max, progress, false)
            }
            .build()
    }
}
