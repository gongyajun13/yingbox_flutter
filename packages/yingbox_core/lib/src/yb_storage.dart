import 'package:flutter/services.dart';

/// 存储占用统计与缓存清理（原生 SAF 目录遍历 + 私有缓存目录）。
class YbStorageStat {
  const YbStorageStat({
    required this.downloadsConfigured,
    required this.downloadsSize,
    required this.thumbsSize,
    required this.updatesSize,
  });

  factory YbStorageStat.fromMap(Map<Object?, Object?> map) => YbStorageStat(
        downloadsConfigured: map['downloadsConfigured'] == true,
        downloadsSize: (map['downloadsSize'] as num?)?.toInt() ?? 0,
        thumbsSize: (map['thumbsSize'] as num?)?.toInt() ?? 0,
        updatesSize: (map['updatesSize'] as num?)?.toInt() ?? 0,
      );

  final bool downloadsConfigured;
  final int downloadsSize;
  final int thumbsSize;
  final int updatesSize;
}

abstract final class YbStorage {
  static const MethodChannel _channel = MethodChannel('yingbox_core/storage');

  static Future<YbStorageStat> stat() async {
    final map = await _channel.invokeMethod<Object?>('stat');
    return YbStorageStat.fromMap(
      (map as Map<Object?, Object?>?) ?? const <Object?, Object?>{},
    );
  }

  /// 清缩略图缓存，返回释放的字节数
  static Future<int> clearThumbs() async =>
      await _channel.invokeMethod<int>('clearThumbs') ?? 0;

  /// 清更新包缓存，返回释放的字节数
  static Future<int> clearUpdates() async =>
      await _channel.invokeMethod<int>('clearUpdates') ?? 0;
}
