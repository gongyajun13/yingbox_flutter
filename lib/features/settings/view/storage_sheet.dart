import 'dart:io';

import 'package:flutter/material.dart';
import 'package:sqflite/sqflite.dart';
import 'package:yingbox_core/yingbox_core.dart';

import '../../../core/theme/yb_theme.dart';

/// 「存储占用」：下载视频、缓存与数据库的明细与一键清理。
///
/// 下载视频只统计不清理（文件管理在下载页）；缩略图 / 更新包缓存可清。
Future<void> showStorageSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (_) => const StorageSheet(),
  );
}

class StorageSheet extends StatefulWidget {
  const StorageSheet({super.key});

  @override
  State<StorageSheet> createState() => _StorageSheetState();
}

class _StorageSheetState extends State<StorageSheet> {
  YbStorageStat? _stat;
  int _dbSize = 0;
  bool _loading = true;
  bool _busy = false;
  String? _clearedHint;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final stat = await YbStorage.stat();
      final db = await _measureDb();
      if (!mounted) return;
      setState(() {
        _stat = stat;
        _dbSize = db;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  Future<int> _measureDb() async {
    try {
      final path = await databaseFactory.getDatabasesPath();
      final file = File('$path/yingbox.db');
      if (!file.existsSync()) return 0;
      return file.lengthSync();
    } catch (_) {
      return 0;
    }
  }

  Future<void> _clear(Future<int> Function() action, String label) async {
    if (_busy || _loading) return;
    setState(() {
      _busy = true;
      _clearedHint = null;
    });
    try {
      final freed = await action();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _clearedHint = freed > 0 ? '$label 已清理' : '没有可清理的内容';
      });
      await _load();
      if (!mounted) return;
      setState(() => _busy = false);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _clearedHint = '清理失败，请稍后重试';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 14),
      decoration: BoxDecoration(
        color: yb.surface,
        borderRadius: BorderRadius.circular(YbRadius.sheet),
        border: Border.all(color: yb.line.withValues(alpha: 0.9), width: 0.8),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '存储占用',
            style: TextStyle(
              fontSize: 16.5,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.4,
              color: yb.text,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '下载视频在授权目录里，只统计不改动；缓存可以放心清理。',
            style: TextStyle(fontSize: 12, height: 1.55, color: yb.textMuted),
          ),
          const SizedBox(height: 14),
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
            )
          else ...[
            _row(
              yb,
              icon: Icons.video_library_outlined,
              label: '下载视频',
              subtitle: _stat?.downloadsConfigured == true
                  ? '授权目录内的视频文件'
                  : '尚未配置下载目录',
              trailing: _size(_stat?.downloadsSize ?? 0),
            ),
            const SizedBox(height: 8),
            _row(
              yb,
              icon: Icons.image_outlined,
              label: '缩略图缓存',
              subtitle: '媒体库封面，清后自动重建',
              trailing: _size(_stat?.thumbsSize ?? 0),
              onClear: () => _clear(YbStorage.clearThumbs, '缩略图缓存'),
            ),
            const SizedBox(height: 8),
            _row(
              yb,
              icon: Icons.system_update_outlined,
              label: '更新包缓存',
              subtitle: '已下载的应用更新安装包',
              trailing: _size(_stat?.updatesSize ?? 0),
              onClear: () => _clear(YbStorage.clearUpdates, '更新包缓存'),
            ),
            const SizedBox(height: 8),
            _row(
              yb,
              icon: Icons.storage_outlined,
              label: '数据库',
              subtitle: '播放记录 · 下载索引',
              trailing: _size(_dbSize),
            ),
            if (_clearedHint != null) ...[
              const SizedBox(height: 10),
              Text(
                _clearedHint!,
                style: TextStyle(
                  fontSize: 12,
                  color: yb.accent.withValues(alpha: 0.9),
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _row(
    YbPalette yb, {
    required IconData icon,
    required String label,
    required String subtitle,
    required String trailing,
    VoidCallback? onClear,
  }) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      decoration: BoxDecoration(
        color: yb.surfaceAlt.withValues(alpha: yb.isDark ? 0.65 : 0.85),
        borderRadius: BorderRadius.circular(YbRadius.tile),
        border: Border.all(color: yb.line.withValues(alpha: 0.7), width: 0.7),
      ),
      child: Row(
        children: [
          Icon(icon, size: 18, color: yb.text.withValues(alpha: 0.7)),
          const SizedBox(width: YbSpace.x3),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: yb.body),
                const SizedBox(height: 2),
                Text(subtitle, style: yb.caption),
              ],
            ),
          ),
          if (onClear != null)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: Text(trailing, style: yb.caption),
                ),
                TextButton(
                  onPressed: _busy ? null : onClear,
                  style: TextButton.styleFrom(
                    foregroundColor: yb.accent,
                    padding: const EdgeInsets.symmetric(horizontal: YbSpace.x2),
                    minimumSize: const Size(56, 36),
                    textStyle: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  child: _busy
                      ? SizedBox(
                          width: 13,
                          height: 13,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.8,
                            valueColor: AlwaysStoppedAnimation(yb.accent),
                          ),
                        )
                      : const Text('清理'),
                ),
              ],
            )
          else
            Padding(
              padding: const EdgeInsets.only(right: 10),
              child: Text(trailing, style: yb.caption),
            ),
        ],
      ),
    );
  }

  static String _size(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}
