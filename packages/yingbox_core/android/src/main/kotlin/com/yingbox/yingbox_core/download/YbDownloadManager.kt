package com.yingbox.yingbox_core.download

import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import java.io.File
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

enum class YbRedownloadResult {
    STARTED,
    TASK_NOT_FOUND,
    FILE_DELETE_FAILED,
}

/**
 * 下载任务管理入口（UI 层唯一交互点）：
 * - tasks：实时任务状态流，列表页收集渲染进度
 * - enqueue/pause/resume/cancel/retry：全部转为 Intent 交给前台服务执行
 * - key 与播放缓存同源（归一化 URL），同一视频不重复建任务
 */
object YbDownloadManager {

    private val _tasks = MutableStateFlow<List<YbDownloadTask>>(emptyList())
    val tasks: StateFlow<List<YbDownloadTask>> = _tasks

    private val _speeds = MutableStateFlow<Map<String, Long>>(emptyMap())
    /** 当前下载速度（字节/秒），由实时进度样本计算；0 表示暂无速度。 */
    val speeds: StateFlow<Map<String, Long>> = _speeds

    private data class LiveSample(val atMs: Long, val bytes: Long)
    private val samples = mutableMapOf<String, LiveSample>()
    private val lock = Any()

    /** 通知服务与 UI 刷新任务快照（服务在状态变化时调用） */
    fun refresh(context: Context) = synchronized(lock) {
        YbDownloadSettings.init(context) // 幂等，确保设置流已从 prefs 载入
        val tasks = YbDownloadStore.load(context)
        _tasks.value = tasks
        val running = tasks.filter { it.status == YbDownloadStatus.RUNNING }.mapTo(mutableSetOf()) {
            it.key
        }
        samples.keys.removeAll { it !in running }
        _speeds.value = _speeds.value.filterKeys { it in running }
    }

    /** 下载中的进度直更（内存态，不落盘；UI 实时刷新用） */
    fun updateLiveProgress(key: String, downloaded: Long, total: Long) = synchronized(lock) {
        _tasks.value = _tasks.value.map {
            if (it.key == key) it.copy(downloaded = downloaded, total = total) else it
        }
        val now = SystemClock.elapsedRealtime()
        val previous = samples[key]
        if (previous == null) {
            samples[key] = LiveSample(now, downloaded)
        } else {
            val elapsed = now - previous.atMs
            if (elapsed >= 500L) {
                val delta = (downloaded - previous.bytes).coerceAtLeast(0L)
                _speeds.value = _speeds.value + (key to delta * 1000L / elapsed)
                samples[key] = LiveSample(now, downloaded)
            }
        }
    }

    /** HLS 本地合并按百分比推进，不参与字节速度统计。 */
    fun updateLiveMergeProgress(key: String, percent: Int) = synchronized(lock) {
        _tasks.value = _tasks.value.map {
            if (it.key == key) {
                it.copy(downloaded = percent.toLong(), total = 100L, phase = "merging")
            } else {
                it
            }
        }
        samples.remove(key)
        _speeds.value = _speeds.value - key
    }

    fun clearLiveMetrics(key: String) = synchronized(lock) {
        samples.remove(key)
        _speeds.value = _speeds.value - key
    }

    fun taskFor(tasks: List<YbDownloadTask>, url: String): YbDownloadTask? =
        matchTask(tasks, taskKeyOf(url), url)

    internal fun matchTask(
        tasks: List<YbDownloadTask>,
        key: String,
        url: String,
    ): YbDownloadTask? =
        tasks.firstOrNull { it.key == key }
            ?: tasks.firstOrNull { it.url == url }

    fun taskKeyOf(url: String): String =
        runCatching { YbHttpDownloader.taskKey(url) }.getOrDefault(url)

    /** 应用启动时补跑排队任务；Android 8+ 使用前台服务，7.x 使用普通服务。 */
    fun startQueue(context: Context) {
        startServiceCompat(
            context.applicationContext,
            Intent(context, YbDownloadService::class.java)
                .setAction(YbDownloadService.ACTION_PUMP),
        )
    }

    data class EnqueueResult(val taskId: String, val alreadyExists: Boolean)

    /** 返回 null 表示新任务需要先授权保存目录。已有任务的状态保持原样。 */
    fun enqueue(context: Context, url: String, title: String, treeUri: Uri?): EnqueueResult? {
        val app = context.applicationContext
        val key = taskKeyOf(url)
        val existing = matchTask(YbDownloadStore.load(app), key, url)
        if (existing != null) {
            val stale = existing.status == YbDownloadStatus.DONE &&
                !YbDownloadStorage.documentExists(app, existing.docUri) &&
                YbDownloadedIndex.isTreeReachable(app, existing.treeUri)
            if (!stale) return EnqueueResult(existing.key, alreadyExists = true)
        }
        if (treeUri == null) return null
        if (existing != null) {
            // 文件已在应用外删除，清理旧记录后允许再次下载。
            YbDownloadedIndex.remove(app, existing.docUri)
            YbDownloadStore.mutate(app) { tasks -> tasks.filterNot { it == existing } }
        }
        YbDownloadStore.mutate(app) { tasks ->
            tasks + YbDownloadTask(
                key = key,
                url = url,
                title = title,
                treeUri = treeUri.toString(),
                displayName = "",
                partPath = "",
                docUri = "",
                downloaded = 0,
                total = 0,
                status = YbDownloadStatus.WAITING,
                errorMsg = "",
                updatedAt = System.currentTimeMillis(),
            )
        }
        refresh(app)
        startService(app, YbDownloadService.ACTION_ENQUEUE, key)
        return EnqueueResult(key, alreadyExists = false)
    }

    fun pause(context: Context, key: String) =
        send(context.applicationContext, YbDownloadService.ACTION_PAUSE, key)

    /** 恢复：任务回到队列尾部等待调度（有空闲并发槽位时立即开始） */
    fun resume(context: Context, key: String) {
        val app = context.applicationContext
        val status = YbDownloadStore.load(app)
            .firstOrNull { it.key == key }
            ?.status
            ?: return
        if (status == YbDownloadStatus.RUNNING || status == YbDownloadStatus.DONE) return
        if (status == YbDownloadStatus.WAITING) {
            // 已在队列中：只触发自动补位，不重复移动队列位置。
            startQueue(app)
            return
        }
        // 先同步归位排队状态，在线列表与下载管理不必等服务进程醒来才更新。
        YbDownloadStore.resumeAtEnd(app, key)
        refresh(app)
        send(app, YbDownloadService.ACTION_RESUME, key)
    }

    fun retry(context: Context, key: String) =
        send(context.applicationContext, YbDownloadService.ACTION_RESUME, key)

    /** 队列顺序调整（仅排队中的任务可移动）：offset -1 = 上移一位，+1 = 下移一位 */
    fun move(context: Context, key: String, offset: Int) {
        val app = context.applicationContext
        YbDownloadStore.mutate(app) { tasks ->
            val indices = tasks.indices.filter { tasks[it].status == YbDownloadStatus.WAITING }
            val position = indices.indexOfFirst { tasks[it].key == key }
            val target = indices.getOrNull(position + offset)
            if (position < 0 || target == null) return@mutate tasks
            val index = indices[position]
            tasks.toMutableList().apply {
                this[index] = tasks[target]
                this[target] = tasks[index]
            }
        }
        refresh(app)
    }

    /**
     * 取消下载：停止任务并标记 CANCELLED，**保留任务与 .part 断点**，
     * 后续可继续下载（断点续传）或重新下载（从头）。收尾由服务在协程 join 后执行。
     */
    fun cancel(context: Context, key: String) =
        send(context.applicationContext, YbDownloadService.ACTION_CANCEL, key)

    /** 重新下载：丢弃 .part 断点，从 0 开始 */
    fun restart(context: Context, key: String) =
        send(context.applicationContext, YbDownloadService.ACTION_RESTART, key)

    /**
     * 下载记录统一重新下载入口。
     *
     * 已完成任务会先删除旧文件，确认删除成功后再回到自动队列；删除被系统拒绝时
     * 不改变任务，避免新旧文件同时残留。其他状态沿用服务的停止、清理断点和重启流程。
     */
    suspend fun redownload(context: Context, key: String): YbRedownloadResult {
        val app = context.applicationContext
        val task = YbDownloadStore.load(app).firstOrNull { it.key == key }
            ?: return YbRedownloadResult.TASK_NOT_FOUND
        if (task.status != YbDownloadStatus.DONE) {
            restart(app, key)
            return YbRedownloadResult.STARTED
        }

        if (!YbDownloadStorage.deleteTaskDocument(app, task)) {
            return YbRedownloadResult.FILE_DELETE_FAILED
        }
        YbDownloadedIndex.remove(app, task.docUri)
        if (task.partPath.isNotBlank()) {
            runCatching { File(task.partPath).delete() }
            YbHlsDownloader.clearCacheForPart(task.partPath)
        }
        val nextTree = YbDownloadStorage.savedTreeUri(app)?.toString().orEmpty()
        YbDownloadStore.update(app, key) { current ->
            current.requeueCompletedForRedownload().copy(treeUri = nextTree)
        }
        refresh(app)
        startQueue(app)
        return YbRedownloadResult.STARTED
    }

    /** 彻底删除任务：等待写协程退出后，再清理记录、断点和目标文档。 */
    suspend fun deleteTask(context: Context, key: String): YbDownloadDeleteResult =
        deleteTasks(context, setOf(key))

    /**
     * 批量彻底删除：先等待已暂停/取消但尚未收尾的写协程退出，防止服务仍在写 .part
     * 时被并发清理。文件删除是 IO 操作，调用方应在后台线程执行。
     */
    suspend fun deleteTasks(
        context: Context,
        keys: Set<String>,
    ): YbDownloadDeleteResult {
        if (keys.isEmpty()) {
            return YbDownloadDeleteResult(deletedKeys = emptySet(), skipped = 0)
        }
        val app = context.applicationContext
        val stillActive = YbDownloadService.awaitActiveJobsFinished(keys)
        val removable = YbDownloadStore.load(app).filter {
            it.key in keys &&
                it.key !in stillActive &&
                it.status != YbDownloadStatus.RUNNING &&
                it.status != YbDownloadStatus.WAITING
        }
        val removedKeys = mutableSetOf<String>()
        removable.forEach { task ->
            if (!YbDownloadStorage.deleteTaskDocument(app, task)) return@forEach
            if (task.partPath.isNotBlank()) {
                runCatching { java.io.File(task.partPath).delete() }
                YbHlsDownloader.clearCacheForPart(task.partPath)
            }
            YbDownloadedIndex.remove(app, task.docUri)
            removedKeys += task.key
        }
        if (removedKeys.isNotEmpty()) {
            YbDownloadStore.mutate(app) { tasks -> tasks.filterNot { it.key in removedKeys } }
            refresh(app)
        }
        return YbDownloadDeleteResult(
            deletedKeys = removedKeys,
            skipped = keys.size - removedKeys.size,
        )
    }

    /** 完成任务的清除（列表里移除“已完成”条目） */
    fun dismiss(context: Context, key: String) {
        dismissTasks(context, setOf(key))
    }

    /** 批量移除已完成记录但保留文件；一次落盘，避免逐条刷新列表。 */
    fun dismissTasks(context: Context, keys: Set<String>): Set<String> {
        if (keys.isEmpty()) return emptySet()
        val app = context.applicationContext
        val removed = mutableSetOf<String>()
        YbDownloadStore.mutate(app) { tasks ->
            tasks.forEach { task ->
                if (task.key in keys && task.status == YbDownloadStatus.DONE) removed.add(task.key)
            }
            tasks.filterNot { it.key in removed }
        }
        if (removed.isNotEmpty()) refresh(app)
        return removed
    }

    /** 视频库重命名下载文件后同步任务展示名与 SAF 文档地址。 */
    fun documentRenamed(
        context: Context,
        oldDocUri: String,
        newDocUri: String,
        newDisplayName: String,
    ) {
        val app = context.applicationContext
        val task = YbDownloadStore.load(app).firstOrNull { it.docUri == oldDocUri } ?: return
        YbDownloadStore.update(app, task.key) {
            it.copy(
                docUri = newDocUri,
                displayName = newDisplayName,
            )
        }
        refresh(app)
    }

    /** 视频库删除下载文件后移除对应任务，允许网络页重新建立下载。 */
    fun documentDeleted(context: Context, docUri: String) {
        if (docUri.isBlank()) return
        val app = context.applicationContext
        YbDownloadStore.mutate(app) { tasks -> tasks.filterNot { it.docUri == docUri } }
        refresh(app)
    }

    /** 仅 Wi-Fi 开关：开启且当前蜂窝网络时，运行中任务全部转为排队等待 Wi-Fi */
    fun setOnlyWifi(context: Context, value: Boolean) {
        val app = context.applicationContext
        YbDownloadSettings.setOnlyWifi(app, value)
        if (tasks.value.none { it.status == YbDownloadStatus.WAITING || it.status == YbDownloadStatus.RUNNING }) return
        if (value && !YbDownloadSettings.isUnmetered(app)) {
            send(app, YbDownloadService.ACTION_WIFI_PAUSE, null)
        } else {
            send(app, YbDownloadService.ACTION_PUMP, null)
        }
    }

    /** 控制进度/完成/失败通知；前台服务通知由 Android 强制保留。 */
    fun setNotificationsEnabled(context: Context, value: Boolean) {
        val app = context.applicationContext
        YbDownloadSettings.setNotificationsEnabled(app, value)
        if (!value) {
            val notificationManager = app.getSystemService(NotificationManager::class.java)
            YbDownloadStore.load(app).forEach { task ->
                notificationManager.cancel(YbDownloadNotify.idFor(task.key))
            }
        }
    }

    /** 并发数（1–2）：调大后立即补位调度 */
    fun setConcurrency(context: Context, value: Int) {
        val app = context.applicationContext
        YbDownloadSettings.setConcurrency(app, value)
        startIfWaiting(app)
    }

    /**
     * 更换保存目录：已完成任务保留原目录供“在文件夹中查看”；运行中任务本次
     * 仍写旧目录（协程已持有 treeUri），若失败重试则立即使用新目录。
     */
    fun setSaveDirectory(context: Context, uri: Uri) {
        val app = context.applicationContext
        YbDownloadStorage.onFolderPicked(app, uri)
        YbDownloadStore.mutate(app) { tasks ->
            tasks.map { task ->
                if (task.status == YbDownloadStatus.DONE) task
                else task.copy(treeUri = uri.toString())
            }
        }
        refresh(app)
        startIfWaiting(app)
    }

    private fun startIfWaiting(context: Context) {
        if (tasks.value.any { it.status == YbDownloadStatus.WAITING }) startQueue(context)
    }

    private fun startService(context: Context, action: String, key: String) {
        val intent = Intent(context, YbDownloadService::class.java)
            .setAction(action)
            .putExtra(YbDownloadService.EXTRA_KEY, key)
        startServiceCompat(context, intent)
    }

    private fun send(context: Context, action: String, key: String?) {
        val intent = Intent(context, YbDownloadService::class.java)
            .setAction(action)
            .putExtra(YbDownloadService.EXTRA_KEY, key)
        startServiceCompat(context, intent)
    }

    /**
     * 服务已运行时普通 startService 足够；未运行且处于后台限制时回退到
     * startForegroundService。API 24–25 没有前台服务启动 API。
     */
    private fun startServiceCompat(context: Context, intent: Intent) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            runCatching { context.startService(intent) }
                .onFailure { context.startForegroundService(intent) }
        } else {
            context.startService(intent)
        }
    }
}
