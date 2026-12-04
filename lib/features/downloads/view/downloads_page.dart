import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:yingbox_core/yingbox_core.dart';

import '../../../app/providers.dart';
import '../state/download_providers.dart';
import 'download_queue_toast.dart';

enum _Action { pause, resume, cancel, up, down, dismiss, delete, restart }

extension on _Action {
  String get label => switch (this) {
    _Action.pause => '暂停',
    _Action.resume => '继续',
    _Action.cancel => '取消下载',
    _Action.up => '在队列中上移',
    _Action.down => '在队列中下移',
    _Action.dismiss => '移除记录',
    _Action.delete => '删除文件和记录',
    _Action.restart => '重新下载',
  };
}

class DownloadsPage extends ConsumerStatefulWidget {
  const DownloadsPage({super.key});

  @override
  ConsumerState<DownloadsPage> createState() => _DownloadsPageState();
}

class _DownloadsPageState extends ConsumerState<DownloadsPage> {
  final _busyTasks = <String>{};
  bool _creating = false;

  @override
  Widget build(BuildContext context) {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return const Center(child: Text('下载功能目前仅在 Android 上可用'));
    }
    final downloads = ref.watch(downloadsProvider);
    return Scaffold(
      appBar: AppBar(
        title: const Text('下载'),
        actions: [
          TextButton.icon(
            icon: const Icon(Icons.add_rounded),
            label: const Text('新建下载'),
            onPressed: downloads.hasValue && !_creating ? _newDownload : null,
          ),
          IconButton(
            tooltip: '下载设置',
            icon: const Icon(Icons.settings_outlined),
            onPressed: downloads.hasValue ? _showSettings : null,
          ),
        ],
      ),
      body: downloads.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, _) => Center(
          child: TextButton(
            onPressed: () => ref.invalidate(downloadsProvider),
            child: const Text('下载列表加载失败，点此重试'),
          ),
        ),
        data: (snapshot) => _buildList(snapshot),
      ),
    );
  }

  Widget _buildList(YbDownloadSnapshot snapshot) {
    final tasks = snapshot.tasks;
    if (tasks.isEmpty) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.download_for_offline_outlined, size: 48),
            SizedBox(height: 12),
            Text('暂无下载'),
            SizedBox(height: 4),
            Text('添加 HTTPS 视频直链或 HLS 地址'),
          ],
        ),
      );
    }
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
    return CustomScrollView(
      slivers: [
        for (final (index, group) in groups.indexed)
          if (group.isNotEmpty) ...[
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
                child: Text(
                  ['下载中', '已停止', '已完成'][index],
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
            ),
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              sliver: SliverList.builder(
                itemCount: group.length,
                itemBuilder: (context, row) {
                  final task = group[row];
                  final queueIndex = waitingIds.indexOf(task.id);
                  return _DownloadTile(
                    key: ValueKey(task.id),
                    task: task,
                    onlyWifi: snapshot.onlyWifi,
                    canMoveUp: queueIndex > 0,
                    canMoveDown:
                        queueIndex >= 0 && queueIndex < waitingIds.length - 1,
                    busy: _busyTasks.contains(task.id),
                    onAction: (action) => _perform(task, action),
                    onPlay: () => _play(task),
                  );
                },
              ),
            ),
          ],
        const SliverToBoxAdapter(child: SizedBox(height: 96)),
      ],
    );
  }

  Future<void> _newDownload() async {
    setState(() => _creating = true);
    try {
      final input = await showDialog<(String, String)>(
        context: context,
        builder: (_) => const _NewDownloadDialog(),
      );
      if (input == null || !mounted) return;
      final snapshot = ref.read(downloadsProvider).value;
      if (snapshot?.directory == null && !await pickDownloadDirectory()) return;
      if (!mounted) return;
      await YbDownloads.enqueue(input.$1, input.$2);
      if (mounted) DownloadQueueToast.show(context);
    } catch (error) {
      _showError(error);
    } finally {
      if (mounted) setState(() => _creating = false);
    }
  }

  Future<void> _showSettings() => showModalBottomSheet<void>(
    context: context,
    useRootNavigator: true,
    builder: (_) => Consumer(
      builder: (context, ref, _) {
        final snapshot = ref.watch(downloadsProvider).value;
        if (snapshot == null) return const SizedBox.shrink();
        return SafeArea(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.symmetric(vertical: 12),
            children: [
              ListTile(
                leading: const Icon(Icons.folder_open_outlined),
                title: const Text('保存目录'),
                subtitle: Text(snapshot.directory ?? '尚未选择'),
                onTap: () => _setting(() async {
                  await pickDownloadDirectory();
                }),
              ),
              SwitchListTile(
                title: const Text('仅 Wi-Fi 下载'),
                subtitle: const Text('使用 Wi-Fi 或其他不计费的网络'),
                value: snapshot.onlyWifi,
                onChanged: (value) =>
                    _setting(() => YbDownloads.setWifi(value)),
              ),
              SwitchListTile(
                title: const Text('下载通知'),
                value: snapshot.notifications,
                onChanged: (value) =>
                    _setting(() => YbDownloads.setNotifications(value)),
              ),
              if (snapshot.notifications && !snapshot.notificationsAllowed)
                ListTile(
                  leading: const Icon(Icons.notifications_outlined),
                  title: const Text('授权系统通知'),
                  onTap: () => _setting(YbDownloads.requestNotifications),
                ),
              ListTile(
                title: const Text('同时下载'),
                trailing: SegmentedButton<int>(
                  segments: const [
                    ButtonSegment(value: 1, label: Text('1 项')),
                    ButtonSegment(value: 2, label: Text('2 项')),
                  ],
                  selected: {snapshot.concurrency},
                  onSelectionChanged: (value) =>
                      _setting(() => YbDownloads.setConcurrency(value.single)),
                ),
              ),
            ],
          ),
        );
      },
    ),
  );

  Future<void> _setting(Future<void> Function() operation) async {
    try {
      await operation();
    } catch (error) {
      _showError(error);
    }
  }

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
        final proceed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(action.label),
            content: Text(confirmation),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('返回'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(action.label),
              ),
            ],
          ),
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
        _Action.cancel => YbDownloads.cancel(task.id),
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

class _DownloadTile extends StatelessWidget {
  const _DownloadTile({
    super.key,
    required this.task,
    required this.onlyWifi,
    required this.canMoveUp,
    required this.canMoveDown,
    required this.busy,
    required this.onAction,
    required this.onPlay,
  });

  final YbDownloadTask task;
  final bool onlyWifi;
  final bool canMoveUp;
  final bool canMoveDown;
  final bool busy;
  final ValueChanged<_Action> onAction;
  final VoidCallback onPlay;

  @override
  Widget build(BuildContext context) {
    final status = switch (task.status) {
      YbDownloadStatus.waiting => onlyWifi ? '排队中 · 仅 Wi-Fi' : '排队中',
      YbDownloadStatus.running => task.merging ? '合并分片' : '正在下载',
      YbDownloadStatus.paused => '已暂停',
      YbDownloadStatus.cancelled => '已取消',
      YbDownloadStatus.failed => '下载失败',
      YbDownloadStatus.done => '已保存到媒体库',
    };
    final details = [
      status,
      if (task.merging && task.progress != null)
        '${(task.progress! * 100).round()}%'
      else if (task.finished)
        _bytes(task.downloaded)
      else if (task.downloaded > 0 || task.total > 0)
        '${_bytes(task.downloaded)}${task.total > 0 ? ' / ${_bytes(task.total)}' : ''}',
      if (task.status == YbDownloadStatus.running && task.speed > 0)
        '${_bytes(task.speed)}/s',
    ];
    final actions = [
      if (task.active) _Action.pause else if (!task.finished) _Action.resume,
      if (canMoveUp) _Action.up,
      if (canMoveDown) _Action.down,
      if (task.active || task.status == YbDownloadStatus.paused) _Action.cancel,
      if (!task.active) ...[
        _Action.restart,
        if (task.finished) _Action.dismiss,
        _Action.delete,
      ],
    ];
    return Card(
      child: ListTile(
        title: Text(task.name, maxLines: 2, overflow: TextOverflow.ellipsis),
        leading: task.finished
            ? IconButton(
                tooltip: '播放已下载视频',
                icon: const Icon(Icons.play_circle_outline_rounded),
                onPressed: busy ? null : onPlay,
              )
            : const Icon(Icons.video_file_outlined),
        onTap: task.finished && !busy ? onPlay : null,
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(details.join(' · ')),
              if (task.status == YbDownloadStatus.running ||
                  (!task.finished && task.progress != null))
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: LinearProgressIndicator(value: task.progress),
                ),
              if (task.status == YbDownloadStatus.failed &&
                  task.error.isNotEmpty)
                Text(
                  task.error,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
          ),
        ),
        trailing: PopupMenuButton<_Action>(
          enabled: !busy,
          tooltip: '任务操作',
          onSelected: onAction,
          itemBuilder: (_) => [
            for (final action in actions)
              PopupMenuItem(value: action, child: Text(action.label)),
          ],
        ),
      ),
    );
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
}

class _NewDownloadDialog extends StatefulWidget {
  const _NewDownloadDialog();

  @override
  State<_NewDownloadDialog> createState() => _NewDownloadDialogState();
}

class _NewDownloadDialogState extends State<_NewDownloadDialog> {
  final _form = GlobalKey<FormState>();
  final _url = TextEditingController();
  final _title = TextEditingController();

  @override
  void dispose() {
    _url.dispose();
    _title.dispose();
    super.dispose();
  }

  void _submit() {
    if (_form.currentState!.validate()) {
      Navigator.pop(context, (_url.text.trim(), _title.text.trim()));
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('新建下载'),
    scrollable: true,
    content: Form(
      key: _form,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextFormField(
            controller: _url,
            autofocus: true,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.next,
            autocorrect: false,
            decoration: const InputDecoration(labelText: 'HTTPS 视频链接'),
            validator: (value) {
              final uri = Uri.tryParse(value?.trim() ?? '');
              if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) {
                return '请输入有效的 HTTPS 视频链接';
              }
              if (uri.path.toLowerCase().endsWith('.mpd')) {
                return '请选择视频直链或 HLS 链接';
              }
              return null;
            },
          ),
          TextFormField(
            controller: _title,
            textInputAction: TextInputAction.done,
            decoration: const InputDecoration(labelText: '文件名（可选）'),
            onFieldSubmitted: (_) => _submit(),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _submit, child: const Text('开始下载')),
    ],
  );
}
