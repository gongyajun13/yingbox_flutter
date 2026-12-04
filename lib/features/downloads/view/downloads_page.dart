import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:yingbox_core/yingbox_core.dart';

import '../../../app/providers.dart';
import '../../../core/theme/yb_theme.dart';
import '../state/download_providers.dart';
import 'download_queue_toast.dart';

enum _Action { pause, resume, up, down, dismiss, delete, restart }

extension on _Action {
  bool get isDestructive => this == _Action.delete || this == _Action.restart;

  String labelFor(YbDownloadTask task) => switch (this) {
    _Action.pause =>
      task.status == YbDownloadStatus.waiting ? '暂停排队' : '暂停下载',
    _Action.resume =>
      task.status == YbDownloadStatus.failed ? '重试下载' : '继续下载',
    _Action.up => '在队列中上移',
    _Action.down => '在队列中下移',
    _Action.dismiss => '移除记录（保留文件）',
    _Action.delete => task.finished ? '删除文件和记录' : '删除任务',
    _Action.restart => task.finished ? '删除旧文件并重新下载' : '从头下载',
  };
}

enum _BatchAction {
  pause('暂停'),
  resume('继续／重试'),
  dismiss('移除记录（保留文件）'),
  delete('删除任务和文件');

  const _BatchAction(this.label);

  final String label;

  bool appliesTo(YbDownloadTask task) => switch (this) {
    pause => task.active,
    resume => !task.active && !task.finished,
    dismiss => task.finished,
    delete => !task.active,
  };
}

class DownloadsPage extends ConsumerStatefulWidget {
  const DownloadsPage({super.key});

  @override
  ConsumerState<DownloadsPage> createState() => _DownloadsPageState();
}

class _DownloadsPageState extends ConsumerState<DownloadsPage> {
  final _busyTasks = <String>{};
  final _selected = <String>{};
  final _focusedTaskKey = GlobalKey();
  String? _focusedTaskId;
  Timer? _highlightTimer;
  bool _highlighted = false;
  bool _creating = false;
  bool _selecting = false;
  bool _batchBusy = false;

  @override
  void dispose() {
    _highlightTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return Scaffold(
        body: DecoratedBox(
          decoration: BoxDecoration(gradient: yb.page),
          child: Center(child: Text('下载功能目前仅在 Android 上可用', style: yb.bodyMuted)),
        ),
      );
    }
    final downloads = ref.watch(downloadsProvider);
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: yb.overlayStyle,
      child: Scaffold(
        body: DecoratedBox(
          decoration: BoxDecoration(gradient: yb.page),
          child: SafeArea(
            bottom: false,
            child: downloads.when(
              loading: () => Center(
                child: CircularProgressIndicator(color: yb.accent),
              ),
              error: (error, _) => Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('下载列表加载失败', style: yb.body),
                    const SizedBox(height: YbSpace.x3),
                    OutlinedButton(
                      onPressed: () => ref.invalidate(downloadsProvider),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: yb.accent,
                        side: BorderSide(
                          color: yb.accent.withValues(alpha: 0.5),
                        ),
                      ),
                      child: const Text('重试'),
                    ),
                  ],
                ),
              ),
              data: (snapshot) => _buildTasks(yb, snapshot),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTasks(YbPalette yb, YbDownloadSnapshot snapshot) {
    final selectable = snapshot.tasks
        .where((task) => !_busyTasks.contains(task.id))
        .toList();
    final selected = selectable
        .where((task) => _selected.contains(task.id))
        .toList();
    final allSelected =
        selectable.isNotEmpty && selected.length == selectable.length;
    return PopScope(
      canPop: !_selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _selecting && !_batchBusy) _toggleManagement();
      },
      child: Column(
        children: [
          Expanded(
            child: _DownloadView(
              yb: yb,
              snapshot: snapshot,
              busyTasks: _busyTasks,
              creating: _creating,
              selecting: _selecting,
              batchBusy: _batchBusy,
              selected: _selected,
              focusedTaskId: _focusedTaskId,
              focusedTaskKey: _focusedTaskKey,
              highlighted: _highlighted,
              onManage: _toggleManagement,
              onSelect: _toggleTask,
              onNewDownload: _newDownload,
              onShowSettings: _showSettings,
              onAction: _perform,
              onPlay: _play,
            ),
          ),
          if (_selecting)
            _DownloadBatchBar(
              yb: yb,
              selected: selected,
              busy: _batchBusy,
              allSelected: allSelected,
              onSelectAll: selectable.isEmpty
                  ? null
                  : () => setState(() {
                      _selected.clear();
                      if (!allSelected) {
                        _selected.addAll(selectable.map((task) => task.id));
                      }
                    }),
              onAction: (action) => _performBatch(action, selected),
            ),
        ],
      ),
    );
  }

  void _toggleManagement() {
    if (_batchBusy) return;
    setState(() {
      _selecting = !_selecting;
      _selected.clear();
    });
  }

  void _toggleTask(String id) {
    if (_batchBusy || _busyTasks.contains(id)) return;
    setState(() {
      _selecting = true;
      if (!_selected.remove(id)) _selected.add(id);
    });
  }

  Future<void> _performBatch(
    _BatchAction action,
    List<YbDownloadTask> selected,
  ) async {
    if (_batchBusy) return;
    final tasks = selected.where(action.appliesTo).toList();
    if (tasks.isEmpty) return;
    setState(() => _batchBusy = true);
    final handled = <String>{};
    try {
      switch (action) {
        case _BatchAction.pause:
        case _BatchAction.resume:
          final pause = action == _BatchAction.pause;
          if (pause) {
            // 先暂停排队任务，避免暂停活动任务释放槽位时把它们启动。
            final waiting = tasks
                .where((task) => task.status == YbDownloadStatus.waiting)
                .toList();
            tasks
              ..removeWhere((task) => task.status == YbDownloadStatus.waiting)
              ..insertAll(0, waiting);
          } else if (ref.read(downloadsProvider).value?.directory == null &&
              !await pickDownloadDirectory()) {
            return;
          }
          if (!mounted) return;
          final submit = pause ? YbDownloads.pause : YbDownloads.resume;
          for (final task in tasks) {
            try {
              await submit(task.id);
              handled.add(task.id);
            } on PlatformException {
              // 继续处理其余任务，最后按结果提示。
            }
          }
        case _BatchAction.dismiss:
          handled.addAll(
            await YbDownloads.dismissMany(tasks.map((task) => task.id)),
          );
        case _BatchAction.delete:
          final confirmed = await _confirmDanger(
            '删除 ${tasks.length} 项下载',
            '将删除这些下载记录，以及已保存的视频文件或未完成的下载进度。',
          );
          if (!confirmed || !mounted) return;
          final progress = ref.read(progressRepositoryProvider);
          handled.addAll(
            await YbDownloads.deleteMany(tasks.map((task) => task.id)),
          );
          for (final task in tasks) {
            if (task.finished && handled.contains(task.id)) {
              await progress.remove(task.uri);
            }
          }
      }
      final failed = tasks.length - handled.length;
      final summary = switch (action) {
        _BatchAction.pause => '已提交 ${handled.length} 项暂停',
        _BatchAction.resume => '已提交 ${handled.length} 项继续或重试',
        _BatchAction.dismiss => '已移除 ${handled.length} 条下载记录',
        _BatchAction.delete => '已删除 ${handled.length} 项下载',
      };
      _message(failed == 0 ? summary : '$summary，$failed 项未处理');
    } catch (error) {
      _showError(error);
    } finally {
      if (mounted) {
        setState(() {
          _selected.removeAll(handled);
          if (handled.isNotEmpty && _selected.isEmpty) _selecting = false;
          _batchBusy = false;
        });
      }
    }
  }

  Future<void> _newDownload() async {
    setState(() => _creating = true);
    try {
      final input = await showDialog<(String, String)>(
        context: context,
        builder: (_) => const _NewDownloadDialog(),
      );
      if (input == null || !mounted) return;
      final result = await enqueueVideoDownload(
        input.$1,
        input.$2,
        isActive: () => mounted,
      );
      if (!mounted || result == null) return;
      if (result.alreadyExists) {
        DownloadQueueToast.showExisting(context);
        await _focusTask(result.taskId);
      } else {
        DownloadQueueToast.show(context);
      }
    } catch (error) {
      _showError(error);
    } finally {
      if (mounted) setState(() => _creating = false);
    }
  }

  Future<void> _focusTask(String taskId) async {
    _highlightTimer?.cancel();
    setState(() {
      _focusedTaskId = taskId;
      _highlighted = true;
    });

    await WidgetsBinding.instance.endOfFrame;
    final target = _focusedTaskKey.currentContext;
    if (!mounted || target == null || !target.mounted) return;
    await Scrollable.ensureVisible(
      target,
      alignment: 0.25,
      duration: const Duration(milliseconds: 350),
      curve: Curves.easeOutCubic,
    );

    if (!mounted) return;
    // 前面的惰性列表在滚动中可能修正估算高度，到达后再按实际位置对齐。
    final currentTarget = _focusedTaskKey.currentContext;
    if (currentTarget != null && currentTarget.mounted) {
      await Scrollable.ensureVisible(currentTarget, alignment: 0.25);
    }
    if (!mounted) return;
    _highlightTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _highlighted = false);
    });
  }

  Future<void> _showSettings() => showModalBottomSheet<void>(
    context: context,
    useRootNavigator: true,
    backgroundColor: Colors.transparent,
    builder: (_) => const _SettingsSheet(),
  );

  Future<void> _perform(YbDownloadTask task, _Action action) async {
    if (_busyTasks.contains(task.id)) return;
    setState(() => _busyTasks.add(task.id));
    try {
      final confirmation = switch (action) {
        _Action.delete =>
          task.finished ? '将删除保存的文件和这条下载记录。' : '将删除这条下载记录和已有的下载进度。',
        _Action.restart =>
          task.finished ? '将删除已保存的文件，然后从头下载。' : '将清除已有的下载进度，然后从头下载。',
        _ => null,
      };
      if (confirmation != null) {
        final proceed = await _confirmDanger(
          action.labelFor(task),
          confirmation,
        );
        if (proceed != true || !mounted) return;
      }
      if (action == _Action.resume || action == _Action.restart) {
        if (ref.read(downloadsProvider).value?.directory == null &&
            !await pickDownloadDirectory()) {
          return;
        }
      }
      final progress = action == _Action.delete && task.finished
          ? ref.read(progressRepositoryProvider)
          : null;
      await switch (action) {
        _Action.pause => YbDownloads.pause(task.id),
        _Action.resume => YbDownloads.resume(task.id),
        _Action.up => YbDownloads.move(task.id, -1),
        _Action.down => YbDownloads.move(task.id, 1),
        _Action.dismiss => YbDownloads.dismiss(task.id),
        _Action.delete => YbDownloads.delete(task.id),
        _Action.restart => YbDownloads.restart(task.id),
      };
      await progress?.remove(task.uri);
    } catch (error) {
      _showError(error);
    } finally {
      if (mounted) setState(() => _busyTasks.remove(task.id));
    }
  }

  Future<bool> _confirmDanger(String title, String message) async {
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
          title: Text(title, style: yb.section),
          content: Text(message, style: yb.bodyMuted),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('返回'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: yb.danger,
                foregroundColor: yb.onAccent,
              ),
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(title),
            ),
          ],
        );
      },
    );
    return confirmed ?? false;
  }

  void _play(YbDownloadTask task) {
    context.push(
      Uri(
        path: '/player',
        queryParameters: {
          'uri': task.uri,
          'title': task.name,
          'id': task.videoId,
        },
      ).toString(),
    );
  }

  void _showError(Object error) => _message(switch (error) {
    PlatformException(:final message) => message ?? '下载操作失败',
    YbMediaException(:final message) => message ?? '无法选择下载目录',
    _ => '下载操作失败',
  });

  void _message(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }
}

// ---------------------------------------------------------------------------
// 主体：头部 + 分组任务列表
// ---------------------------------------------------------------------------

class _DownloadView extends StatelessWidget {
  const _DownloadView({
    required this.yb,
    required this.snapshot,
    required this.busyTasks,
    required this.creating,
    required this.selecting,
    required this.batchBusy,
    required this.selected,
    required this.focusedTaskId,
    required this.focusedTaskKey,
    required this.highlighted,
    required this.onManage,
    required this.onSelect,
    required this.onNewDownload,
    required this.onShowSettings,
    required this.onAction,
    required this.onPlay,
  });

  final YbPalette yb;
  final YbDownloadSnapshot snapshot;
  final Set<String> busyTasks;
  final bool creating;
  final bool selecting;
  final bool batchBusy;
  final Set<String> selected;
  final String? focusedTaskId;
  final GlobalKey focusedTaskKey;
  final bool highlighted;
  final VoidCallback onManage;
  final ValueChanged<String> onSelect;
  final VoidCallback onNewDownload;
  final VoidCallback onShowSettings;
  final void Function(YbDownloadTask task, _Action action) onAction;
  final void Function(YbDownloadTask task) onPlay;

  @override
  Widget build(BuildContext context) {
    final tasks = snapshot.tasks;
    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(
          child: _Header(
            yb: yb,
            tasks: tasks,
            canCreate: !creating,
            selecting: selecting,
            onManage: batchBusy ? null : onManage,
            onNewDownload: onNewDownload,
            onShowSettings: onShowSettings,
          ),
        ),
        if (tasks.isEmpty)
          const SliverFillRemaining(
            hasScrollBody: false,
            child: _EmptyView(),
          )
        else ...[
          ..._groupedSlivers(tasks),
          const SliverToBoxAdapter(child: SizedBox(height: 96)),
        ],
      ],
    );
  }

  List<Widget> _groupedSlivers(List<YbDownloadTask> tasks) {
    final waiting = tasks.where(
      (task) => task.status == YbDownloadStatus.waiting,
    );
    final groups = [
      tasks.where((task) => task.status == YbDownloadStatus.running).toList()
        ..addAll(waiting),
      tasks.where((task) => !task.active && !task.finished).toList(),
      tasks.reversed.where((task) => task.finished).toList(),
    ];
    final waitingIds = waiting.map((task) => task.id).toList();
    return [
      for (final (index, group) in groups.indexed)
        if (group.isNotEmpty) ...[
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                YbSpace.x5,
                YbSpace.x4,
                YbSpace.x5,
                YbSpace.x2,
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Text(['下载中', '已停止', '已完成'][index], style: yb.section),
                  const SizedBox(width: YbSpace.x2),
                  Text('${group.length} 项', style: yb.caption),
                ],
              ),
            ),
          ),
          ..._taskSlivers(index, group, waitingIds),
        ],
    ];
  }

  List<Widget> _taskSlivers(
    int groupIndex,
    List<YbDownloadTask> tasks,
    List<String> waitingIds,
  ) {
    final focusIndex = tasks.indexWhere((task) => task.id == focusedTaskId);
    const padding = EdgeInsets.symmetric(horizontal: YbSpace.x5);

    Widget tile(YbDownloadTask task, {bool focused = false}) {
      final queueIndex = waitingIds.indexOf(task.id);
      return _DownloadTile(
        key: focused ? focusedTaskKey : ValueKey(task.id),
        yb: yb,
        task: task,
        onlyWifi: snapshot.onlyWifi,
        canMoveUp: queueIndex > 0,
        canMoveDown: queueIndex >= 0 && queueIndex < waitingIds.length - 1,
        busy: batchBusy || busyTasks.contains(task.id),
        selecting: selecting,
        selected: selected.contains(task.id),
        highlighted: focused && highlighted,
        onSelect: () => onSelect(task.id),
        onAction: (action) => onAction(task, action),
        onPlay: () => onPlay(task),
      );
    }

    Widget rows(int start, int end) => SliverPadding(
      key: ValueKey((groupIndex, start)),
      padding: padding,
      sliver: SliverList.builder(
        itemCount: end - start,
        itemBuilder: (context, index) => tile(tasks[start + index]),
      ),
    );

    if (focusIndex < 0) return [rows(0, tasks.length)];
    // 单独挂载定位目标，保证它在视口外也能拿到位置，其余卡片仍按需构建。
    return [
      if (focusIndex > 0) rows(0, focusIndex),
      SliverPadding(
        padding: padding,
        sliver: SliverToBoxAdapter(child: tile(tasks[focusIndex], focused: true)),
      ),
      if (focusIndex + 1 < tasks.length) rows(focusIndex + 1, tasks.length),
    ];
  }
}

// ---------------------------------------------------------------------------
// 头部：大标题 + 金线状态行 + 设置 / 新建下载
// ---------------------------------------------------------------------------

class _Header extends StatelessWidget {
  const _Header({
    required this.yb,
    required this.tasks,
    required this.canCreate,
    required this.selecting,
    required this.onManage,
    required this.onNewDownload,
    required this.onShowSettings,
  });

  final YbPalette yb;
  final List<YbDownloadTask> tasks;
  final bool canCreate;
  final bool selecting;
  final VoidCallback? onManage;
  final VoidCallback onNewDownload;
  final VoidCallback onShowSettings;

  String get _statusLine {
    if (tasks.isEmpty) return '下载柜空空如也';
    final running = tasks
        .where((task) => task.status == YbDownloadStatus.running)
        .length;
    final waiting = tasks
        .where((task) => task.status == YbDownloadStatus.waiting)
        .length;
    final finished = tasks.where((task) => task.finished).length;
    final stopped = tasks.length - running - waiting - finished;
    return [
      if (running > 0) '下载中 $running',
      if (waiting > 0) '排队 $waiting',
      if (stopped > 0) '停止 $stopped',
      '已完成 $finished',
    ].join(' · ');
  }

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
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('下载', style: yb.display),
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
                          child: Text(_statusLine, style: yb.eyebrow),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: YbSpace.x2),
              if (tasks.isNotEmpty || selecting)
                TextButton(
                  onPressed: onManage,
                  child: Text(selecting ? '完成' : '管理'),
                ),
              if (!selecting)
                _GlassIconButton(
                  yb: yb,
                  icon: Icons.settings_outlined,
                  tooltip: '下载设置',
                  onTap: onShowSettings,
                ),
            ],
          ),
          if (!selecting) ...[
            const SizedBox(height: YbSpace.x3),
            _NewDownloadButton(yb: yb, enabled: canCreate, onTap: onNewDownload),
          ],
        ],
      ),
    );
  }
}

/// 添加下载主入口：与在线页“添加视频链接”同款的暖金渐变按钮
class _NewDownloadButton extends StatelessWidget {
  const _NewDownloadButton({
    required this.yb,
    required this.enabled,
    required this.onTap,
  });

  final YbPalette yb;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Opacity(
      opacity: enabled ? 1 : 0.55,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: enabled ? onTap : null,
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
                Icon(Icons.add_rounded, size: 20, color: yb.ink),
                const SizedBox(width: YbSpace.x2),
                Expanded(
                  child: Text(
                    '新建下载',
                    style: yb.body.copyWith(
                      color: yb.ink,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Text(
                  'MP4 · M3U8',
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
// 任务卡：徽标（进度环）+ 标题 + 状态行 + 金线进度
// ---------------------------------------------------------------------------

class _DownloadTile extends StatelessWidget {
  const _DownloadTile({
    super.key,
    required this.yb,
    required this.task,
    required this.onlyWifi,
    required this.canMoveUp,
    required this.canMoveDown,
    required this.busy,
    required this.selecting,
    required this.selected,
    required this.highlighted,
    required this.onSelect,
    required this.onAction,
    required this.onPlay,
  });

  final YbPalette yb;
  final YbDownloadTask task;
  final bool onlyWifi;
  final bool canMoveUp;
  final bool canMoveDown;
  final bool busy;
  final bool selecting;
  final bool selected;
  final bool highlighted;
  final VoidCallback onSelect;
  final ValueChanged<_Action> onAction;
  final VoidCallback onPlay;

  String get _statusText => switch (task.status) {
    YbDownloadStatus.waiting => onlyWifi ? '排队中 · 仅 Wi-Fi' : '排队中',
    YbDownloadStatus.running => task.merging ? '合并分片' : '正在下载',
    YbDownloadStatus.paused => '已暂停',
    YbDownloadStatus.cancelled => '已取消',
    YbDownloadStatus.failed => '下载失败',
    YbDownloadStatus.done => '已保存到媒体库',
  };

  Color get _statusColor => switch (task.status) {
    YbDownloadStatus.running => yb.accent,
    YbDownloadStatus.failed => yb.danger,
    _ => yb.textMuted,
  };

  String get _detailText {
    if (task.merging && task.progress != null) {
      return '${(task.progress! * 100).round()}%';
    }
    if (task.finished) return _bytes(task.downloaded);
    if (task.downloaded > 0 || task.total > 0) {
      return '${_bytes(task.downloaded)}${task.total > 0 ? ' / ${_bytes(task.total)}' : ''}';
    }
    return '';
  }

  (_Action, IconData)? get _primaryAction => switch (task.status) {
    YbDownloadStatus.running => (_Action.pause, Icons.pause_rounded),
    YbDownloadStatus.paused ||
    YbDownloadStatus.cancelled => (_Action.resume, Icons.play_arrow_rounded),
    YbDownloadStatus.failed => (_Action.resume, Icons.refresh_rounded),
    YbDownloadStatus.waiting || YbDownloadStatus.done => null,
  };

  List<_Action> get _menuActions => [
    if (task.status == YbDownloadStatus.waiting) _Action.pause,
    if (canMoveUp) _Action.up,
    if (canMoveDown) _Action.down,
    if (task.finished) _Action.dismiss,
    if (!task.active) ...[_Action.restart, _Action.delete],
  ];

  @override
  Widget build(BuildContext context) {
    final primaryAction = _primaryAction;
    final menuActions = _menuActions;
    final showBar =
        task.status == YbDownloadStatus.running ||
        (!task.finished && task.progress != null);
    return Padding(
      padding: const EdgeInsets.only(bottom: YbSpace.x3),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: busy
              ? null
              : selecting
              ? onSelect
              : task.finished
              ? onPlay
              : null,
          onLongPress: busy || selecting ? null : onSelect,
          borderRadius: BorderRadius.circular(YbRadius.tile),
          child: Ink(
            decoration: BoxDecoration(
              color: highlighted
                  ? Color.alphaBlend(yb.accent.withValues(alpha: 0.14), yb.surface)
                  : yb.surface.withValues(alpha: 0.72),
              borderRadius: BorderRadius.circular(YbRadius.tile),
              border: Border.all(
                color: highlighted || (selected && selecting)
                    ? yb.accent
                    : yb.line,
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                YbSpace.x4,
                YbSpace.x3,
                YbSpace.x1,
                YbSpace.x3,
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  _TaskBadge(yb: yb, task: task),
                  const SizedBox(width: YbSpace.x3),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          task.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: yb.body.copyWith(fontWeight: FontWeight.w500),
                        ),
                        const SizedBox(height: YbSpace.x1),
                        Text.rich(
                          TextSpan(
                            text: _statusText,
                            style: yb.caption.copyWith(
                              fontSize: 12,
                              color: _statusColor,
                              fontWeight: FontWeight.w600,
                            ),
                            children: [
                              if (_detailText.isNotEmpty)
                                TextSpan(
                                  text: '  ·  $_detailText'
                                      '${_speedSuffix()}',
                                  style: yb.caption.copyWith(
                                    fontSize: 12,
                                    color: yb.textMuted,
                                    fontWeight: FontWeight.w400,
                                    fontFeatures: [FontFeature.tabularFigures()],
                                  ),
                                ),
                            ],
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (showBar) ...[
                          const SizedBox(height: YbSpace.x2 + 2),
                          _HairlineProgress(
                            yb: yb,
                            value: (task.progress ?? 0).clamp(0.0, 1.0),
                            dot: task.status == YbDownloadStatus.running,
                          ),
                        ],
                        if (task.status == YbDownloadStatus.failed &&
                            task.error.isNotEmpty) ...[
                          const SizedBox(height: YbSpace.x1),
                          Text(
                            task.error,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: yb.caption.copyWith(
                              color: yb.danger.withValues(alpha: 0.85),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(width: YbSpace.x1),
                  if (selecting)
                    Checkbox(
                      value: selected,
                      semanticLabel: task.name,
                      activeColor: yb.accent,
                      checkColor: yb.onAccent,
                      onChanged: busy ? null : (_) => onSelect(),
                    )
                  else if (primaryAction case (final action, final icon))
                    IconButton(
                      onPressed: busy ? null : () => onAction(action),
                      tooltip: action.labelFor(task),
                      color: yb.accent,
                      icon: Icon(icon),
                    ),
                  if (!selecting && menuActions.isNotEmpty)
                    PopupMenuButton<_Action>(
                      enabled: !busy,
                      tooltip: '任务操作',
                      color: yb.surfaceAlt,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(YbRadius.field),
                        side: BorderSide(color: yb.line),
                      ),
                      onSelected: onAction,
                      itemBuilder: (_) => [
                        for (final action in menuActions)
                          PopupMenuItem(
                            value: action,
                            child: Text(
                              action.labelFor(task),
                              style: action.isDestructive
                                  ? yb.body.copyWith(color: yb.danger)
                                  : yb.body,
                            ),
                          ),
                      ],
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  String _speedSuffix() {
    if (task.status == YbDownloadStatus.running && task.speed > 0) {
      return '  ·  ${_bytes(task.speed)}/s';
    }
    return '';
  }
}

/// 44px 徽标：完成态是金色播放圆，运行态是暖金进度环，其余是中性文件圆
class _DownloadBatchBar extends StatelessWidget {
  const _DownloadBatchBar({
    required this.yb,
    required this.selected,
    required this.busy,
    required this.allSelected,
    required this.onSelectAll,
    required this.onAction,
  });

  final YbPalette yb;
  final List<YbDownloadTask> selected;
  final bool busy;
  final bool allSelected;
  final VoidCallback? onSelectAll;
  final ValueChanged<_BatchAction> onAction;

  @override
  Widget build(BuildContext context) {
    final counts = {
      for (final action in _BatchAction.values)
        action: selected.where(action.appliesTo).length,
    };
    return DecoratedBox(
      decoration: BoxDecoration(
        color: yb.surface,
        border: Border(top: BorderSide(color: yb.line)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: YbSpace.x4,
            vertical: YbSpace.x2,
          ),
          child: Row(
            children: [
              TextButton(
                onPressed: busy ? null : onSelectAll,
                child: Text(allSelected ? '取消全选' : '全选'),
              ),
              Expanded(
                child: Text('已选 ${selected.length} 项', style: yb.bodyMuted),
              ),
              PopupMenuButton<_BatchAction>(
                enabled: !busy && selected.isNotEmpty,
                tooltip: '批量操作',
                color: yb.surfaceAlt,
                onSelected: onAction,
                itemBuilder: (_) => [
                  for (final entry in counts.entries)
                    if (entry.value > 0)
                      PopupMenuItem(
                        value: entry.key,
                        child: Text(
                          '${entry.key.label}（${entry.value}）',
                          style: entry.key == _BatchAction.delete
                              ? yb.body.copyWith(color: yb.danger)
                              : yb.body,
                        ),
                      ),
                ],
                child: Padding(
                  padding: const EdgeInsets.all(YbSpace.x3),
                  child: Text(
                    busy ? '处理中…' : '批量操作',
                    style: yb.body.copyWith(
                      color: !busy && selected.isNotEmpty
                          ? yb.accent
                          : yb.textMuted,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TaskBadge extends StatelessWidget {
  const _TaskBadge({required this.yb, required this.task});

  final YbPalette yb;
  final YbDownloadTask task;

  @override
  Widget build(BuildContext context) {
    final finished = task.finished;
    final failed = task.status == YbDownloadStatus.failed;
    final progress = finished ? null : (task.progress ?? 0).clamp(0.0, 1.0);
    final showRing = !finished && (task.progress != null || task.active);
    final tint = finished
        ? yb.accent.withValues(alpha: 0.12)
        : failed
        ? yb.danger.withValues(alpha: 0.10)
        : yb.surfaceAlt;
    final outline = finished
        ? yb.accent.withValues(alpha: 0.35)
        : failed
        ? yb.danger.withValues(alpha: 0.30)
        : yb.line;
    final icon = finished
        ? Icon(Icons.play_arrow_rounded, size: 24, color: yb.accent)
        : failed
        ? Icon(Icons.error_outline_rounded, size: 20, color: yb.danger)
        : Icon(Icons.video_file_outlined, size: 20, color: yb.textMuted);
    return SizedBox(
      width: 44,
      height: 44,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Container(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: tint,
              border: Border.all(color: outline, width: 0.8),
            ),
          ),
          if (showRing)
            CustomPaint(
              painter: _RingPainter(
                yb: yb,
                progress: progress ?? 0,
              ),
            ),
          Center(child: icon),
        ],
      ),
    );
  }
}

/// 暖金进度环：细轨 + 圆头弧线
class _RingPainter extends CustomPainter {
  const _RingPainter({required this.yb, required this.progress});

  final YbPalette yb;
  final double progress;

  @override
  void paint(Canvas canvas, Size size) {
    const stroke = 2.4;
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.width / 2 - stroke;
    final rect = Rect.fromCircle(center: center, radius: radius);
    final track = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..color = yb.line;
    canvas.drawCircle(center, radius, track);
    if (progress <= 0) return;
    final arc = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..color = yb.accent;
    canvas.drawArc(rect, -3.14159 / 2, 6.28318 * progress, false, arc);
  }

  @override
  bool shouldRepaint(_RingPainter oldDelegate) =>
      oldDelegate.progress != progress || oldDelegate.yb != yb;
}

/// 2px 暖金细线进度 + 尾部光点（与首页继续观看卡同款）
class _HairlineProgress extends StatelessWidget {
  const _HairlineProgress({
    required this.yb,
    required this.value,
    required this.dot,
  });

  final YbPalette yb;
  final double value;
  final bool dot;

  @override
  Widget build(BuildContext context) {
    final track = yb.text.withValues(alpha: 0.18);
    return LayoutBuilder(
      builder: (context, c) {
        final w = c.maxWidth;
        return SizedBox(
          height: 6,
          child: Stack(
            alignment: Alignment.centerLeft,
            clipBehavior: Clip.none,
            children: [
              Container(
                height: 2,
                decoration: BoxDecoration(
                  color: track,
                  borderRadius: BorderRadius.circular(1),
                ),
              ),
              Container(
                width: (w * value).clamp(2, w),
                height: 2,
                decoration: BoxDecoration(
                  gradient: yb.goldLine,
                  borderRadius: BorderRadius.circular(1),
                ),
              ),
              if (dot)
                Positioned(
                  left: (w * value).clamp(0, w) - 3,
                  child: Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: yb.accent,
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: yb.accent.withValues(alpha: 0.55),
                          blurRadius: 8,
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// 空态
// ---------------------------------------------------------------------------

class _EmptyView extends StatelessWidget {
  const _EmptyView();

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: YbSpace.x6),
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
                Icons.download_for_offline_outlined,
                size: 30,
                color: yb.accent.withValues(alpha: 0.9),
              ),
            ),
            const SizedBox(height: YbSpace.x4),
            Text('下载柜还是空的', style: yb.body),
            const SizedBox(height: YbSpace.x1),
            Text(
              '添加 HTTPS 视频直链或 HLS 地址，离线也能看',
              textAlign: TextAlign.center,
              style: yb.caption,
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 设置底部弹层
// ---------------------------------------------------------------------------

class _SettingsSheet extends ConsumerWidget {
  const _SettingsSheet();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final snapshot = ref.watch(downloadsProvider).value;
    if (snapshot == null) return const SizedBox.shrink();
    final yb = context.yb;
    Future<void> setting(Future<void> Function() operation) async {
      try {
        await operation();
      } catch (error) {
        if (!context.mounted) return;
        final message = switch (error) {
          PlatformException(:final message) => message ?? '下载操作失败',
          YbMediaException(:final message) => message ?? '无法选择下载目录',
          _ => '下载操作失败',
        };
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(message)));
      }
    }

    return SafeArea(
      top: false,
      child: Container(
        decoration: BoxDecoration(
          color: yb.surface,
          borderRadius: const BorderRadius.vertical(
            top: Radius.circular(YbRadius.sheet),
          ),
          border: Border.all(color: yb.line, width: 0.8),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                YbSpace.x5,
                YbSpace.x5,
                YbSpace.x2,
                YbSpace.x1,
              ),
              child: Row(
                children: [
                  Semantics(
                    header: true,
                    child: Text('下载设置', style: yb.section),
                  ),
                  const Spacer(),
                  IconButton(
                    tooltip: '关闭',
                    color: yb.textMuted,
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded, size: 20),
                  ),
                ],
              ),
            ),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(
                  YbSpace.x5,
                  YbSpace.x2,
                  YbSpace.x5,
                  YbSpace.x5,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _DirectoryRow(
                      yb: yb,
                      directory: snapshot.directory,
                      onTap: () => setting(pickDownloadDirectory),
                    ),
                    const SizedBox(height: YbSpace.x3),
                    _SwitchRow(
                      yb: yb,
                      title: '仅 Wi-Fi 下载',
                      subtitle: '使用 Wi-Fi 或其他不计费的网络',
                      value: snapshot.onlyWifi,
                      onChanged: (value) =>
                          setting(() => YbDownloads.setWifi(value)),
                    ),
                    _SwitchRow(
                      yb: yb,
                      title: '下载通知',
                      value: snapshot.notifications,
                      onChanged: (value) =>
                          setting(() => YbDownloads.setNotifications(value)),
                    ),
                    if (snapshot.notifications && !snapshot.notificationsAllowed)
                      Padding(
                        padding: const EdgeInsets.only(top: YbSpace.x3),
                        child: _DirectoryRow(
                          yb: yb,
                          label: '授权系统通知',
                          icon: Icons.notifications_outlined,
                          onTap: () => setting(YbDownloads.requestNotifications),
                        ),
                      ),
                    const SizedBox(height: YbSpace.x3),
                    _ConcurrencyRow(
                      yb: yb,
                      value: snapshot.concurrency,
                      onChanged: (value) =>
                          setting(() => YbDownloads.setConcurrency(value)),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 弹层里的行容器：surfaceAlt 圆角底
class _DirectoryRow extends StatelessWidget {
  const _DirectoryRow({
    required this.yb,
    this.label,
    this.directory,
    this.icon = Icons.folder_open_outlined,
    required this.onTap,
  });

  final YbPalette yb;
  final String? label;
  final String? directory;
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final path = directory ?? '尚未选择';
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(YbRadius.field),
        child: Ink(
          padding: const EdgeInsets.symmetric(
            horizontal: YbSpace.x3,
            vertical: YbSpace.x3,
          ),
          decoration: BoxDecoration(
            color: yb.surfaceAlt,
            borderRadius: BorderRadius.circular(YbRadius.field),
            border: Border.all(color: yb.line, width: 0.8),
          ),
          child: Row(
            children: [
              Icon(icon, size: 20, color: yb.accent),
              const SizedBox(width: YbSpace.x3),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label ?? '保存目录',
                      style: yb.bodyMuted.copyWith(fontSize: 12),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      path,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: yb.body.copyWith(fontSize: 13.5),
                    ),
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: yb.textMuted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SwitchRow extends StatelessWidget {
  const _SwitchRow({
    required this.yb,
    required this.title,
    required this.value,
    required this.onChanged,
    this.subtitle,
  });

  final YbPalette yb;
  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: YbSpace.x2),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: yb.body),
                if (subtitle != null) ...[
                  const SizedBox(height: 2),
                  Text(subtitle!, style: yb.caption),
                ],
              ],
            ),
          ),
          const SizedBox(width: YbSpace.x3),
          Switch(
            value: value,
            activeThumbColor: yb.accent,
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }
}

class _ConcurrencyRow extends StatelessWidget {
  const _ConcurrencyRow({
    required this.yb,
    required this.value,
    required this.onChanged,
  });

  final YbPalette yb;
  final int value;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: YbSpace.x3,
        vertical: YbSpace.x3,
      ),
      decoration: BoxDecoration(
        color: yb.surfaceAlt,
        borderRadius: BorderRadius.circular(YbRadius.field),
        border: Border.all(color: yb.line, width: 0.8),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('同时下载', style: yb.body),
                const SizedBox(height: 2),
                Text('同时进行的任务数', style: yb.caption),
              ],
            ),
          ),
          const SizedBox(width: YbSpace.x3),
          SegmentedButton<int>(
            showSelectedIcon: false,
            style: ButtonStyle(
              visualDensity: VisualDensity.compact,
              side: WidgetStatePropertyAll(
                BorderSide(color: yb.line, width: 0.8),
              ),
              backgroundColor: WidgetStateProperty.resolveWith((states) {
                return states.contains(WidgetState.selected)
                    ? yb.accent.withValues(alpha: 0.18)
                    : Colors.transparent;
              }),
              foregroundColor: WidgetStateProperty.resolveWith((states) {
                return states.contains(WidgetState.selected)
                    ? yb.accent
                    : yb.textMuted;
              }),
            ),
            segments: const [
              ButtonSegment(value: 1, label: Text('1 项')),
              ButtonSegment(value: 2, label: Text('2 项')),
            ],
            selected: {value},
            onSelectionChanged: (selection) => onChanged(selection.single),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 新建下载弹窗（沿用原有校验交互）
// ---------------------------------------------------------------------------

class _NewDownloadDialog extends StatefulWidget {
  const _NewDownloadDialog();

  @override
  State<_NewDownloadDialog> createState() => _NewDownloadDialogState();
}

class _NewDownloadDialogState extends State<_NewDownloadDialog> {
  final _form = GlobalKey<FormState>();
  final _url = TextEditingController();
  final _title = TextEditingController();
  bool _pasting = false;

  /// 粘贴动作的即时反馈：剪贴板为空 / 读取失败 / 链接校验不过（合法时为 null 不展示）
  String? _pasteFeedback;

  @override
  void dispose() {
    _url.dispose();
    _title.dispose();
    super.dispose();
  }

  String? _linkError(String text) {
    final uri = Uri.tryParse(text);
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) {
      return '请输入有效的 HTTPS 视频链接';
    }
    if (uri.path.toLowerCase().endsWith('.mpd')) {
      return '请选择视频直链或 HLS 链接';
    }
    return null;
  }

  Future<void> _paste() async {
    if (_pasting) return;
    final initialText = _url.text;
    setState(() => _pasting = true);
    try {
      final text = (await Clipboard.getData(
        Clipboard.kTextPlain,
      ))?.text?.trim();
      if (!mounted || _url.text != initialText) return;
      if (text == null || text.isEmpty) {
        setState(() => _pasteFeedback = '剪贴板里没有文本');
        return;
      }
      _url.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
      if (!mounted) return;
      setState(() => _pasteFeedback = _linkError(text));
    } on PlatformException {
      if (mounted) setState(() => _pasteFeedback = '无法读取剪贴板，可手动输入链接');
    } finally {
      if (mounted) setState(() => _pasting = false);
    }
  }

  void _submit() {
    if (_form.currentState!.validate()) {
      Navigator.pop(context, (_url.text.trim(), _title.text.trim()));
    }
  }

  OutlineInputBorder _border(Color color) => OutlineInputBorder(
    borderRadius: BorderRadius.circular(YbRadius.field),
    borderSide: BorderSide(color: color),
  );

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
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
        child: Form(
          key: _form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text('新建下载', style: yb.section),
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
              TextFormField(
                controller: _url,
                autofocus: true,
                keyboardType: TextInputType.url,
                textInputAction: TextInputAction.next,
                autocorrect: false,
                enableSuggestions: false,
                style: yb.body,
                cursorColor: yb.accent,
                decoration: InputDecoration(
                  labelText: 'HTTPS 视频链接',
                  floatingLabelBehavior: FloatingLabelBehavior.never,
                  prefixIcon: Icon(Icons.link_rounded, color: yb.textMuted),
                  filled: true,
                  fillColor: yb.surfaceAlt,
                  enabledBorder: _border(yb.line),
                  focusedBorder: _border(yb.accent),
                  errorBorder: _border(yb.danger),
                  focusedErrorBorder: _border(yb.danger),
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
                  if (_pasteFeedback != null) {
                    setState(() => _pasteFeedback = null);
                  }
                },
                validator: (value) => _linkError(value?.trim() ?? ''),
              ),
              if (_pasteFeedback != null) ...[
                const SizedBox(height: YbSpace.x1),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    _pasteFeedback!,
                    style: yb.caption.copyWith(color: yb.danger),
                  ),
                ),
              ],
              const SizedBox(height: YbSpace.x3),
              TextFormField(
                controller: _title,
                textInputAction: TextInputAction.done,
                style: yb.body,
                cursorColor: yb.accent,
                decoration: InputDecoration(
                  labelText: '文件名（可选）',
                  floatingLabelBehavior: FloatingLabelBehavior.never,
                  prefixIcon: Icon(
                    Icons.movie_creation_outlined,
                    color: yb.textMuted,
                  ),
                  filled: true,
                  fillColor: yb.surfaceAlt,
                  enabledBorder: _border(yb.line),
                  focusedBorder: _border(yb.accent),
                  contentPadding: const EdgeInsets.symmetric(
                    vertical: YbSpace.x4,
                  ),
                ),
                onFieldSubmitted: (_) => _submit(),
              ),
              const SizedBox(height: YbSpace.x5),
              Row(
                children: [
                  OutlinedButton(
                    onPressed: () => Navigator.pop(context),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(0, 48),
                      side: BorderSide(color: yb.line),
                      foregroundColor: yb.textMuted,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(YbRadius.field),
                      ),
                    ),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: YbSpace.x3),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _submit,
                      style: FilledButton.styleFrom(
                        backgroundColor: yb.accent,
                        foregroundColor: yb.onAccent,
                        minimumSize: const Size(0, 48),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(YbRadius.field),
                        ),
                      ),
                      icon: const Icon(Icons.download_rounded, size: 20),
                      label: const Text('开始下载'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

String _bytes(int bytes) {
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var unit = 0;
  var amount = bytes.toDouble();
  while (amount >= 1024 && unit < units.length - 1) {
    amount /= 1024;
    unit++;
  }
  return '${amount.toStringAsFixed(unit == 0 ? 0 : 1)} ${units[unit]}';
}
