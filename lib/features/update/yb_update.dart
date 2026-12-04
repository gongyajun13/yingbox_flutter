import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

/// 应用内更新：与原生版同一套蒲公英代理协议。
///
/// 检查与下载在 Dart 完成；签名/版本校验与安装由原生侧（YbUpdateBridge）完成。
/// 配置来自与原生版同源的环境变量（PGYER_UPDATE_CHECK_URL 等），不进仓库。
class YbUpdateException implements Exception {
  YbUpdateException(this.message);

  final String message;

  @override
  String toString() => message;
}

class YbUpdateConfig {
  const YbUpdateConfig({
    required this.checkUrl,
    required this.appKey,
    required this.downloadPage,
    required this.versionName,
    required this.versionCode,
  });

  factory YbUpdateConfig.fromMap(Map<Object?, Object?> map) => YbUpdateConfig(
        checkUrl: (map['checkUrl'] as String?) ?? '',
        appKey: (map['appKey'] as String?) ?? '',
        downloadPage: (map['downloadPage'] as String?) ?? '',
        versionName: (map['versionName'] as String?) ?? '',
        versionCode: (map['versionCode'] as num?)?.toInt() ?? 0,
      );

  final String checkUrl;
  final String appKey;
  final String downloadPage;
  final String versionName;
  final int versionCode;

  bool get isConfigured =>
      checkUrl.toLowerCase().startsWith('https://') && appKey.trim().isNotEmpty;

  /// 公开下载页只放行 pgyer.com 域名的 https 地址，用于兜底浏览器下载。
  String? get safeDownloadPage {
    final uri = Uri.tryParse(downloadPage.trim());
    if (uri == null) return null;
    final host = uri.host.toLowerCase();
    if (uri.scheme != 'https' || (host != 'pgyer.com' && host != 'www.pgyer.com')) {
      return null;
    }
    return uri.toString();
  }
}

class YbUpdateInfo {
  const YbUpdateInfo({
    required this.versionName,
    required this.versionCode,
    required this.forceUpdate,
    required this.description,
    required this.installUrl,
    required this.apkUrl,
    required this.fileSize,
  });

  final String versionName;
  final int? versionCode;
  final bool forceUpdate;
  final String description;
  final String installUrl;
  final String? apkUrl;
  final int? fileSize;
}

sealed class YbUpdateResult {
  const YbUpdateResult();
}

class YbUpdateAvailable extends YbUpdateResult {
  const YbUpdateAvailable(this.info);

  final YbUpdateInfo info;
}

class YbUpdateUpToDate extends YbUpdateResult {
  const YbUpdateUpToDate(this.latestVersionName);

  final String latestVersionName;
}

class YbUpdateFailed extends YbUpdateResult {
  const YbUpdateFailed(this.message, {this.fallbackToDownloadPage = false});

  final String message;
  final bool fallbackToDownloadPage;
}

class YbUpdateNotConfigured extends YbUpdateResult {
  const YbUpdateNotConfigured();
}

class YbUpdate {
  static const MethodChannel _channel = MethodChannel('yingbox_core/update');

  static const int _maxApkBytes = 200 * 1024 * 1024;
  static const Duration _checkTimeout = Duration(seconds: 8);

  http.Client? _downloadClient;
  bool _cancelRequested = false;

  Future<YbUpdateConfig> config() async {
    final map = await _channel.invokeMethod<Object?>('updateConfig');
    return YbUpdateConfig.fromMap(
      (map as Map<Object?, Object?>?) ?? const <Object?, Object?>{},
    );
  }

  Future<String> updateDir() async =>
      await _channel.invokeMethod<String>('updateDir') ?? '';

  Future<bool> canInstall() async =>
      await _channel.invokeMethod<bool>('canInstall') ?? false;

  Future<void> openUnknownSourcesSettings() =>
      _channel.invokeMethod<void>('openUnknownSourcesSettings');

  Future<bool> openInBrowser(String url) async =>
      await _channel.invokeMethod<bool>('openInBrowser', {'url': url}) ?? false;

  /// 下载完成后调用：核对包名、versionCode 与签名，失败时抛 [YbUpdateException]。
  Future<void> validateApk(String path, int? expectedVersionCode) async {
    try {
      await _channel.invokeMethod<void>('validateApk', {
        'path': path,
        'expectedVersionCode': expectedVersionCode,
      });
    } on PlatformException catch (e) {
      throw YbUpdateException(e.message ?? '更新包校验失败');
    }
  }

  /// 校验通过后拉起系统安装器。
  Future<void> installApk(String path, int? expectedVersionCode) async {
    try {
      await _channel.invokeMethod<void>('installApk', {
        'path': path,
        'expectedVersionCode': expectedVersionCode,
      });
    } on PlatformException catch (e) {
      throw YbUpdateException(e.message ?? '无法拉起系统安装器');
    }
  }

  void cancelDownload() {
    _cancelRequested = true;
    _downloadClient?.close();
  }

  Future<YbUpdateResult> check(YbUpdateConfig cfg) async {
    if (!cfg.isConfigured) return const YbUpdateNotConfigured();
    try {
      final response = await http
          .post(
            Uri.parse(cfg.checkUrl),
            headers: const {
              'Accept': 'application/json',
              'Content-Type': 'application/json; charset=utf-8',
            },
            body: jsonEncode({
              'appKey': cfg.appKey,
              'buildVersion': cfg.versionCode.toString(),
              'versionName': cfg.versionName,
            }),
          )
          .timeout(_checkTimeout);
      if (response.statusCode < 200 || response.statusCode > 299) {
        throw YbUpdateException('更新服务返回 HTTP ${response.statusCode}');
      }
      return _parse(response.body, cfg);
    } on YbUpdateException {
      return const YbUpdateFailed('检查更新失败，请稍后重试');
    } on TimeoutException {
      return const YbUpdateFailed('连接更新服务超时，请稍后重试',
          fallbackToDownloadPage: true);
    } on SocketException {
      return const YbUpdateFailed('网络连接失败，请稍后重试', fallbackToDownloadPage: true);
    } catch (_) {
      return const YbUpdateFailed('检查更新失败，请稍后重试');
    }
  }

  /// 与原生 YbUpdateClient.parse 同一套字段与安全校验。
  YbUpdateResult _parse(String body, YbUpdateConfig cfg) {
    final Map<String, Object?> root;
    try {
      root = (jsonDecode(body) as Map).cast<String, Object?>();
    } catch (_) {
      return const YbUpdateFailed('检查更新失败，请稍后重试');
    }
    final code = (root['code'] as num?)?.toInt() ?? 0;
    if (code != 0) {
      final message = (root['message'] as String?)?.trim() ?? '';
      return YbUpdateFailed(
        message.isNotEmpty ? message : '检查更新失败（code=$code）',
      );
    }
    final data = (root['data'] as Map?)?.cast<String, Object?>() ?? root;
    final latestVersionName = (data['buildVersion'] as String?)?.trim() ?? '';
    final latestVersionCode =
        int.tryParse(((data['buildVersionNo'] as String?) ?? '').trim());
    final serverHasNewVersion = data['buildHaveNewVersion'] == true;
    final hasNewVersion = latestVersionCode != null
        ? latestVersionCode > cfg.versionCode
        : serverHasNewVersion;
    if (!hasNewVersion) {
      return YbUpdateUpToDate(
        latestVersionName.isNotEmpty ? latestVersionName : cfg.versionName,
      );
    }

    final shortcut = (data['buildShortcutUrl'] as String?)?.trim() ?? '';
    var publicUrl = ((data['publicURL'] as String?)?.trim() ?? '')
        .ifEmpty(((data['appURl'] as String?)?.trim() ?? ''))
        .ifEmpty(
          RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(shortcut)
              ? 'https://www.pgyer.com/$shortcut'
              : '',
        );
    if (!publicUrl.toLowerCase().startsWith('https://')) publicUrl = '';
    var apkUrl = (data['apkURL'] as String?)?.trim() ?? '';
    if (!apkUrl.toLowerCase().startsWith('https://')) apkUrl = '';
    var safeDownloadUrl = (data['downloadURL'] as String?)?.trim() ?? '';
    final downloadUri = Uri.tryParse(safeDownloadUrl);
    final hasApiKeyInQuery =
        downloadUri?.queryParameters.containsKey('_api_key') ?? true;
    if (!safeDownloadUrl.toLowerCase().startsWith('https://') || hasApiKeyInQuery) {
      safeDownloadUrl = '';
    }
    final installUrl = publicUrl.isNotEmpty ? publicUrl : safeDownloadUrl;
    if (apkUrl.isEmpty && installUrl.isEmpty) {
      return const YbUpdateFailed('发现新版本，但更新服务未返回安全安装地址');
    }

    return YbUpdateAvailable(YbUpdateInfo(
      versionName: latestVersionName.isNotEmpty ? latestVersionName : '新版本',
      versionCode: latestVersionCode,
      forceUpdate: data['needForceUpdate'] == true,
      description: (data['buildUpdateDescription'] as String?)?.trim() ?? '',
      installUrl: installUrl,
      apkUrl: apkUrl.isNotEmpty ? apkUrl : null,
      fileSize:
          int.tryParse(((data['buildFileSize'] as String?) ?? '').trim()),
    ));
  }

  /// 与原生 YbUpdateInstaller.download 同一策略：.part 续传、HTTPS、
  /// 类型检查、200MB 上限、120ms 节流，完成后先原生校验再改名。
  Future<File> downloadApk(
    YbUpdateInfo info,
    void Function(int downloaded, int total) onProgress, {
    required String userAgent,
  }) async {
    final apkUrl = info.apkUrl;
    if (apkUrl == null || apkUrl.isEmpty) {
      throw YbUpdateException('更新服务未提供 APK 下载地址');
    }
    if (!apkUrl.toLowerCase().startsWith('https://')) {
      throw YbUpdateException('更新下载地址必须使用 HTTPS');
    }
    final dir = Directory(await updateDir());
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final fileName = apkFileName(info);
    // 清掉其它版本的残留安装包
    for (final entity in dir.listSync()) {
      if (entity is File &&
          entity.path != '${dir.path}/$fileName' &&
          entity.path != '${dir.path}/$fileName.part') {
        try {
          entity.deleteSync();
        } catch (_) {}
      }
    }
    final target = File('${dir.path}/$fileName');
    if (target.existsSync() && target.lengthSync() > 0) {
      try {
        await validateApk(target.path, info.versionCode);
        onProgress(target.lengthSync(), target.lengthSync());
        return target;
      } on YbUpdateException {
        try {
          target.deleteSync();
        } catch (_) {}
      }
    }
    final part = File('${target.path}.part');
    final startOffset = part.existsSync() ? part.lengthSync() : 0;
    if (startOffset > _maxApkBytes) {
      try {
        part.deleteSync();
      } catch (_) {}
      throw YbUpdateException('更新包缓存异常，请重试');
    }

    _cancelRequested = false;
    final client = _downloadClient = http.Client();
    try {
      final request = http.Request('GET', Uri.parse(apkUrl))
        ..headers['Accept'] = 'application/vnd.android.package-archive'
        ..headers['User-Agent'] = 'Yingbox/$userAgent'
        ..followRedirects = true;
      if (startOffset > 0) {
        request.headers['Range'] = 'bytes=$startOffset-';
      }
      final response = await client.send(request);
      if (response.statusCode == 416 && startOffset > 0) {
        try {
          part.deleteSync();
        } catch (_) {}
        throw YbUpdateException('更新包缓存已失效，请重新下载');
      }
      if (response.statusCode < 200 || response.statusCode > 299) {
        throw YbUpdateException('更新包下载失败（HTTP ${response.statusCode}）');
      }
      final contentType = (response.headers['content-type'] ?? '').toLowerCase();
      if (contentType.startsWith('text/') ||
          contentType.contains('json') ||
          contentType.contains('html')) {
        throw YbUpdateException('更新服务返回了网页而不是 APK');
      }
      final resumed = startOffset > 0 && response.statusCode == 206;
      if (resumed) {
        final contentRange = response.headers['content-range'] ?? '';
        if (!contentRange
            .toLowerCase()
            .startsWith('bytes $startOffset-')) {
          try {
            part.deleteSync();
          } catch (_) {}
          throw YbUpdateException('更新包续传范围异常，请重新下载');
        }
      }
      final responseLength = response.contentLength ?? -1;
      final total = (resumed && responseLength > 0
              ? startOffset + responseLength
              : responseLength)
          .clamp(0, 1 << 62);
      if (total > _maxApkBytes) throw YbUpdateException('更新包超过允许大小');

      var written = resumed ? startOffset : 0;
      onProgress(written, total);
      final output = part.openWrite(
        mode: resumed ? FileMode.append : FileMode.write,
      );
      var lastReportAt = 0;
      try {
        await for (final chunk in response.stream) {
          output.add(chunk);
          written += chunk.length;
          if (written > _maxApkBytes) {
            throw YbUpdateException('更新包超过允许大小');
          }
          final now = DateTime.now().millisecondsSinceEpoch;
          if (now - lastReportAt >= 120) {
            onProgress(written, total);
            lastReportAt = now;
          }
        }
        await output.flush();
      } finally {
        await output.close();
      }
      onProgress(written, total);
      if (written <= 0 || (total > 0 && written != total)) {
        throw YbUpdateException('更新包下载不完整，请重试');
      }
      await validateApk(part.path, info.versionCode);
      if (target.existsSync()) target.deleteSync();
      // Dart 的 renameSync 失败会抛异常，直接调用即可
      part.renameSync(target.path);
      return target;
    } on YbUpdateException {
      rethrow;
    } on SocketException {
      throw YbUpdateException('更新包下载失败，请检查网络后重试');
    } catch (_) {
      if (_cancelRequested) throw YbUpdateException('已取消下载');
      throw YbUpdateException('更新包下载失败，请检查网络后重试');
    } finally {
      _downloadClient = null;
      client.close();
    }
  }

  static String apkFileName(YbUpdateInfo info) =>
      'yingbox-${info.versionCode ?? info.versionName}.apk'.replaceAll(' ', '');
}

extension on String {
  String ifEmpty(String other) => isEmpty ? other : this;
}
