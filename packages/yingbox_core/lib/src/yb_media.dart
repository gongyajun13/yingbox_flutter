import 'package:flutter/services.dart';

import 'yb_player.dart';

/// 媒体库的系统能力入口：扫描、封面、读取权限、重命名 / 删除。
///
/// 只回原始数据与路径，排序 / 筛选 / 分组都在 Dart 侧做。
abstract final class YbMedia {
  static const MethodChannel _channel = MethodChannel('yingbox_core/player');

  static final Map<String, String?> _thumbs = {};

  /// MediaStore 视频列表（按修改时间倒序，原生最多回 [limit] 条）。
  static Future<List<YbLocalVideo>> listVideos({int limit = 800}) async {
    final raw = await _channel.invokeListMethod<dynamic>('listVideos', {
      'limit': limit,
    });
    return (raw ?? const [])
        .whereType<Map>()
        .map(YbLocalVideo.fromMap)
        .where((video) => video.uri.isNotEmpty)
        .toList();
  }

  /// 该视频的封面 JPEG 绝对路径；生成失败返回 null。
  static Future<String?> thumbnail(String id, {int size = 480}) async {
    final key = '$id@$size';
    if (_thumbs.containsKey(key)) return _thumbs[key];
    String? path;
    try {
      path = await _channel.invokeMethod<String>('loadThumbnail', {
        'id': id,
        'size': size,
      });
    } on PlatformException {
      path = null;
    }
    _thumbs[key] = path;
    return path;
  }

  static Future<bool> hasPermission() async =>
      await _channel.invokeMethod<bool>('checkMediaPermission') ?? false;

  static Future<bool> requestPermission() async =>
      await _channel.invokeMethod<bool>('requestMediaPermission') ?? false;

  /// 重命名：传主名即可，扩展名由原生按原文件保留。
  ///
  /// 返回系统最终落盘的文件名（可能被补回扩展名）；用户取消系统授权时抛
  /// [YbMediaException] 且 code 为 `cancelled`。
  static Future<String?> rename(String id, String name) async {
    try {
      final map = await _channel.invokeMapMethod<String, dynamic>(
        'renameVideo',
        {'id': id, 'name': name},
      );
      // 文件名变了，封面画面没变，内存 memo 可以留着
      return map?['name'] as String?;
    } on PlatformException catch (e) {
      throw YbMediaException(e.code, e.message);
    }
  }

  /// 删除设备上的视频文件；29+ 会弹系统确认，用户取消时抛 `cancelled`。
  static Future<YbDeleteResult> delete(String id) async {
    try {
      final map = await _channel.invokeMapMethod<String, dynamic>(
        'deleteVideo',
        {'id': id},
      );
      _thumbs.removeWhere((key, _) => key.startsWith('$id@'));
      return YbDeleteResult(
        indexGone: map?['indexGone'] != false,
        fileLeft: map?['fileLeft'] == true,
        needSaf: map?['needSaf'] == true,
        path: map?['path'] as String?,
      );
    } on PlatformException catch (e) {
      throw YbMediaException(e.code, e.message);
    }
  }

  /// 已授权、可用来兜底删除的目录树（SAF）。
  static Future<List<YbManageFolder>> manageFolders() async {
    final raw = await _channel.invokeListMethod<dynamic>('listManageFolders');
    return (raw ?? const [])
        .whereType<Map>()
        .map(YbManageFolder.fromMap)
        .where((folder) => folder.uri.isNotEmpty)
        .toList();
  }

  /// 打开系统文件夹选择器并持久化授权；用户取消返回 null。
  static Future<YbManageFolder?> pickManageFolder() async {
    try {
      final map = await _channel.invokeMapMethod<String, dynamic>(
        'pickManageFolder',
      );
      return map == null ? null : YbManageFolder.fromMap(map);
    } on PlatformException catch (e) {
      throw YbMediaException(e.code, e.message);
    }
  }

  /// 撤销某个目录的持久化授权。
  static Future<void> removeManageFolder(String uri) async {
    await _channel.invokeMethod<bool>('removeManageFolder', {'uri': uri});
  }

  /// 按绝对路径清理孤儿文件（配合目录授权使用，成功后即可彻底删除）。
  static Future<bool> deletePath(String path) async =>
      await _channel.invokeMethod<bool>('deletePath', {'path': path}) ?? false;
}

/// 删除结果：`fileLeft` 说明索引删了文件还在，`needSaf` 说明需要用户先授权
/// 文件所在目录，`path` 是物理路径，授权后可交给 [YbMedia.deletePath] 清理。
class YbDeleteResult {
  const YbDeleteResult({
    required this.indexGone,
    required this.fileLeft,
    required this.needSaf,
    this.path,
  });

  /// 媒体库索引是否已经移除。
  final bool indexGone;
  final bool fileLeft;
  final bool needSaf;
  final String? path;
}

/// 已授权的可管理目录。
class YbManageFolder {
  const YbManageFolder({
    required this.uri,
    required this.name,
    required this.path,
  });

  final String uri;
  final String name;
  final String path;

  factory YbManageFolder.fromMap(Map<dynamic, dynamic> map) => YbManageFolder(
    uri: '${map['uri'] ?? ''}',
    name: '${map['name'] ?? ''}',
    path: '${map['path'] ?? ''}',
  );
}

/// 媒体库操作的失败原因，`code` 直接用原生错误码：
/// `cancelled` / `permission_denied` / `busy` / `failed` / `bad_args`。
class YbMediaException implements Exception {
  const YbMediaException(this.code, this.message);

  final String code;
  final String? message;

  @override
  String toString() =>
      'YbMediaException($code${message == null ? '' : ', $message'})';
}
