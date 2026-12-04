package com.yingbox.yingbox_core.download

import android.Manifest
import android.app.Activity
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

internal class YbDownloadBridge(
    private val context: Context,
    messenger: BinaryMessenger,
    private val activity: () -> Activity?,
) : EventChannel.StreamHandler, MethodChannel.MethodCallHandler {
    private val methods = MethodChannel(messenger, "yingbox_core/downloads")
    private val events = EventChannel(messenger, "yingbox_core/download_events")
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var subscription: Job? = null
    private val commands = Mutex()
    private val directory = MutableStateFlow<String?>(null)
    private val notificationsAllowed = MutableStateFlow(false)
    private val prefs = context.getSharedPreferences(YbDownloadStorage.PREFS, Context.MODE_PRIVATE)
    private val directoryChanged = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key == YbDownloadStorage.KEY_TREE) scope.launch { refreshDirectory() }
    }

    init {
        methods.setMethodCallHandler(this)
        events.setStreamHandler(this)
        prefs.registerOnSharedPreferenceChangeListener(directoryChanged)
    }

    fun dispose() {
        prefs.unregisterOnSharedPreferenceChangeListener(directoryChanged)
        scope.cancel()
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
    }

    private fun savedDirectory(): Uri? = YbDownloadStorage.savedTreeUri(context)?.takeIf {
        hasWriteGrant(it)
    }

    private fun hasWriteGrant(uri: Uri): Boolean =
        context.contentResolver.persistedUriPermissions.any {
            it.uri == uri && it.isReadPermission && it.isWritePermission
        }

    private suspend fun refreshDirectory() {
        val target = savedDirectory()
        val label = withContext(Dispatchers.IO) {
            target?.let { YbDownloadStorage.targetDisplayName(context, it) }
        }
        if (target == savedDirectory()) directory.value = label
    }

    override fun onListen(arguments: Any?, sink: EventChannel.EventSink) {
        YbDownloadSettings.init(context)
        YbDownloadManager.refresh(context)
        subscription?.cancel()
        subscription = scope.launch {
            refreshDirectory()
            refreshNotificationState()
            combine(
                YbDownloadManager.tasks,
                YbDownloadManager.speeds,
                YbDownloadSettings.onlyWifi,
                YbDownloadSettings.notificationsEnabled,
                YbDownloadSettings.concurrency,
            ) { tasks, speeds, wifi, notify, concurrency ->
                mapOf(
                    "tasks" to tasks.map { it.snapshot(speeds[it.key] ?: 0L) },
                    "onlyWifi" to wifi,
                    "notifications" to notify,
                    "concurrency" to concurrency,
                )
            }.combine(directory) { snapshot, folder -> snapshot + ("directory" to folder) }
                .combine(notificationsAllowed) { snapshot, allowed ->
                    snapshot + ("notificationsAllowed" to allowed)
                }
                .collect { sink.success(it) }
        }
    }

    override fun onCancel(arguments: Any?) {
        subscription?.cancel()
        subscription = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val key = call.argument<String>("id").orEmpty()
        scope.launch {
            commands.withLock { execute(call, key, result) }
        }
    }

    private suspend fun execute(call: MethodCall, key: String, result: MethodChannel.Result) {
        try {
            initializeQueue()
            when (call.method) {
                "startQueue" -> {
                    refreshDirectory()
                    refreshNotificationState()
                    if (YbDownloadManager.tasks.value.any { it.status == YbDownloadStatus.WAITING }) {
                        YbDownloadManager.startQueue(context)
                    }
                }
                "setDirectory" -> {
                    val raw = call.argument<String>("uri")
                        ?: throw YbDownloadException("请先选择下载文件夹")
                    val uri = Uri.parse(raw)
                    if (!hasWriteGrant(uri)) throw YbDownloadException("下载目录没有读写授权")
                    YbDownloadManager.setSaveDirectory(context, uri)
                    refreshDirectory()
                }
                "enqueue" -> {
                    val url = YbNetworkUrl.normalize(call.argument<String>("url").orEmpty())
                        ?: throw YbDownloadException("请输入有效的 HTTPS 视频链接")
                    if (YbNetworkUrl.isDash(url)) {
                        throw YbDownloadException("暂不支持 DASH 下载，请使用直链或 HLS")
                    }
                    val dir = savedDirectory()
                    val title = call.argument<String>("title").orEmpty().trim().ifBlank {
                        Uri.parse(url).lastPathSegment?.substringBeforeLast('.')?.ifBlank { null }
                            ?: "视频"
                    }
                    val queued = withContext(Dispatchers.IO) {
                        YbDownloadManager.enqueue(context, url, title, dir)
                    }
                    if (queued?.alreadyExists == false) requestNotificationsOnce()
                    result.success(queued?.let {
                        mapOf("taskId" to it.taskId, "alreadyExists" to it.alreadyExists)
                    })
                    return
                }
                "pause" -> YbDownloadManager.pause(context, key)
                "resume" -> {
                    if (savedDirectory() == null) {
                        throw YbDownloadException("请重新选择下载目录后继续")
                    }
                    YbDownloadManager.resume(context, key)
                }
                "cancel" -> YbDownloadManager.cancel(context, key)
                "move" -> YbDownloadManager.move(
                    context, key, if (call.argument<Int>("offset") == -1) -1 else 1,
                )
                "dismiss" -> YbDownloadManager.dismiss(context, key)
                "delete" -> {
                    val deleted = withContext(Dispatchers.IO) {
                        YbDownloadManager.deleteTask(context, key).deleted
                    }
                    if (deleted == 0) throw YbDownloadException("任务或文件无法删除，请稍后重试")
                }
                "dismissMany", "deleteMany" -> {
                    val keys = call.argument<List<String>>("ids").orEmpty().toSet()
                    val handled = withContext(Dispatchers.IO) {
                        if (call.method == "dismissMany") {
                            YbDownloadManager.dismissTasks(context, keys)
                        } else {
                            YbDownloadManager.deleteTasks(context, keys).deletedKeys
                        }
                    }
                    result.success(handled.toList())
                    return
                }
                "restart" -> {
                    if (savedDirectory() == null) {
                        throw YbDownloadException("请重新选择下载目录后继续")
                    }
                    val status = withContext(Dispatchers.IO) {
                        YbDownloadManager.redownload(context, key)
                    }
                    if (status != YbRedownloadResult.STARTED) {
                        throw YbDownloadException("未能重新下载，请确认旧文件仍可管理")
                    }
                }
                "setWifi" -> YbDownloadManager.setOnlyWifi(context, call.argument<Boolean>("value") == true)
                "setConcurrency" -> YbDownloadManager.setConcurrency(context, call.argument<Int>("value") ?: 1)
                "setNotifications" -> {
                    val enabled = call.argument<Boolean>("value") == true
                    YbDownloadManager.setNotificationsEnabled(context, enabled)
                    if (enabled) requestNotificationsOnce()
                }
                "requestNotifications" -> requestNotifications()
                else -> {
                    result.notImplemented()
                    return
                }
            }
            result.success(null)
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: Exception) {
            result.error("download", e.localizedMessage ?: "下载操作失败", null)
        }
    }

    private fun initializeQueue() {
        if (initialized) return
        YbDownloadStore.normalizeStartup(context)
        YbDownloadManager.refresh(context)
        initialized = true
    }

    private fun requestNotificationsOnce() {
        if (Build.VERSION.SDK_INT < 33 || !YbDownloadSettings.notificationsEnabled.value ||
            activity() == null
        ) return
        if (!prefs.getBoolean("notification_prompted", false)) {
            requestNotifications()
        }
    }

    private fun refreshNotificationState() {
        val manager = context.getSystemService(NotificationManager::class.java)
        val channel = if (Build.VERSION.SDK_INT >= 26) {
            manager.getNotificationChannel(YbDownloadNotify.STATUS_CHANNEL_ID)
        } else null
        notificationsAllowed.value = manager.areNotificationsEnabled() &&
            channel?.importance != NotificationManager.IMPORTANCE_NONE
    }

    private fun requestNotifications() {
        val host = activity() ?: return
        refreshNotificationState()
        if (notificationsAllowed.value) return
        if (Build.VERSION.SDK_INT >= 33 &&
            host.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
            (!prefs.getBoolean("notification_prompted", false) ||
                host.shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS))
        ) {
            prefs.edit().putBoolean("notification_prompted", true).apply()
            host.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 0x7D01)
        } else if (Build.VERSION.SDK_INT >= 26) {
            host.startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, host.packageName))
        } else {
            host.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                .setData(Uri.fromParts("package", host.packageName, null)))
        }
    }

    private fun YbDownloadTask.snapshot(speed: Long): Map<String, Any> = mapOf(
        "id" to key,
        "title" to title,
        "displayName" to displayName,
        "uri" to docUri,
        "downloaded" to downloaded,
        "total" to total,
        "status" to status.name,
        "error" to errorMsg,
        "phase" to phase,
        "speed" to speed,
    )

    private companion object {
        var initialized = false
    }
}
