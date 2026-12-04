import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../app/providers.dart';
import '../../../app/router.dart';
import '../../../core/theme/yb_theme.dart';
import '../../../data/repo/progress_repository.dart';
import '../../downloads/state/download_providers.dart';
import '../../downloads/view/download_queue_toast.dart';
import '../../library/data/video_item.dart' show formatClock;

class OnlinePage extends ConsumerStatefulWidget {
  const OnlinePage({super.key});

  @override
  ConsumerState<OnlinePage> createState() => _OnlinePageState();
}

class _OnlinePageState extends ConsumerState<OnlinePage> {
  late Future<List<PlayProgress>> _history;
  bool _busy = false;
  bool _selectMode = false;
  final Set<String> _selected = {};

  ProgressRepository get _progress => ref.read(progressRepositoryProvider);

  @override
  void initState() {
    super.initState();
    _history = _progress.onlineHistory();
  }

  void _refresh() {
    final history = _progress.onlineHistory();
    setState(() {
      _history = history;
    });
  }

  void _exitSelectMode() {
    if (!mounted) return;
    setState(() {
      _selectMode = false;
      _selected.clear();
    });
  }

  void _toggleSelect(String uri) {
    setState(() {
      if (!_selected.remove(uri)) _selected.add(uri);
      if (_selected.isEmpty) _selectMode = false;
    });
  }

  void _toggleSelectAll(List<PlayProgress> items) {
    setState(() {
      if (_selected.length == items.length) {
        _selected.clear();
      } else {
        _selected..clear()..addAll(items.map((item) => item.uri));
      }
    });
  }

  Future<void> _addLink() async {
    final input = await showDialog<(String, bool)>(
      context: context,
      builder: (_) => const _OnlineLinkDialog(),
    );
    if (input == null || !mounted) return;
    final (link, play) = input;
    final uri = Uri.parse(link);
    final file = uri.pathSegments.lastOrNull?.trim();
    await _recordLink(
      link,
      file == null || file.isEmpty ? uri.host : file,
      play: play,
    );
  }

  Future<void> _recordLink(
    String link,
    String title, {
    required bool play,
  }) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _progress.recordOnlineOpen(link, title);
      if (!mounted) return;
      _refresh();
      if (!play) return;
      await context.push<void>(
        Uri(
          path: YbRoutes.player,
          queryParameters: {'uri': link, 'title': title},
        ).toString(),
      );
      if (mounted) _refresh();
    } catch (_) {
      _message(play ? '无法打开视频，请重试' : '无法添加链接，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _download(PlayProgress item) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final result = await enqueueVideoDownload(
        item.uri,
        item.title,
        isActive: () => mounted,
      );
      if (!mounted || result == null) return;
      if (result.alreadyExists) {
        DownloadQueueToast.showExisting(context);
      } else {
        DownloadQueueToast.show(context);
      }
    } on PlatformException catch (error) {
      _message(error.message ?? '无法添加下载');
    } catch (_) {
      _message('无法添加下载，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _remove(PlayProgress item) async {
    try {
      await _progress.remove(item.uri);
      if (mounted) _refresh();
    } catch (_) {
      _message('无法移除播放记录，请重试');
    }
  }

  Future<void> _batchDownload(List<PlayProgress> items) async {
    if (_busy || items.isEmpty) return;
    setState(() => _busy = true);
    final downloadable = items
        .where((item) => canDownloadVideo(Uri.tryParse(item.uri)))
        .toList();
    final unsupported = items.length - downloadable.length;
    var queued = 0;
    var existing = 0;
    var failed = 0;
    var cancelled = 0;
    try {
      for (final item in downloadable) {
        if (!mounted) return;
        try {
          final result = await enqueueVideoDownload(
            item.uri,
            item.title,
            isActive: () => mounted,
          );
          if (!mounted) return;
          if (result == null) {
            cancelled = downloadable.length - queued - existing - failed;
            break;
          }
          if (result.alreadyExists) {
            existing++;
          } else {
            queued++;
          }
        } catch (_) {
          failed++;
        }
      }
      if (!mounted) return;
      if (existing > 0) {
        final duplicate = '$existing 项已有下载记录';
        DownloadQueueToast.show(
          context,
          message: queued > 0 ? '已加入 $queued 项，$duplicate' : duplicate,
        );
      } else if (queued > 0) {
        DownloadQueueToast.show(context);
      }
      final issues = [
        if (unsupported > 0) '$unsupported 个链接不支持下载',
        if (failed > 0) '$failed 个任务添加失败，可重试',
        if (cancelled > 0) '已取消选择下载目录，$cancelled 个任务未添加',
      ];
      if (issues.isNotEmpty) _message(issues.join('；'));
      _exitSelectMode();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _batchRemove(List<PlayProgress> items) async {
    if (items.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final yb = dialogContext.yb;
        return AlertDialog(
          backgroundColor: yb.surface,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(YbRadius.sheet),
            side: BorderSide(color: yb.line),
          ),
          title: Text('移除播放记录', style: yb.section),
          content: Text(
            '将移除 ${items.length} 条在线播放记录，不影响已下载的视频。',
            style: yb.bodyMuted,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: yb.danger,
                foregroundColor: yb.onAccent,
              ),
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('移除'),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      for (final item in items) {
        await _progress.remove(item.uri);
      }
      if (!mounted) return;
      _message('已移除 ${items.length} 条播放记录');
      _exitSelectMode();
      _refresh();
    } catch (_) {
      _message('部分记录移除失败，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _message(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..removeCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          duration: const Duration(seconds: 3),
          persist: false,
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return Scaffold(
      body: DecoratedBox(
        decoration: BoxDecoration(gradient: yb.page),
        child: SafeArea(
          bottom: false,
          child: FutureBuilder<List<PlayProgress>>(
            future: _history,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return _LoadErrorView(yb: yb, onRetry: _refresh);
              }
              final items = snapshot.data;
              if (items == null) {
                return Center(
                  child: CircularProgressIndicator(color: yb.accent),
                );
              }
              final selectedItems = items
                  .where((item) => _selected.contains(item.uri))
                  .toList();
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _OnlineHeader(
                    yb: yb,
                    count: items.length,
                    selectMode: _selectMode,
                    selectedCount: _selected.length,
                    busy: _busy,
                    onAdd: _addLink,
                    onToggleSelect: () {
                      setState(() {
                        _selectMode = !_selectMode;
                        _selected.clear();
                      });
                    },
                    onToggleAll: () => _toggleSelectAll(items),
                    onOpenDownloads: () {
                      // 下载页是 StatefulShellRoute 分支：push() 对分支
                      // 位置是静默无效的（go_router 限制），必须用 go()
                      // 切换到底部 tab（与队列 Toast 的“查看下载”一致）
                      context.go(YbRoutes.downloads);
                    },
                  ),
                  Expanded(
                    child: items.isEmpty
                        ? _EmptyHistoryView(yb: yb, onAdd: _addLink)
                        : ListView.builder(
                            padding: const EdgeInsets.fromLTRB(
                              YbSpace.x5,
                              YbSpace.x2,
                              YbSpace.x5,
                              YbSpace.x8,
                            ),
                            itemCount: items.length,
                            itemBuilder: (context, index) {
                              final item = items[index];
                              return _HistoryCard(
                                key: ValueKey(item.uri),
                                yb: yb,
                                item: item,
                                selectMode: _selectMode,
                                selected: _selected.contains(item.uri),
                                busy: _busy,
                                onTap: _selectMode
                                    ? () => _toggleSelect(item.uri)
                                    : () => _recordLink(
                                        item.uri,
                                        OnlinePageStateX.titleOf(item),
                                        play: true,
                                      ),
                                onToggleSelect: () => _toggleSelect(item.uri),
                                onDownload: () => _download(item),
                                onRemove: () => _remove(item),
                              );
                            },
                          ),
                  ),
                  if (_selectMode && items.isNotEmpty)
                    _BatchActionBar(
                      yb: yb,
                      allSelected: _selected.length == items.length,
                      selectedCount: _selected.length,
                      busy: _busy,
                      onToggleAll: () => _toggleSelectAll(items),
                      onCancel: _exitSelectMode,
                      onRemove: () => _batchRemove(selectedItems),
                      onDownload: () => _batchDownload(selectedItems),
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

/// 标题取值：记录里没有标题时退化为域名
extension OnlinePageStateX on PlayProgress {
  static String titleOf(PlayProgress item) {
    final uri = Uri.tryParse(item.uri);
    return item.title.isEmpty ? uri?.host ?? item.uri : item.title;
  }
}

// ---------------------------------------------------------------------------
// 头部：大标题 + 记录数 + 添加 / 管理 / 下载入口
// ---------------------------------------------------------------------------

class _OnlineHeader extends StatelessWidget {
  const _OnlineHeader({
    required this.yb,
    required this.count,
    required this.selectMode,
    required this.selectedCount,
    required this.busy,
    required this.onAdd,
    required this.onToggleSelect,
    required this.onToggleAll,
    required this.onOpenDownloads,
  });

  final YbPalette yb;
  final int count;
  final bool selectMode;
  final int selectedCount;
  final bool busy;
  final VoidCallback onAdd;
  final VoidCallback onToggleSelect;
  final VoidCallback onToggleAll;
  final VoidCallback onOpenDownloads;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        YbSpace.x5,
        YbSpace.x4,
        YbSpace.x5,
        YbSpace.x2,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('在线视频', style: yb.display),
                    const SizedBox(height: YbSpace.x2),
                    Row(
                      children: [
                        Container(
                          width: 14,
                          height: 1,
                          color: yb.accent.withValues(alpha: 0.7),
                        ),
                        const SizedBox(width: YbSpace.x2),
                        Expanded(
                          child: Text(
                            selectMode
                                ? '已选 $selectedCount / $count 条'
                                : count > 0
                                ? '$count 条播放记录'
                                : '播放记录会出现在这里',
                            style: yb.eyebrow,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              _GlassIconButton(
                yb: yb,
                icon: Icons.download_rounded,
                tooltip: '下载管理',
                onTap: onOpenDownloads,
              ),
              const SizedBox(width: YbSpace.x2),
              TextButton(
                onPressed: count > 0 ? onToggleSelect : null,
                style: TextButton.styleFrom(
                  foregroundColor: yb.accent,
                  padding: const EdgeInsets.symmetric(
                    horizontal: YbSpace.x3,
                    vertical: YbSpace.x2,
                  ),
                ),
                child: Text(selectMode ? '完成' : '管理'),
              ),
            ],
          ),
          const SizedBox(height: YbSpace.x3),
          Row(
            children: [
              Expanded(
                child: _AddLinkButton(yb: yb, busy: busy, onTap: onAdd),
              ),
              if (!selectMode && count > 0) ...[
                const SizedBox(width: YbSpace.x3),
                _SelectAllChip(yb: yb, onTap: onToggleAll),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

/// 添加链接主入口：暖金渐变底，页面里最亮的一块
class _AddLinkButton extends StatelessWidget {
  const _AddLinkButton({
    required this.yb,
    required this.busy,
    required this.onTap,
  });

  final YbPalette yb;
  final bool busy;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: busy ? null : onTap,
        borderRadius: BorderRadius.circular(YbRadius.tile),
        child: Ink(
          height: 58,
          decoration: BoxDecoration(
            gradient: yb.goldLine,
            borderRadius: BorderRadius.circular(YbRadius.tile),
          ),
          child: Row(
            children: [
              const SizedBox(width: YbSpace.x4),
              Icon(Icons.add_link_rounded, size: 20, color: yb.ink),
              const SizedBox(width: YbSpace.x2),
              Expanded(
                child: Text(
                  '添加视频链接',
                  style: yb.body.copyWith(
                    color: yb.ink,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Text(
                'MP4 · M3U8 · MPD',
                style: yb.caption.copyWith(
                  color: yb.ink.withValues(alpha: 0.66),
                  fontSize: 11,
                ),
              ),
              const SizedBox(width: YbSpace.x4),
            ],
          ),
        ),
      ),
    );
  }
}

/// 次级入口：进入批量选择并全选，方便整列表下载
class _SelectAllChip extends StatelessWidget {
  const _SelectAllChip({required this.yb, required this.onTap});

  final YbPalette yb;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(YbRadius.tile),
        child: Ink(
          height: 58,
          padding: const EdgeInsets.symmetric(horizontal: YbSpace.x4),
          decoration: BoxDecoration(
            color: yb.surface.withValues(alpha: 0.6),
            borderRadius: BorderRadius.circular(YbRadius.tile),
            border: Border.all(color: yb.line),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.checklist_rounded, size: 20, color: yb.accent),
              const SizedBox(width: YbSpace.x2),
              Text('全选下载', style: yb.body),
            ],
          ),
        ),
      ),
    );
  }
}

/// 玻璃圆钮（与首页右上角同款）
class _GlassIconButton extends StatelessWidget {
  const _GlassIconButton({
    required this.yb,
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final YbPalette yb;
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: yb.surfaceAlt.withValues(alpha: yb.isDark ? 0.55 : 0.92),
            border: Border.all(
              color: yb.isDark
                  ? yb.text.withValues(alpha: 0.06)
                  : yb.line.withValues(alpha: 0.9),
              width: 0.8,
            ),
          ),
          child: Icon(icon, size: 19, color: yb.text.withValues(alpha: 0.8)),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 播放记录卡片
// ---------------------------------------------------------------------------

class _HistoryCard extends StatelessWidget {
  const _HistoryCard({
    super.key,
    required this.yb,
    required this.item,
    required this.selectMode,
    required this.selected,
    required this.busy,
    required this.onTap,
    required this.onToggleSelect,
    required this.onDownload,
    required this.onRemove,
  });

  final YbPalette yb;
  final PlayProgress item;
  final bool selectMode;
  final bool selected;
  final bool busy;
  final VoidCallback onTap;
  final VoidCallback onToggleSelect;
  final VoidCallback onDownload;
  final VoidCallback onRemove;

  Uri? get _uri => Uri.tryParse(item.uri);

  String get _title =>
      item.title.isEmpty ? _uri?.host ?? item.uri : item.title;

  bool get _downloadable => canDownloadVideo(_uri);

  @override
  Widget build(BuildContext context) {
    final resume = item.resumePositionMs;
    final host = _uri?.host ?? '';
    return Padding(
      padding: const EdgeInsets.only(bottom: YbSpace.x3),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(YbRadius.tile),
          child: Ink(
            decoration: BoxDecoration(
              color: selected
                  ? yb.accent.withValues(alpha: 0.08)
                  : yb.surface.withValues(alpha: 0.72),
              borderRadius: BorderRadius.circular(YbRadius.tile),
              border: Border.all(
                color: selected ? yb.accent.withValues(alpha: 0.45) : yb.line,
              ),
            ),
            child: Row(
              children: [
                const SizedBox(width: YbSpace.x4),
                selectMode
                    ? _SelectCircle(yb: yb, selected: selected)
                    : _SourceBadge(yb: yb, host: host),
                const SizedBox(width: YbSpace.x3),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: YbSpace.x4),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: yb.body.copyWith(fontWeight: FontWeight.w500),
                        ),
                        const SizedBox(height: YbSpace.x1),
                        Text(
                          _metaLine(resume, host),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: yb.caption.copyWith(fontSize: 11.5),
                        ),
                        if (resume > 0) ...[
                          const SizedBox(height: YbSpace.x2),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(YbRadius.pill),
                            child: SizedBox(
                              height: 2.5,
                              child: Stack(
                                children: [
                                  ColoredBox(
                                    color: yb.line,
                                    child: const SizedBox.expand(),
                                  ),
                                  FractionallySizedBox(
                                    alignment: Alignment.centerLeft,
                                    widthFactor: item.ratio.clamp(0.0, 1.0),
                                    child: DecoratedBox(
                                      decoration: BoxDecoration(
                                        gradient: yb.goldLine,
                                      ),
                                      child: const SizedBox.expand(),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: YbSpace.x2),
                if (!selectMode) ...[
                  if (_downloadable)
                    _RoundIconAction(
                      yb: yb,
                      tooltip: '加入下载队列',
                      icon: Icons.download_rounded,
                      onTap: busy ? null : onDownload,
                    ),
                  _RoundIconAction(
                    yb: yb,
                    tooltip: '移除播放记录',
                    icon: Icons.close_rounded,
                    onTap: busy ? null : onRemove,
                  ),
                ],
                const SizedBox(width: YbSpace.x2),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _metaLine(int resume, String host) {
    final parts = <String>[
      if (host.isNotEmpty) host,
      if (resume > 0) '继续播放 ${formatClock(resume)}',
      if (!selectMode && !_downloadable) '该格式不支持下载',
    ];
    return parts.isEmpty ? '网络视频' : parts.join(' · ');
  }
}

/// 来源标识：域名首字母 + 暖金描边圆
class _SourceBadge extends StatelessWidget {
  const _SourceBadge({required this.yb, required this.host});

  final YbPalette yb;
  final String host;

  @override
  Widget build(BuildContext context) {
    final cleaned = host.replaceFirst(RegExp(r'^www\.'), '');
    final letter = cleaned.isEmpty
        ? '?'
        : cleaned.toUpperCase().substring(0, 1);
    return Container(
      width: 40,
      height: 40,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: yb.accent.withValues(alpha: 0.12),
        shape: BoxShape.circle,
        border: Border.all(color: yb.accent.withValues(alpha: 0.35)),
      ),
      child: Text(
        letter,
        style: yb.section.copyWith(color: yb.accent, fontSize: 15, height: 1),
      ),
    );
  }
}

/// 选择模式的勾选圆
class _SelectCircle extends StatelessWidget {
  const _SelectCircle({required this.yb, required this.selected});

  final YbPalette yb;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: YbMotion.fast,
      curve: YbMotion.curve,
      width: 22,
      height: 22,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: selected ? yb.accent : Colors.transparent,
        border: Border.all(
          color: selected ? yb.accent : yb.textMuted.withValues(alpha: 0.55),
          width: 1.6,
        ),
      ),
      child: selected
          ? Icon(Icons.check_rounded, size: 14, color: yb.onAccent)
          : null,
    );
  }
}

class _RoundIconAction extends StatelessWidget {
  const _RoundIconAction({
    required this.yb,
    required this.tooltip,
    required this.icon,
    required this.onTap,
  });

  final YbPalette yb;
  final String tooltip;
  final IconData icon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: YbSpace.x1),
      child: IconButton(
        tooltip: tooltip,
        onPressed: onTap,
        visualDensity: VisualDensity.compact,
        color: yb.textMuted,
        icon: Icon(icon, size: 20),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 批量操作栏：吸底，全选 / 下载 / 移除
// ---------------------------------------------------------------------------

class _BatchActionBar extends StatelessWidget {
  const _BatchActionBar({
    required this.yb,
    required this.allSelected,
    required this.selectedCount,
    required this.busy,
    required this.onToggleAll,
    required this.onCancel,
    required this.onRemove,
    required this.onDownload,
  });

  final YbPalette yb;
  final bool allSelected;
  final int selectedCount;
  final bool busy;
  final VoidCallback onToggleAll;
  final VoidCallback onCancel;
  final VoidCallback onRemove;
  final VoidCallback onDownload;

  @override
  Widget build(BuildContext context) {
    final hasSelection = selectedCount > 0;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: yb.surface.withValues(alpha: 0.92),
        border: Border(top: BorderSide(color: yb.line)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            YbSpace.x5,
            YbSpace.x3,
            YbSpace.x5,
            YbSpace.x3,
          ),
          child: Row(
            children: [
              TextButton(
                onPressed: busy ? null : onToggleAll,
                style: TextButton.styleFrom(foregroundColor: yb.accent),
                child: Text(allSelected ? '全不选' : '全选'),
              ),
              TextButton(
                onPressed: busy ? null : onCancel,
                style: TextButton.styleFrom(foregroundColor: yb.textMuted),
                child: const Text('取消'),
              ),
              const Spacer(),
              Text(
                hasSelection ? '已选 $selectedCount' : '请选择条目',
                style: yb.caption.copyWith(fontSize: 11.5),
              ),
              const SizedBox(width: YbSpace.x3),
              FilledButton.icon(
                onPressed: hasSelection && !busy ? onRemove : null,
                style: FilledButton.styleFrom(
                  backgroundColor: yb.danger,
                  foregroundColor: yb.onAccent,
                  minimumSize: const Size(0, 42),
                  padding: const EdgeInsets.symmetric(horizontal: YbSpace.x3),
                ),
                icon: const Icon(Icons.delete_outline_rounded, size: 18),
                label: const Text('移除'),
              ),
              const SizedBox(width: YbSpace.x2),
              OutlinedButton.icon(
                onPressed: hasSelection && !busy ? onDownload : null,
                style: OutlinedButton.styleFrom(
                  foregroundColor: yb.accent,
                  side: BorderSide(
                    color: hasSelection
                        ? yb.accent.withValues(alpha: 0.5)
                        : yb.line,
                  ),
                  minimumSize: const Size(0, 42),
                  padding: const EdgeInsets.symmetric(horizontal: YbSpace.x3),
                ),
                icon: const Icon(Icons.download_rounded, size: 18),
                label: const Text('下载'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 空态 / 加载失败
// ---------------------------------------------------------------------------

class _EmptyHistoryView extends StatelessWidget {
  const _EmptyHistoryView({required this.yb, required this.onAdd});

  final YbPalette yb;
  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 72,
            height: 72,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: yb.accent.withValues(alpha: 0.08),
              border: Border.all(color: yb.accent.withValues(alpha: 0.28)),
            ),
            child: Icon(
              Icons.play_circle_outline_rounded,
              size: 30,
              color: yb.accent.withValues(alpha: 0.9),
            ),
          ),
          const SizedBox(height: YbSpace.x4),
          Text('还没有在线播放记录', style: yb.body),
          const SizedBox(height: YbSpace.x1),
          Text('粘贴一条链接，随时回来继续看', style: yb.caption),
          const SizedBox(height: YbSpace.x5),
          OutlinedButton.icon(
            onPressed: onAdd,
            style: OutlinedButton.styleFrom(
              foregroundColor: yb.accent,
              side: BorderSide(color: yb.accent.withValues(alpha: 0.5)),
              minimumSize: const Size(0, 44),
            ),
            icon: const Icon(Icons.add_link_rounded, size: 18),
            label: const Text('添加链接'),
          ),
        ],
      ),
    );
  }
}

class _LoadErrorView extends StatelessWidget {
  const _LoadErrorView({required this.yb, required this.onRetry});

  final YbPalette yb;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('加载失败', style: yb.body),
          const SizedBox(height: YbSpace.x3),
          OutlinedButton(
            onPressed: onRetry,
            style: OutlinedButton.styleFrom(
              foregroundColor: yb.accent,
              side: BorderSide(color: yb.accent.withValues(alpha: 0.5)),
            ),
            child: const Text('重试'),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 添加链接弹窗（沿用原有交互）
// ---------------------------------------------------------------------------

class _OnlineLinkDialog extends StatefulWidget {
  const _OnlineLinkDialog();

  @override
  State<_OnlineLinkDialog> createState() => _OnlineLinkDialogState();
}

class _OnlineLinkDialogState extends State<_OnlineLinkDialog> {
  final _controller = TextEditingController();
  bool _pasting = false;
  String? _inputError;

  Future<void> _paste() async {
    final initialText = _controller.text;
    setState(() => _pasting = true);
    try {
      final text = (await Clipboard.getData(
        Clipboard.kTextPlain,
      ))?.text?.trim();
      if (!mounted || _controller.text != initialText) return;
      if (text == null || text.isEmpty) {
        setState(() => _inputError = '剪贴板里没有文本');
        return;
      }
      _controller.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
      setState(() => _inputError = _linkError(text));
    } on PlatformException {
      if (mounted) setState(() => _inputError = '无法读取剪贴板，可手动输入链接');
    } finally {
      if (mounted) setState(() => _pasting = false);
    }
  }

  String? _linkError(String text) {
    final uri = Uri.tryParse(text);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        RegExp(r'\s').hasMatch(text)) {
      return '请输入有效的 HTTPS 视频链接';
    }
    return null;
  }

  void _submit({required bool play}) {
    if (_pasting) return;
    final text = _controller.text.trim();
    final error = _linkError(text);
    if (error != null) {
      setState(() => _inputError = error);
      return;
    }
    Navigator.pop(context, (text, play));
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    final feedback = _inputError;
    final fieldRadius = BorderRadius.circular(YbRadius.field);
    OutlineInputBorder fieldBorder(Color color) => OutlineInputBorder(
      borderRadius: fieldRadius,
      borderSide: BorderSide(color: color),
    );

    return Dialog(
      backgroundColor: yb.surface,
      surfaceTintColor: Colors.transparent,
      constraints: const BoxConstraints(maxWidth: 420),
      insetPadding: const EdgeInsets.symmetric(
        horizontal: YbSpace.x6,
        vertical: YbSpace.x4,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(YbRadius.sheet),
        side: BorderSide(color: yb.line),
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(YbSpace.x5),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Semantics(
                    header: true,
                    child: Text('打开视频链接', style: yb.section),
                  ),
                ),
                IconButton(
                  tooltip: '关闭',
                  color: yb.textMuted,
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded, size: 20),
                ),
              ],
            ),
            const SizedBox(height: YbSpace.x3),
            TextField(
              controller: _controller,
              style: yb.body,
              cursorColor: yb.accent,
              keyboardType: TextInputType.url,
              textInputAction: TextInputAction.go,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: 'HTTPS 视频链接',
                floatingLabelBehavior: FloatingLabelBehavior.never,
                prefixIcon: Icon(Icons.link_rounded, color: yb.textMuted),
                filled: true,
                fillColor: yb.surfaceAlt,
                enabledBorder: fieldBorder(
                  feedback == null ? yb.line : yb.danger,
                ),
                focusedBorder: fieldBorder(
                  feedback == null ? yb.accent : yb.danger,
                ),
                contentPadding: const EdgeInsets.symmetric(
                  vertical: YbSpace.x4,
                ),
                suffixIcon: Padding(
                  padding: const EdgeInsetsDirectional.only(
                    start: YbSpace.x1,
                    end: YbSpace.x2,
                  ),
                  child: TextButton(
                    onPressed: _pasting ? null : _paste,
                    style: TextButton.styleFrom(
                      foregroundColor: yb.accent,
                      padding: const EdgeInsets.symmetric(
                        horizontal: YbSpace.x3,
                      ),
                    ),
                    child: const Text('粘贴'),
                  ),
                ),
              ),
              onChanged: (_) {
                if (_inputError != null) setState(() => _inputError = null);
              },
              onSubmitted: (_) => _submit(play: true),
            ),
            const SizedBox(height: YbSpace.x2),
            Semantics(
              liveRegion: feedback != null,
              child: Text(
                feedback ?? '支持 MP4、M3U8 和 MPD',
                style: feedback == null
                    ? yb.caption
                    : yb.caption.copyWith(color: yb.danger),
              ),
            ),
            const SizedBox(height: YbSpace.x5),
            Row(
              children: [
                OutlinedButton(
                  onPressed: _pasting ? null : () => _submit(play: false),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(0, 48),
                    side: BorderSide(color: yb.line),
                    shape: RoundedRectangleBorder(borderRadius: fieldRadius),
                  ),
                  child: const Text('仅添加'),
                ),
                const SizedBox(width: YbSpace.x3),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _pasting ? null : () => _submit(play: true),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, 48),
                      shape: RoundedRectangleBorder(borderRadius: fieldRadius),
                    ),
                    icon: const Icon(Icons.play_arrow_rounded, size: 21),
                    label: const Text('播放'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
