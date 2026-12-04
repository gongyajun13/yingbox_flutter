package com.yingbox.yingbox_core

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.IntentSender
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import com.yingbox.yingbox_core.download.YbDownloadBridge
import com.yingbox.yingbox_core.download.YbDownloadedIndex
import com.yingbox.yingbox_core.media.YbMediaStore
import com.yingbox.yingbox_core.media.YbSubtitles
import com.yingbox.yingbox_core.player.YbIjkTexturePlayer
import com.yingbox.yingbox_core.player.YbPlayerHandle
import com.yingbox.yingbox_core.player.YbTexturePlayer
import com.yingbox.yingbox_core.update.YbUpdateBridge
import com.yingbox.yingbox_core.storage.YbStorageBridge
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import io.flutter.plugin.common.PluginRegistry
import io.flutter.view.TextureRegistry

/**
 * 原生核心对 Flutter 的入口。
 *
 * 目前只有纹理播放器与本地视频选择；后续 MediaStore 扫描、下载队列、
 * 续播进度等都挂在这两条通道上（方法调用 + 事件流）。
 */
class YingboxCorePlugin :
    FlutterPlugin,
    MethodCallHandler,
    EventChannel.StreamHandler,
    ActivityAware,
    PluginRegistry.ActivityResultListener,
    PluginRegistry.RequestPermissionsResultListener {

    private lateinit var channel: MethodChannel
    private lateinit var events: EventChannel
    private var sink: EventChannel.EventSink? = null

    private var textureRegistry: TextureRegistry? = null
    private val players = mutableMapOf<Long, YbPlayerHandle>()

    private var appContext: Context? = null
    private var downloads: YbDownloadBridge? = null
    private var updates: YbUpdateBridge? = null
    private var storage: YbStorageBridge? = null

    /// 缩略图抽帧很重（单张百毫秒级），放主线程会把滚动拖到 ANR。
    /// 用带 Looper 的 HandlerThread 串行处理：EMUI 的 MediaMetadataRetriever
    /// 依赖 Looper，纯线程池里会永久卡在 setDataSource。
    private var thumbThread: HandlerThread? = null
    private var thumbHandler: Handler? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    private var activity: Activity? = null
    private var activityBinding: ActivityPluginBinding? = null
    private var pendingPickResult: Result? = null
    private var pendingPermissionResult: Result? = null
    private var pendingWriteResult: Result? = null
    private var pendingEdit: PendingEdit? = null
    private var pendingManageResult: Result? = null
    private var pendingSubtitleResult: Result? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        textureRegistry = binding.textureRegistry
        appContext = binding.applicationContext
        downloads = YbDownloadBridge(binding.applicationContext, binding.binaryMessenger) { activity }
        updates = YbUpdateBridge(binding.applicationContext, binding.binaryMessenger) { activity }
        storage = YbStorageBridge(binding.applicationContext, binding.binaryMessenger)
        if (thumbThread == null) {
            thumbThread = HandlerThread("yb-thumb").also { it.start() }
            thumbHandler = Handler(thumbThread!!.looper)
        }
        channel = MethodChannel(binding.binaryMessenger, PLAYER_CHANNEL)
        channel.setMethodCallHandler(this)
        events = EventChannel(binding.binaryMessenger, EVENT_CHANNEL)
        events.setStreamHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        downloads?.dispose()
        downloads = null
        updates?.dispose()
        updates = null
        storage?.dispose()
        storage = null
        channel.setMethodCallHandler(null)
        events.setStreamHandler(null)
        sink = null
        players.values.forEach { it.release() }
        players.clear()
        textureRegistry = null
        thumbThread?.quitSafely()
        thumbThread = null
        thumbHandler = null
    }

    override fun onMethodCall(call: MethodCall, result: Result) {
        when (call.method) {
            "createPlayer" -> {
                android.util.Log.d("YbMediaStore", "createPlayer ${call.argument<String>("engine")}")
                createPlayer(call, result)
            }
            "disposePlayer" -> {
                android.util.Log.d("YbMediaStore", "disposePlayer ${call.longArg("playerId")}")
                playerOf(call)?.release()
                players.remove(call.longArg("playerId"))
                result.success(null)
            }
            "open" -> {
                android.util.Log.d("YbMediaStore", "open ${call.stringArg("uri")}")
                val uri = call.stringArg("uri")
                val player = playerOf(call)
                if (uri.isNullOrBlank() || player == null) {
                    result.error("bad_args", "缺少播放器或地址", null)
                } else {
                    if (player is YbTexturePlayer) player.open(uri, call.stringArg("title"))
                    else player.open(uri)
                    result.success(null)
                }
            }
            "play" -> {
                playerOf(call)?.play()
                result.success(null)
            }
            "pause" -> {
                playerOf(call)?.pause()
                result.success(null)
            }
            "seekTo" -> {
                playerOf(call)?.seekTo(call.longArg("positionMs") ?: 0L)
                result.success(null)
            }
            "setSpeed" -> {
                playerOf(call)?.setSpeed((call.argument<Double>("speed") ?: 1.0).toFloat())
                result.success(null)
            }
            "selectSubtitleTrack" -> {
                val player = playerOf(call) as? YbTexturePlayer
                result.success(player?.selectSubtitleTrack(call.stringArg("trackId")) ?: false)
            }
            "setMediaControls" -> {
                val player = playerOf(call) as? YbTexturePlayer
                result.success(player?.setMediaControls(
                    call.argument<Boolean>("enabled") == true,
                    call.argument<Boolean>("previous") == true,
                    call.argument<Boolean>("next") == true,
                ) ?: false)
            }
            "listAudioTracks" -> {
                val player = playerOf(call)
                if (player == null) {
                    result.error("bad_args", "播放器不存在", null)
                } else {
                    result.success(player.audioTracks())
                }
            }
            "selectAudioTrack" -> {
                val player = playerOf(call)
                if (player == null) {
                    result.error("bad_args", "播放器不存在", null)
                } else {
                    val index = call.argument<Number>("index")?.toInt() ?: -1
                    result.success(player.selectAudioTrack(index))
                }
            }
            "pickVideo" -> pickVideo(result)
            "listVideos" -> {
                val host = appContext
                if (host == null) {
                    result.error("no_context", "缺少应用上下文", null)
                } else {
                    val limit = (call.argument<Number>("limit")?.toInt() ?: 800).coerceAtLeast(0)
                    val includeDeviceLibrary = hasMediaPermission()
                    mediaWork(result) { YbMediaStore.listVideos(host, limit, includeDeviceLibrary) }
                }
            }
            "loadThumbnail" -> {
                val host = appContext
                val id = call.stringArg("id")
                val size = (call.argument<Number>("size")?.toInt() ?: 480)
                if (host == null || id == null) {
                    result.error("bad_args", "缺少 Context 或视频 id", null)
                } else {
                    val worker = thumbHandler
                    val job = Runnable {
                        val path = try {
                            YbMediaStore.thumbnail(host, id, size)
                        } catch (e: Throwable) {
                            android.util.Log.w("YbMediaStore", "thumb error id=$id", e)
                            null
                        }
                        mainHandler.post {
                            try {
                                result.success(path)
                            } catch (_: Throwable) {
                                // 引擎已销毁时结果无处投递，忽略
                            }
                        }
                    }
                    if (worker != null) worker.post(job) else job.run()
                }
            }
            "checkMediaPermission" -> result.success(hasMediaPermission())
            "requestMediaPermission" -> requestMediaPermission(result)
            "renameVideo" -> startEdit(call, result, KIND_RENAME)
            "deleteVideo" -> startEdit(call, result, KIND_DELETE)
            "pickManageFolder" -> pickManageFolder(result)
            "listManageFolders" -> {
                val host = activity
                if (host == null) {
                    result.error("no_activity", "缺少 Activity", null)
                } else {
                    result.success(YbMediaStore.manageFolders(host))
                }
            }
            "removeManageFolder" -> {
                val host = activity
                val uri = call.stringArg("uri")
                if (host == null || uri.isNullOrBlank()) {
                    result.error("bad_args", "缺少目录", null)
                } else {
                    YbMediaStore.releaseTree(host, uri)
                    result.success(true)
                }
            }
            "listSubtitles" -> {
                val host = activity
                val videoUri = call.stringArg("uri")
                if (host == null || videoUri.isNullOrBlank()) {
                    result.error("bad_args", "缺少视频地址", null)
                } else {
                    result.success(
                        YbSubtitles.findFor(host, Uri.parse(videoUri)).map {
                            mapOf(
                                "uri" to it.uri,
                                "name" to it.name,
                                "label" to it.label,
                            )
                        }
                    )
                }
            }
            "pickSubtitle" -> pickSubtitle(result)
            "readSubtitle" -> {
                val host = activity
                val subUri = call.stringArg("uri")
                if (host == null || subUri.isNullOrBlank()) {
                    result.error("bad_args", "缺少字幕地址", null)
                } else {
                    // 字幕可能几 MB，读盘与解码放到后台线程
                    Thread {
                        val decoded = runCatching {
                            YbSubtitles.read(host, Uri.parse(subUri), call.stringArg("name"))
                        }.getOrNull()
                        mainHandler.post {
                            if (decoded == null) {
                                result.error("failed", "字幕文件读取失败", null)
                            } else {
                                result.success(decoded)
                            }
                        }
                    }.start()
                }
            }
            "deletePath" -> {
                val host = activity
                if (host == null) {
                    result.error("no_activity", "缺少 Activity", null)
                } else {
                    result.success(YbMediaStore.deletePath(host, call.stringArg("path")))
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun createPlayer(call: MethodCall, result: Result) {
        val registry = textureRegistry
        val host = activity
        if (registry == null || host == null) {
            result.error("not_ready", "引擎或 Activity 未就绪", null)
            return
        }
        val emit: (Map<String, Any?>) -> Unit = { event -> sink?.success(event) }
        val player = if (call.stringArg("engine") == "ijk") {
            YbIjkTexturePlayer(host.applicationContext, registry, emit)
        } else {
            YbTexturePlayer(host.applicationContext, registry, emit)
        }
        players[player.id] = player
        result.success(
            mapOf(
                "playerId" to player.id,
                "textureId" to player.id,
                "engine" to (call.stringArg("engine") ?: "exo"),
            )
        )
    }

    private fun mediaPermission(): String =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Manifest.permission.READ_MEDIA_VIDEO
        } else {
            Manifest.permission.READ_EXTERNAL_STORAGE
        }

    private fun hasMediaPermission(): Boolean {
        val host = activity ?: return false
        return host.checkSelfPermission(mediaPermission()) == PackageManager.PERMISSION_GRANTED
    }

    private fun requestMediaPermission(result: Result) {
        val host = activity
        if (host == null) {
            result.error("no_activity", "缺少 Activity", null)
            return
        }
        if (hasMediaPermission()) {
            result.success(true)
            return
        }
        if (pendingPermissionResult != null) {
            result.error("busy", "权限请求已在等待结果", null)
            return
        }
        pendingPermissionResult = result
        host.requestPermissions(arrayOf(mediaPermission()), REQUEST_MEDIA_PERMISSION)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        when (requestCode) {
            REQUEST_MEDIA_PERMISSION -> {
                val result = pendingPermissionResult ?: return true
                pendingPermissionResult = null
                result.success(grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED)
                return true
            }
            REQUEST_WRITE_STORAGE -> {
                val result = pendingWriteResult
                if (result != null) {
                    pendingWriteResult = null
                    result.success(grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED)
                    return true
                }
                val edit = pendingEdit ?: return true
                pendingEdit = null
                val granted = grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED
                if (!granted) {
                    edit.result.error("permission_denied", "未获得存储写入权限", null)
                    return true
                }
                val host = activity
                if (host == null) {
                    edit.result.error("detached", "Activity 已分离", null)
                } else {
                    runEdit(host, edit.kind, edit.id, edit.name, edit.result)
                }
                return true
            }
            else -> return false
        }
    }

    // ---------- 文件管理：重命名 / 删除 ----------

    private data class PendingEdit(
        val kind: String,
        val id: Long,
        val name: String?,
        val result: Result,
    )

    private fun mediaWork(result: Result, work: () -> Any?) {
        val worker = thumbHandler
        if (worker == null) {
            result.error("no_context", "媒体库尚未初始化", null)
            return
        }
        worker.post {
            val outcome = runCatching(work)
            mainHandler.post {
                outcome.fold(result::success) {
                    result.error("failed", it.localizedMessage ?: "媒体库操作失败", null)
                }
            }
        }
    }

    private fun startEdit(call: MethodCall, result: Result, kind: String) {
        val host = activity
        if (host == null) {
            result.error("no_activity", "缺少 Activity", null)
            return
        }
        val rawId = call.stringArg("id").orEmpty()
        val name = if (kind == KIND_RENAME) call.stringArg("name")?.trim() else null
        if (kind == KIND_RENAME && name.isNullOrEmpty()) {
            result.error("bad_args", "文件名不能为空", null)
            return
        }
        if (YbDownloadedIndex.isVideoId(rawId)) {
            mediaWork(result) { YbDownloadedIndex.edit(host.applicationContext, rawId, name) }
            return
        }
        val id = rawId.toLongOrNull()
        if (id == null) {
            result.error("bad_args", "缺少视频 id", null)
            return
        }
        if (pendingEdit != null || pendingWriteResult != null) {
            result.error("busy", "另一个文件操作还在进行", null)
            return
        }
        // Android 10 及以下删文件要用旧版写权限（10 走 legacy 存储模型），先补齐再继续
        if (Build.VERSION.SDK_INT <= Build.VERSION_CODES.Q && !hasWritePermission()) {
            pendingEdit = PendingEdit(kind, id, name, result)
            host.requestPermissions(
                arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE),
                REQUEST_WRITE_STORAGE,
            )
            return
        }
        runEdit(host, kind, id, name, result)
    }

    private fun runEdit(
        host: Activity,
        kind: String,
        id: Long,
        name: String?,
        result: Result,
        allowConsent: Boolean = true,
    ) {
        val outcome = if (kind == KIND_RENAME) {
            YbMediaStore.rename(host, id, name.orEmpty())
        } else {
            YbMediaStore.delete(host, id)
        }
        when {
            outcome.ok -> {
                if (kind == KIND_RENAME) {
                    result.success(mapOf("name" to (outcome.finalName ?: name)))
                } else {
                    result.success(
                        mapOf(
                            "fileLeft" to outcome.fileLeft,
                            "needSaf" to outcome.needSaf,
                            "path" to outcome.path,
                            "indexGone" to true,
                        )
                    )
                }
            }
            // 系统给了可恢复的安全异常：优先用它自己的弹窗
            outcome.consent != null && allowConsent -> {
                askConsent(host, PendingEdit(kind, id, name, result), outcome.consent)
            }
            // SAF 可兜底：把「索引是否已删 / 残留路径」交给 Dart 引导授权
            outcome.needSaf && outcome.path != null -> {
                result.success(
                    mapOf(
                        "fileLeft" to true,
                        "needSaf" to true,
                        "path" to outcome.path,
                        "indexGone" to false,
                    )
                )
            }
            allowConsent -> {
                // 30+ 兜底：批量写授权 / 删除确认
                val fallback = if (kind == KIND_RENAME) {
                    YbMediaStore.writeConsent(host, id)
                } else {
                    YbMediaStore.deleteConsent(host, id)
                }
                if (fallback != null) {
                    askConsent(host, PendingEdit(kind, id, name, result), fallback)
                } else {
                    result.error("permission_denied", "系统不允许修改该文件", null)
                }
            }
            else -> result.error("permission_denied", "授权后仍无法完成操作", null)
        }
    }

    private fun askConsent(host: Activity, edit: PendingEdit, sender: IntentSender) {
        pendingEdit = edit
        try {
            host.startIntentSenderForResult(sender, REQUEST_EDIT_CONSENT, null, 0, 0, 0)
        } catch (e: Exception) {
            pendingEdit = null
            edit.result.error("failed", e.message ?: "无法打开系统授权", null)
        }
    }

    private fun pickManageFolder(result: Result) {
        val host = activity
        if (host == null) {
            result.error("no_activity", "缺少 Activity", null)
            return
        }
        if (pendingManageResult != null) {
            result.error("busy", "选择器已在打开中", null)
            return
        }
        pendingManageResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
            )
        }
        try {
            host.startActivityForResult(intent, REQUEST_PICK_FOLDER)
        } catch (e: Exception) {
            pendingManageResult = null
            result.error("failed", e.message ?: "无法打开文件夹选择器", null)
        }
    }

    private fun hasWritePermission(): Boolean =
        activity?.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) ==
            PackageManager.PERMISSION_GRANTED

    private fun playerOf(call: MethodCall): YbPlayerHandle? =
        call.longArg("playerId")?.let(players::get)

    private fun pickSubtitle(result: Result) {
        val host = activity
        if (host == null) {
            result.error("no_activity", "缺少 Activity", null)
            return
        }
        if (pendingSubtitleResult != null) {
            result.error("busy", "选择器已在打开中", null)
            return
        }
        pendingSubtitleResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            // 各家文件管理对 .srt 的 mime 报得不一致，直接放开类型
            type = "*/*"
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
            )
        }
        try {
            host.startActivityForResult(intent, REQUEST_PICK_SUBTITLE)
        } catch (e: Exception) {
            pendingSubtitleResult = null
            result.error("failed", e.message ?: "无法打开文件选择器", null)
        }
    }

    private fun pickVideo(result: Result) {
        val target = activity
        if (target == null) {
            result.error("no_activity", "缺少 Activity", null)
            return
        }
        if (pendingPickResult != null) {
            result.error("busy", "选择器已在打开中", null)
            return
        }
        pendingPickResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "video/*"
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        target.startActivityForResult(intent, REQUEST_PICK_VIDEO)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        when (requestCode) {
            REQUEST_PICK_VIDEO -> {
                val result = pendingPickResult ?: return true
                pendingPickResult = null
                val uri = if (resultCode == Activity.RESULT_OK) data?.data?.toString() else null
                result.success(uri)
                return true
            }
            REQUEST_PICK_FOLDER -> {
                val result = pendingManageResult ?: return true
                pendingManageResult = null
                val host = activity
                val tree = if (resultCode == Activity.RESULT_OK) data?.data else null
                if (host == null || tree == null) {
                    result.success(null)
                    return true
                }
                val taken = runCatching {
                    host.contentResolver.takePersistableUriPermission(
                        tree,
                        Intent.FLAG_GRANT_READ_URI_PERMISSION or
                            Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
                    )
                }.isSuccess
                if (!taken) {
                    result.error("failed", "未能保存目录授权", null)
                } else {
                    result.success(YbMediaStore.describeTree(tree))
                }
                return true
            }
            REQUEST_PICK_SUBTITLE -> {
                val result = pendingSubtitleResult ?: return true
                pendingSubtitleResult = null
                val host = activity
                val picked = if (resultCode == Activity.RESULT_OK) data?.data else null
                if (host == null || picked == null) {
                    result.success(null)
                    return true
                }
                runCatching {
                    host.contentResolver.takePersistableUriPermission(
                        picked,
                        Intent.FLAG_GRANT_READ_URI_PERMISSION,
                    )
                }
                val name = displayName(host, picked) ?: "字幕"
                result.success(
                    mapOf(
                        "uri" to picked.toString(),
                        "name" to name,
                        "label" to "手动：$name",
                    )
                )
                return true
            }
            REQUEST_EDIT_CONSENT -> {
                val edit = pendingEdit ?: return true
                pendingEdit = null
                if (resultCode != Activity.RESULT_OK) {
                    edit.result.error("cancelled", "已取消授权", null)
                    return true
                }
                val host = activity
                if (host == null) {
                    edit.result.error("detached", "Activity 已分离", null)
                } else {
                    // 授权已拿到，这次不要再弹第二次
                    runEdit(host, edit.kind, edit.id, edit.name, edit.result, allowConsent = false)
                }
                return true
            }
            else -> return false
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        activityBinding = binding
        binding.addActivityResultListener(this)
        binding.addRequestPermissionsResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() = detachActivity()

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        onAttachedToActivity(binding)
    }

    override fun onDetachedFromActivity() = detachActivity()

    private fun detachActivity() {
        activityBinding?.removeActivityResultListener(this)
        activityBinding?.removeRequestPermissionsResultListener(this)
        activityBinding = null
        activity = null
        pendingPickResult?.error("detached", "Activity 已分离", null)
        pendingPickResult = null
        pendingPermissionResult?.error("detached", "Activity 已分离", null)
        pendingPermissionResult = null
        pendingWriteResult?.error("detached", "Activity 已分离", null)
        pendingWriteResult = null
        pendingEdit?.result?.error("detached", "Activity 已分离", null)
        pendingEdit = null
        pendingManageResult?.error("detached", "Activity 已分离", null)
        pendingManageResult = null
        pendingSubtitleResult?.error("detached", "Activity 已分离", null)
        pendingSubtitleResult = null
    }

    /** SAF 选中的文件未必带 DISPLAY_NAME，取不到就退化成默认名 */
    private fun displayName(host: Activity, uri: Uri): String? = runCatching {
        host.contentResolver.query(uri, null, null, null, null)?.use { cursor ->
            val index = cursor.getColumnIndex(android.provider.OpenableColumns.DISPLAY_NAME)
            if (index >= 0 && cursor.moveToFirst()) cursor.getString(index) else null
        }
    }.getOrNull()

    private fun MethodCall.longArg(name: String): Long? = (argument<Number>(name))?.toLong()

    private fun MethodCall.stringArg(name: String): String? = argument<String>(name)

    private companion object {
        const val PLAYER_CHANNEL = "yingbox_core/player"
        const val EVENT_CHANNEL = "yingbox_core/player_events"
        const val REQUEST_PICK_VIDEO = 0x7B01
        const val REQUEST_MEDIA_PERMISSION = 0x7B02
        const val REQUEST_WRITE_STORAGE = 0x7B03
        const val REQUEST_EDIT_CONSENT = 0x7B04
        const val REQUEST_PICK_FOLDER = 0x7B05
        const val REQUEST_PICK_SUBTITLE = 0x7B06
        const val KIND_RENAME = "rename"
        const val KIND_DELETE = "delete"
    }
}
