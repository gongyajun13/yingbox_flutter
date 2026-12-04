package com.yingbox.yingbox_core.download

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject

/**
 * 下载任务状态机。
 * - WAITING：已入队未开始；进程异常中断的任务会在下次启动时回到该状态继续下载
 * - RUNNING：下载中（含内部"缓冲让路"短暂等待，不改状态）
 * - PAUSED：已暂停（用户杀进程/系统回收后落盘恢复）
 * - CANCELLED：已取消（保留 .part 断点，可继续下载或重新下载）
 * - FAILED：失败（errorMsg 可展示；可重试，从 .part 续传）
 * - DONE：完成（文件已保存到目标目录，.part 已删除）
 */
enum class YbDownloadStatus { WAITING, RUNNING, PAUSED, CANCELLED, FAILED, DONE }

/**
 * 单个下载任务（JSON 持久化进 SharedPreferences，杀进程不丢）。
 * key 用归一化 URL（与播放缓存同源），保证同一视频不重复建任务。
 */
data class YbDownloadTask(
    val key: String,
    val url: String,
    val title: String,
    val treeUri: String,
    val displayName: String,
    val partPath: String,
    val docUri: String,
    val downloaded: Long,
    val total: Long,
    val status: YbDownloadStatus,
    val errorMsg: String,
    val updatedAt: Long,
    /** HLS 阶段标记："" = 分片下载中；"merging" = 分片就绪、本地合并中（仅 HLS 任务使用） */
    val phase: String = "",
)

/**
 * 已完成文件删除成功后，将任务恢复为一次全新的自动下载。
 * 非 DONE 状态必须原样返回，避免与取消、暂停或正在运行的任务收尾逻辑竞态。
 */
internal fun YbDownloadTask.requeueCompletedForRedownload(): YbDownloadTask =
    if (status == YbDownloadStatus.DONE) {
        copy(
            docUri = "",
            downloaded = 0,
            total = 0,
            status = YbDownloadStatus.WAITING,
            errorMsg = "",
            phase = "",
        )
    } else {
        this
    }

data class YbDownloadDeleteResult(
    val deletedKeys: Set<String>,
    val skipped: Int,
) {
    val deleted: Int get() = deletedKeys.size
}

/** 任务列表持久化：SharedPreferences + JSON 数组（load/save 加锁，杜绝并发 RMW 竞态） */
object YbDownloadStore {

    private const val PREFS = "yb_downloads"
    private const val KEY_ITEMS = "items"
    private val lock = Any()

    /**
     * 进程启动时调用一次：上次进程被杀时来不及落盘的 RUNNING 任务归位 WAITING。
     * 用户主动暂停的任务是 PAUSED，不会被自动续跑；异常中断的任务则重新排队。
     * 不能放在 load() 里做——运行中的服务每次进度落盘都会经过 load()，
     * 会把正在下载的任务偷改成 PAUSED（表现为图标错乱、暂停/续传失灵）
     */
    fun normalizeStartup(context: Context) = synchronized(lock) {
        val tasks = load(context)
        val normalized = normalizeInterruptedTasks(tasks)
        if (normalized != tasks) {
            save(context, normalized)
        }
    }

    internal fun normalizeInterruptedTasks(tasks: List<YbDownloadTask>): List<YbDownloadTask> =
        tasks.map { task ->
            if (task.status == YbDownloadStatus.RUNNING) {
                task.copy(
                    status = YbDownloadStatus.WAITING,
                    errorMsg = "",
                )
            } else {
                task
            }
        }

    /** 恢复任务时移动到队列尾部，避免暂停前的旧位置让它插队到现有排队任务之前。 */
    fun resumeAtEnd(context: Context, key: String) = synchronized(lock) {
        val tasks = load(context)
        val resumed = resumeTaskAtEnd(tasks, key, System.currentTimeMillis())
        if (resumed != tasks) save(context, resumed)
    }

    internal fun resumeTaskAtEnd(
        tasks: List<YbDownloadTask>,
        key: String,
        nowMs: Long,
    ): List<YbDownloadTask> {
        val task = tasks.firstOrNull { it.key == key } ?: return tasks
        // 恢复动作可能和网络补位调度并发到达。任务一旦启动或已经排队，
        // 后到的恢复消息不能把 RUNNING 降级成 WAITING，否则下载线程仍在跑，
        // 界面却会永久显示“排队中”。
        if (task.status == YbDownloadStatus.RUNNING ||
            task.status == YbDownloadStatus.WAITING ||
            task.status == YbDownloadStatus.DONE
        ) {
            return tasks
        }
        val resumed = task.copy(
            status = YbDownloadStatus.WAITING,
            updatedAt = nowMs,
        )
        return tasks.filterNot { it.key == key } + resumed
    }

    fun load(context: Context): List<YbDownloadTask> = synchronized(lock) {
        val raw = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getString(KEY_ITEMS, null)
        if (raw == null) {
            emptyList()
        } else {
            runCatching {
                val arr = JSONArray(raw)
                (0 until arr.length()).mapNotNull { i ->
                    val o = arr.getJSONObject(i)
                    YbDownloadTask(
                        key = o.getString("key"),
                        url = o.getString("url"),
                        title = o.getString("title"),
                        treeUri = o.optString("treeUri"),
                        displayName = o.optString("displayName"),
                        partPath = o.optString("partPath"),
                        docUri = o.optString("docUri"),
                        downloaded = o.optLong("downloaded", 0L),
                        total = o.optLong("total", 0L),
                        status = runCatching {
                            YbDownloadStatus.valueOf(o.getString("status"))
                        }.getOrDefault(YbDownloadStatus.PAUSED),
                        errorMsg = o.optString("errorMsg"),
                        updatedAt = o.optLong("updatedAt", 0L),
                        phase = o.optString("phase", ""),
                    )
                }
            }.getOrDefault(emptyList())
        }
    }

    fun mutate(context: Context, transform: (List<YbDownloadTask>) -> List<YbDownloadTask>) =
        synchronized(lock) {
            val current = load(context)
            val next = transform(current)
            if (next != current) save(context, next)
        }

    private fun save(context: Context, tasks: List<YbDownloadTask>) = synchronized(lock) {
        val arr = JSONArray()
        tasks.forEach { t ->
            arr.put(
                JSONObject()
                    .put("key", t.key)
                    .put("url", t.url)
                    .put("title", t.title)
                    .put("treeUri", t.treeUri)
                    .put("displayName", t.displayName)
                    .put("partPath", t.partPath)
                    .put("docUri", t.docUri)
                    .put("downloaded", t.downloaded)
                    .put("total", t.total)
                    .put("status", t.status.name)
                    .put("errorMsg", t.errorMsg)
                    .put("updatedAt", t.updatedAt)
                    .put("phase", t.phase),
            )
        }
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putString(KEY_ITEMS, arr.toString()).apply()
    }

    fun update(
        context: Context,
        key: String,
        transform: (YbDownloadTask) -> YbDownloadTask,
    ) = synchronized(lock) {
        // load+save 同锁可重入，整段读改写原子化
        val tasks = load(context).toMutableList()
        val idx = tasks.indexOfFirst { it.key == key }
        if (idx >= 0) {
            tasks[idx] = transform(tasks[idx]).copy(updatedAt = System.currentTimeMillis())
            save(context, tasks)
        }
    }
}
