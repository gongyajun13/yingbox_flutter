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

enum _HistoryAction { download, remove }

class OnlinePage extends ConsumerStatefulWidget {
  const OnlinePage({super.key});

  @override
  ConsumerState<OnlinePage> createState() => _OnlinePageState();
}

class _OnlinePageState extends ConsumerState<OnlinePage> {
  late Future<List<PlayProgress>> _history;
  bool _opening = false;
  bool _downloading = false;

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
    if (_opening) return;
    setState(() => _opening = true);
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
      if (mounted) setState(() => _opening = false);
    }
  }

  Future<void> _download(PlayProgress item) async {
    if (_downloading) return;
    setState(() => _downloading = true);
    try {
      final queued = await enqueueVideoDownload(
        ref,
        item.uri,
        item.title,
        isActive: () => mounted,
      );
      if (mounted && queued) DownloadQueueToast.show(context);
    } on PlatformException catch (error) {
      _message(error.message ?? '无法添加下载');
    } catch (_) {
      _message('无法添加下载，请重试');
    } finally {
      if (mounted) setState(() => _downloading = false);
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
    return Scaffold(
      appBar: AppBar(
        title: const Text('在线视频'),
        actions: [
          TextButton.icon(
            onPressed: _opening ? null : _addLink,
            icon: const Icon(Icons.add_link_rounded),
            label: const Text('添加链接'),
          ),
        ],
      ),
      body: FutureBuilder<List<PlayProgress>>(
        future: _history,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return Center(
              child: TextButton(
                onPressed: _refresh,
                child: const Text('加载失败，点此重试'),
              ),
            );
          }
          final items = snapshot.data;
          if (items == null) {
            return const Center(child: CircularProgressIndicator());
          }
          if (items.isEmpty) {
            return const Center(child: Text('暂无在线播放记录'));
          }
          return ListView.builder(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            itemCount: items.length,
            itemBuilder: (context, index) {
              final item = items[index];
              final uri = Uri.tryParse(item.uri);
              final title = item.title.isEmpty
                  ? uri?.host ?? item.uri
                  : item.title;
              final resume = item.resumePositionMs;
              return ListTile(
                key: ValueKey(item.uri),
                leading: const Icon(Icons.play_circle_outline_rounded),
                title: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  resume > 0 ? '继续播放 ${formatClock(resume)}' : uri?.host ?? '',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                onTap: _opening
                    ? null
                    : () => _recordLink(item.uri, title, play: true),
                trailing: PopupMenuButton<_HistoryAction>(
                  enabled: !_opening,
                  tooltip: '播放记录操作',
                  onSelected: (action) => switch (action) {
                    _HistoryAction.download => _download(item),
                    _HistoryAction.remove => _remove(item),
                  },
                  itemBuilder: (context) => [
                    if (canDownloadVideo(uri))
                      PopupMenuItem(
                        enabled: !_downloading,
                        value: _HistoryAction.download,
                        child: const Text('加入下载队列'),
                      ),
                    const PopupMenuItem(
                      value: _HistoryAction.remove,
                      child: Text('移除播放记录'),
                    ),
                  ],
                ),
              );
            },
          );
        },
      ),
    );
  }
}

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
