package com.yingbox.yingbox_core.storage

import android.content.Context
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import com.yingbox.yingbox_core.download.YbDownloadStorage
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import java.io.File

/**
 * 存储占用统计与缓存清理。
 *
 * - 下载视频：SAF 授权目录（与下载功能同一份目录记忆），只统计不清理，
 *   文件管理走下载页
 * - 缩略图缓存 / 更新包缓存：应用私有缓存，可一键清理
 */
internal class YbStorageBridge(
    private val context: Context,
    messenger: BinaryMessenger,
) : MethodCallHandler {
    private val methods = MethodChannel(messenger, "yingbox_core/storage")

    init {
        methods.setMethodCallHandler(this)
    }

    fun dispose() {
        methods.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "stat" -> stat(result)
            "clearThumbs" -> clearDir(File(context.cacheDir, "yb_thumbs"), result)
            "clearUpdates" -> clearDir(File(context.filesDir, "updates"), result)
            else -> result.notImplemented()
        }
    }

    private fun stat(result: MethodChannel.Result) {
        // SAF 遍历可能几百毫秒起，放后台线程；结果回主线程投递
        Thread {
            val tree = YbDownloadStorage.savedTreeUri(context)
            val outcome = runCatching {
                mapOf(
                    "downloadsConfigured" to (tree != null),
                    "downloadsSize" to (tree?.let { treeSize(it) } ?: 0L),
                    "thumbsSize" to dirDiskSize(File(context.cacheDir, "yb_thumbs")),
                    "updatesSize" to dirDiskSize(File(context.filesDir, "updates")),
                )
            }
            mainResult(result) {
                outcome.fold(
                    onSuccess = { result.success(it) },
                    onFailure = { result.error("failed", it.message ?: "统计失败", null) },
                )
            }
        }.start()
    }

    private fun clearDir(dir: File, result: MethodChannel.Result) {
        Thread {
            val outcome = runCatching {
                val before = dirDiskSize(dir)
                dir.listFiles()?.forEach { file ->
                    if (!file.deleteRecursively()) {
                        throw IllegalStateException("部分缓存文件清理失败")
                    }
                }
                before
            }
            mainResult(result) {
                outcome.fold(
                    onSuccess = { result.success(it) },
                    onFailure = { result.error("failed", it.message ?: "清理失败", null) },
                )
            }
        }.start()
    }

    private fun dirDiskSize(dir: File): Long =
        dir.listFiles()?.sumOf { it.length() } ?: 0L

    /** SAF 授权目录总大小：递归 children，按文档 size 累加 */
    private fun treeSize(treeUri: Uri): Long {
        val rootId = DocumentsContract.getTreeDocumentId(treeUri)
        val root = DocumentsContract.buildDocumentUriUsingTree(treeUri, rootId)
        return documentTreeSize(root, depth = 0)
    }

    private fun documentTreeSize(docUri: Uri, depth: Int): Long {
        if (depth > 8) return 0L
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(
            docUri,
            DocumentsContract.getDocumentId(docUri),
        )
        var total = 0L
        try {
            context.contentResolver
                .query(
                    childrenUri,
                    arrayOf(
                        Document.COLUMN_DOCUMENT_ID,
                        Document.COLUMN_MIME_TYPE,
                        Document.COLUMN_SIZE,
                    ),
                    null,
                    null,
                    null,
                )
                ?.use { cursor ->
                    while (cursor.moveToNext()) {
                        val mime = cursor.getString(1) ?: ""
                        if (mime == Document.MIME_TYPE_DIR) {
                            val child = DocumentsContract.buildDocumentUriUsingTree(
                                docUri,
                                cursor.getString(0),
                            )
                            total += documentTreeSize(child, depth + 1)
                        } else {
                            total += cursor.getLong(2).coerceAtLeast(0L)
                        }
                    }
                }
        } catch (e: Exception) {
            // 个别目录读不动就按 0 计，不让整体失败
        }
        return total
    }

    private fun mainResult(result: MethodChannel.Result, post: () -> Unit) {
        android.os.Handler(android.os.Looper.getMainLooper()).post {
            try {
                post()
            } catch (e: Exception) {
                runCatching { result.error("failed", e.message ?: "操作失败", null) }
            }
        }
    }
}
