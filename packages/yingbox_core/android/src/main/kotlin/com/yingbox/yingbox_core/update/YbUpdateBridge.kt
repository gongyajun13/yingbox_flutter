package com.yingbox.yingbox_core.update

import android.app.Activity
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import com.yingbox.yingbox_core.BuildConfig
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import java.io.File
import java.security.MessageDigest

/**
 * 应用内更新的原生侧入口：
 * - 配置与版本号：与原生版同源的蒲公英代理配置（env / gradle 属性注入）
 * - 安装：包名、versionCode、签名三重校验后经 FileProvider 拉起系统安装器；
 *   Android 不允许静默升级，最终确认仍由系统安装器完成
 * APK 的检查与下载在 Dart 侧完成，这里只做平台能力。
 */
internal class YbUpdateBridge(
    private val context: Context,
    messenger: BinaryMessenger,
    private val activity: () -> Activity?,
) : MethodCallHandler {
    private val methods = MethodChannel(messenger, "yingbox_core/update")

    init {
        methods.setMethodCallHandler(this)
    }

    fun dispose() {
        methods.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "updateConfig" -> result.success(config())
            "updateDir" -> {
                val dir = File(context.filesDir, "updates").apply { mkdirs() }
                result.success(dir.absolutePath)
            }
            "canInstall" -> result.success(canInstall())
            "openUnknownSourcesSettings" -> openUnknownSourcesSettings(result)
            "openInBrowser" ->
                result.success(openInBrowser(call.argument<String>("url").orEmpty()))
            "installApk" -> installApk(call, result)
            "validateApk" -> validateApkCall(call, result)
            else -> result.notImplemented()
        }
    }

    private fun config(): Map<String, Any?> {
        val info = runCatching {
            context.packageManager.getPackageInfo(context.packageName, 0)
        }.getOrNull()
        val versionCode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info?.longVersionCode
        } else {
            @Suppress("DEPRECATION")
            info?.versionCode?.toLong()
        }
        return mapOf(
            "checkUrl" to BuildConfig.UPDATE_CHECK_URL,
            "appKey" to BuildConfig.PGYER_APP_KEY,
            "downloadPage" to BuildConfig.PGYER_DOWNLOAD_PAGE,
            "versionName" to (info?.versionName ?: ""),
            "versionCode" to versionCode,
        )
    }

    private fun canInstall(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
            context.packageManager.canRequestPackageInstalls()

    private fun openUnknownSourcesSettings(result: MethodChannel.Result) {
        val host = host() ?: return
        try {
            host.startActivity(
                Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:${context.packageName}"),
                ),
            )
            result.success(null)
        } catch (e: Exception) {
            result.error("failed", "系统没有可用的未知来源设置页面", null)
        }
    }

    private fun openInBrowser(url: String): Boolean {
        if (url.isBlank()) return false
        val host = host() ?: return false
        return try {
            host.startActivity(
                Intent(Intent.ACTION_VIEW, Uri.parse(url))
                    .addCategory(Intent.CATEGORY_BROWSABLE),
            )
            true
        } catch (e: Exception) {
            false
        }
    }

    private fun installApk(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path")
        if (path.isNullOrBlank()) {
            result.error("failed", "缺少更新包路径", null)
            return
        }
        val expectedVersionCode = (call.argument<Number>("expectedVersionCode"))?.toLong()
        val currentVersionCode = (config()["versionCode"] as? Long) ?: 0L
        // 归档解析与签名摘要有磁盘 IO，放后台线程；结果回主线程投递
        Thread {
            val outcome = runCatching {
                validateApk(File(path), expectedVersionCode, currentVersionCode)
                if (!canInstall()) {
                    throw YbUpdateException("请先允许映匣安装未知来源应用")
                }
                val apk = File(path)
                val uri = FileProvider.getUriForFile(
                    context,
                    "${context.packageName}.fileprovider",
                    apk,
                )
                val intent = Intent(Intent.ACTION_VIEW)
                    .setDataAndType(uri, "application/vnd.android.package-archive")
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                intent.clipData = ClipData.newRawUri("更新安装包", uri)
                host()?.startActivity(intent) ?: throw YbUpdateException("应用已退到后台")
            }
            mainResult(result) {
                outcome.fold(
                    onSuccess = { result.success(null) },
                    onFailure = { result.error("failed", it.message ?: "无法拉起系统安装器", null) },
                )
            }
        }.start()
    }

    private fun validateApkCall(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path") ?: return result.error("failed", "缺少更新包路径", null)
        val expectedVersionCode = (call.argument<Number>("expectedVersionCode"))?.toLong()
        val currentVersionCode = (config()["versionCode"] as? Long) ?: 0L
        Thread {
            val outcome = runCatching { validateApk(File(path), expectedVersionCode, currentVersionCode) }
            mainResult(result) {
                outcome.fold(
                    onSuccess = { result.success(null) },
                    onFailure = { result.error("failed", it.message ?: "更新包校验失败", null) },
                )
            }
        }.start()
    }

    /** 安装前核对包名、versionCode 和签名证书，避免下载链路被替换后装进别的应用 */
    private fun validateApk(apk: File, expectedVersionCode: Long?, currentVersionCode: Long) {
        if (!apk.isFile || apk.length() <= 0L) throw YbUpdateException("更新包为空或不存在，请重新下载")
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            PackageManager.GET_SIGNING_CERTIFICATES
        } else {
            @Suppress("DEPRECATION")
            PackageManager.GET_SIGNATURES
        }
        val archive = context.packageManager.getPackageArchiveInfo(apk.absolutePath, flags)
            ?: throw YbUpdateException("下载内容不是有效 APK")
        if (archive.packageName != context.packageName) {
            throw YbUpdateException("更新包应用标识不一致")
        }
        val archiveCode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            archive.longVersionCode
        } else {
            @Suppress("DEPRECATION")
            archive.versionCode.toLong()
        }
        if (archiveCode <= currentVersionCode) throw YbUpdateException("更新包版本号不高于当前版本")
        if (expectedVersionCode != null && archiveCode != expectedVersionCode) {
            throw YbUpdateException("更新包版本与服务端信息不一致")
        }
        val currentSigning = installedSigningDigests(flags)
        val updateSigning = signingDigests(archive)
        if (currentSigning.isEmpty() || updateSigning.isEmpty() ||
            currentSigning.intersect(updateSigning).isEmpty()
        ) {
            throw YbUpdateException("更新包签名与当前应用不一致")
        }
    }

    private fun installedSigningDigests(flags: Int): Set<String> = try {
        signingDigests(context.packageManager.getPackageInfo(context.packageName, flags))
    } catch (e: PackageManager.NameNotFoundException) {
        emptySet()
    }

    @Suppress("DEPRECATION")
    private fun signingDigests(info: android.content.pm.PackageInfo): Set<String> {
        val signatures = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.signingInfo?.apkContentsSigners
                ?: info.signingInfo?.signingCertificateHistory
                ?: info.signatures
        } else {
            info.signatures
        }.orEmpty()
        return signatures.mapNotNull { signature ->
            runCatching {
                MessageDigest.getInstance("SHA-256")
                    .digest(signature.toByteArray())
                    .joinToString("") { "%02x".format(it) }
            }.getOrNull()
        }.toSet()
    }

    private fun host(): Activity? = activity()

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

/** 业务性失败：message 可直接展示给用户 */
class YbUpdateException(message: String) : Exception(message)
