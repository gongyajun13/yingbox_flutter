import 'package:flutter/material.dart';
import 'package:yingbox_core/yingbox_core.dart';

import '../../../core/theme/yb_theme.dart';

/// 「可管理文件夹」：SAF 目录授权的选择、查看与撤销。
///
/// Android 11 起 MediaStore 删除在个别 ROM 上只摘索引不删文件，授权这些
/// 目录后，删除会改走系统文件接口，真正把文件抹掉。
Future<void> showFolderAccessSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (_) => const FolderAccessSheet(),
  );
}

class FolderAccessSheet extends StatefulWidget {
  const FolderAccessSheet({super.key});

  @override
  State<FolderAccessSheet> createState() => _FolderAccessSheetState();
}

class _FolderAccessSheetState extends State<FolderAccessSheet> {
  List<YbManageFolder> _folders = const [];
  bool _loading = true;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final folders = await YbMedia.manageFolders();
      if (!mounted) return;
      setState(() {
        _folders = folders;
        _loading = false;
      });
    } on YbMediaException {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  Future<void> _pick() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final folder = await YbMedia.pickManageFolder();
      if (!mounted) return;
      if (folder != null) await _load();
      if (!mounted || folder == null) return;
      _toast('已授权「${folder.name}」');
    } on YbMediaException catch (e) {
      if (!mounted) return;
      _toast('授权失败：${e.message ?? e.code}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _remove(YbManageFolder folder) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await YbMedia.removeManageFolder(folder.uri);
      await _load();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _toast(String message) {
    final yb = context.yb;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            message,
            style: TextStyle(fontSize: 13, color: yb.text),
          ),
          behavior: SnackBarBehavior.floating,
          backgroundColor: yb.surfaceAlt,
          elevation: 0,
          margin: const EdgeInsets.fromLTRB(16, 0, 16, 96),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(YbRadius.pill),
          ),
          duration: const Duration(milliseconds: 1800),
        ),
      );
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
            '可管理文件夹',
            style: TextStyle(
              fontSize: 16.5,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.4,
              color: yb.text,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '授权后，删除视频会直接走系统文件接口，'
            '避免部分设备只从媒体库移除、文件仍留在存储里。',
            style: TextStyle(fontSize: 12, height: 1.55, color: yb.textMuted),
          ),
          const SizedBox(height: 14),
          if (_loading)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 18),
              child: Center(
                child: SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 1.6,
                    color: yb.accent,
                  ),
                ),
              ),
            )
          else if (_folders.isEmpty)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 20),
              decoration: BoxDecoration(
                color: yb.surfaceAlt.withValues(alpha: yb.isDark ? 0.6 : 0.8),
                borderRadius: BorderRadius.circular(YbRadius.tile),
              ),
              child: Column(
                children: [
                  Icon(
                    Icons.folder_open_rounded,
                    size: 26,
                    color: yb.textMuted.withValues(alpha: 0.7),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '还没有授权任何文件夹',
                    style: TextStyle(fontSize: 12.5, color: yb.textMuted),
                  ),
                ],
              ),
            )
          else
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 232),
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: _folders.length,
                separatorBuilder: (_, _) => const SizedBox(height: 8),
                itemBuilder: (_, index) {
                  final folder = _folders[index];
                  return _FolderRow(
                    folder: folder,
                    onRemove: _busy ? null : () => _remove(folder),
                  );
                },
              ),
            ),
          const SizedBox(height: 14),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _busy ? null : _pick,
            child: Container(
              height: 46,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: yb.accent.withValues(alpha: yb.isDark ? 0.16 : 0.14),
                borderRadius: BorderRadius.circular(YbRadius.pill),
                border: Border.all(
                  color: yb.accent.withValues(alpha: 0.42),
                  width: 0.8,
                ),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.add_rounded, size: 17, color: yb.accent),
                  const SizedBox(width: 6),
                  Text(
                    '添加文件夹',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.3,
                      color: yb.accent,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 6),
        ],
      ),
    );
  }
}

class _FolderRow extends StatelessWidget {
  const _FolderRow({required this.folder, required this.onRemove});

  final YbManageFolder folder;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      decoration: BoxDecoration(
        color: yb.surfaceAlt.withValues(alpha: yb.isDark ? 0.65 : 0.85),
        borderRadius: BorderRadius.circular(YbRadius.tile),
        border: Border.all(color: yb.line.withValues(alpha: 0.7), width: 0.7),
      ),
      child: Row(
        children: [
          Icon(
            Icons.folder_rounded,
            size: 20,
            color: yb.accent.withValues(alpha: 0.9),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  folder.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    color: yb.text,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  folder.path,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 10.5, color: yb.textMuted),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onRemove,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Text(
                '撤销',
                style: TextStyle(fontSize: 12, color: yb.danger),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
