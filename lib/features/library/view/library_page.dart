import 'dart:io';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:yingbox_core/yingbox_core.dart';

import '../../../app/providers.dart';
import '../../../app/router.dart';
import '../../../core/theme/yb_theme.dart';
import '../data/video_item.dart';
import '../state/library_providers.dart';

/// 系统目录名到中文的映射，卡片角标与标签栏共用。
const _folderAlias = <String, String>{
  'Download': '下载',
  'Downloaded': '下载',
  'Downloads': '下载',
  'Movies': '电影',
  'Movie': '电影',
  'Camera': '相机',
  'DCIM': '相机',
  'Pictures': '图片',
  'Screenshots': '截图',
  'WeiXin': '微信',
  'WeChat': '微信',
  'MicroMsg': '微信',
  'Videos': '视频',
  'Video': '视频',
};

String _folderLabel(String raw) {
  final alias = _folderAlias[raw];
  if (alias != null) return alias;
  // 带后缀的目录（如 WeiXin/Video）取末段再试一次
  final tail = raw.split('/').last.trim();
  return _folderAlias[tail] ?? (tail.isEmpty ? raw : tail);
}

/// 媒体库（M1）：MediaStore 扫描 + 缩略图 + 排序 / 搜索 / 文件夹筛选。
///
/// 版式沿用首页的「封面矩阵」语言：大封面卡 + 日期分组 + 极简标签栏，
/// 行式列表那种系统相册感不要。
class LibraryPage extends ConsumerStatefulWidget {
  const LibraryPage({super.key});

  @override
  ConsumerState<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends ConsumerState<LibraryPage>
    with SingleTickerProviderStateMixin {
  final _search = TextEditingController();
  final _focus = FocusNode();

  late final AnimationController _entry = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 820),
  )..forward();

  /// 头部视差用独立 notifier 驱动，滚动时只重建头部那一小块，
  /// 不再 setState 整页（否则每帧要重分组 + 重建整棵 sliver 树）。
  final _scrollY = ValueNotifier<double>(0);

  /// 分组结果缓存：可见列表与排序没变就复用，避免滚动帧里反复分组。
  List<_Group>? _groups;
  List<YbLocalVideo>? _groupsFrom;
  LibrarySort? _groupsSort;

  bool _searchOpen = false;

  @override
  void initState() {
    super.initState();
    _search.text = ref.read(libraryQueryProvider).keyword;
    if (_search.text.isNotEmpty) _searchOpen = true;
    _search.addListener(() {
      ref.read(libraryQueryProvider.notifier).search(_search.text);
    });
    // 首帧后再取一次请求：从首页直接进来时监听来不及触发
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (ref.read(librarySearchFocusProvider.notifier).take()) {
        _openSearch();
      }
    });
  }

  @override
  void dispose() {
    _search.dispose();
    _focus.dispose();
    _entry.dispose();
    _scrollY.dispose();
    super.dispose();
  }

  void _openSearch() {
    if (!_searchOpen) setState(() => _searchOpen = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  void _closeSearch() {
    _search.clear();
    setState(() => _searchOpen = false);
    _focus.unfocus();
  }

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    final data = ref.watch(libraryControllerProvider);
    final query = ref.watch(libraryQueryProvider);
    final folders = ref.watch(libraryFoldersProvider);
    final visible = ref.watch(visibleVideosProvider);

    ref.listen(librarySearchFocusProvider, (_, _) {
      if (!mounted) return;
      if (ref.read(librarySearchFocusProvider.notifier).take()) _openSearch();
    });

    final granted = data.value?.granted ?? false;
    final all = data.value?.videos ?? const <YbLocalVideo>[];
    final totalBytes = all.fold<int>(0, (sum, v) => sum + v.sizeBytes);
    final groups = _groupsFor(visible, query.sort);

    return Scaffold(
      body: DecoratedBox(
        decoration: BoxDecoration(gradient: yb.page),
        child: SafeArea(
          bottom: false,
          child: NotificationListener<ScrollUpdateNotification>(
            onNotification: (n) {
              _scrollY.value = n.metrics.pixels.clamp(0.0, 400.0);
              return false;
            },
            child: RefreshIndicator(
              color: yb.accent,
              backgroundColor: yb.surfaceAlt,
              onRefresh: () =>
                  ref.read(libraryControllerProvider.notifier).reload(),
              child: CustomScrollView(
                physics: const BouncingScrollPhysics(
                  parent: AlwaysScrollableScrollPhysics(),
                ),
                slivers: [
                  // ---- 抬头 ----
                  SliverToBoxAdapter(
                    child: ValueListenableBuilder<double>(
                      valueListenable: _scrollY,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(
                          YbSpace.x6,
                          YbSpace.x8,
                          YbSpace.x6,
                          0,
                        ),
                        child: _Header(
                          count: all.length,
                          totalBytes: totalBytes,
                          granted: granted,
                          searchOpen: _searchOpen,
                          onSearch: _searchOpen
                              ? _closeSearch
                              : () => setState(() => _searchOpen = true),
                          onSort: () => _showSortSheet(context, query.sort),
                        ),
                      ),
                      builder: (context, p, child) {
                        final t = (p / 180).clamp(0.0, 1.0);
                        return Opacity(
                          opacity: 1 - t * 0.5,
                          child: Transform.translate(
                            offset: Offset(0, -t * 8),
                            child: child,
                          ),
                        );
                      },
                    ),
                  ),
                  // ---- 搜索 ----
                  SliverToBoxAdapter(
                    child: AnimatedSize(
                      duration: YbMotion.slow,
                      curve: YbMotion.curve,
                      alignment: Alignment.topCenter,
                      child: _searchOpen
                          ? Padding(
                              padding: const EdgeInsets.fromLTRB(
                                YbSpace.x6,
                                YbSpace.x4,
                                YbSpace.x6,
                                0,
                              ),
                              child: _SearchField(
                                controller: _search,
                                focusNode: _focus,
                                onClose: _closeSearch,
                              ),
                            )
                          : const SizedBox(width: double.infinity),
                    ),
                  ),
                  if (!granted && all.isNotEmpty)
                    SliverToBoxAdapter(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          child: TextButton(
                            onPressed: _requestMediaAccess,
                            child: const Text('授权显示设备上的其他视频'),
                          ),
                        ),
                      ),
                    ),
                  // ---- 文件夹标签 ----
                  if (folders.isNotEmpty)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.only(top: YbSpace.x4),
                        child: _FolderTabs(
                          folders: folders,
                          total: all.length,
                          current: query.folder,
                          onSelect: (folder) => ref
                              .read(libraryQueryProvider.notifier)
                              .folder(folder),
                        ),
                      ),
                    ),
                  if (visible.isNotEmpty)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(
                          YbSpace.x6,
                          YbSpace.x3,
                          YbSpace.x6,
                          YbSpace.x2,
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                '共 ${visible.length} 部 · ${formatBytes(visible.fold<int>(0, (s, v) => s + v.sizeBytes))}',
                                style: yb.caption,
                              ),
                            ),
                            Text('按${query.sort.label}', style: yb.eyebrow),
                          ],
                        ),
                      ),
                    ),
                  // ---- 内容 ----
                  ..._content(data, visible, granted, groups),
                  const SliverToBoxAdapter(child: SizedBox(height: 120)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _content(
    AsyncValue<LibraryData> data,
    List<YbLocalVideo> visible,
    bool granted,
    List<_Group> groups,
  ) {
    if (data.isLoading && !data.hasValue) {
      return [
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(
            child: SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(
                strokeWidth: 1.6,
                valueColor: AlwaysStoppedAnimation(context.yb.accent),
              ),
            ),
          ),
        ),
      ];
    }

    if (data.hasError) {
      return [
        SliverFillRemaining(
          hasScrollBody: false,
          child: _EmptyState(
            icon: Icons.error_outline_rounded,
            title: '扫描失败',
            message: '${data.error}',
            actionLabel: '重试',
            onAction: () =>
                ref.read(libraryControllerProvider.notifier).reload(),
          ),
        ),
      ];
    }

    if (!granted && (data.value?.videos.isEmpty ?? true)) {
      return [
        SliverFillRemaining(
          hasScrollBody: false,
          child: _EmptyState(
            icon: Icons.lock_open_rounded,
            title: '需要读取本地视频',
            message: '映匣只读取系统媒体库里的视频条目，不上传、不写回。',
            actionLabel: '授予权限',
            onAction: _requestMediaAccess,
          ),
        ),
      ];
    }

    if (visible.isEmpty) {
      final query = ref.read(libraryQueryProvider);
      final searching = query.keyword.trim().isNotEmpty || query.folder != null;
      return [
        SliverFillRemaining(
          hasScrollBody: false,
          child: _EmptyState(
            icon: searching
                ? Icons.search_off_rounded
                : Icons.movie_filter_outlined,
            title: searching ? '没有匹配的视频' : '媒体库里还没有视频',
            message: searching ? '换个关键词，或切回「全部」。' : '把视频放进手机后下拉刷新，或点右上角重新扫描。',
            actionLabel: searching ? '清空筛选' : '重新扫描',
            onAction: () {
              if (searching) {
                _closeSearch();
                ref.read(libraryQueryProvider.notifier).folder(null);
              } else {
                ref.read(libraryControllerProvider.notifier).reload();
              }
            },
          ),
        ),
      ];
    }

    final slivers = <Widget>[];
    var index = 0;
    for (final group in groups) {
      slivers.add(
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              YbSpace.x6,
              slivers.isEmpty ? YbSpace.x4 : YbSpace.x6,
              YbSpace.x6,
              YbSpace.x3,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(group.label, style: context.yb.section),
                const SizedBox(width: YbSpace.x2),
                Text('${group.items.length}', style: context.yb.caption),
              ],
            ),
          ),
        ),
      );
      final start = index;
      slivers.add(
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: YbSpace.x6),
          sliver: SliverGrid(
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2,
              mainAxisSpacing: 14,
              crossAxisSpacing: YbSpace.x3,
              childAspectRatio: 1.03,
            ),
            delegate: SliverChildBuilderDelegate((context, i) {
              final video = group.items[i];
              return _RiseIn(
                animation: _entry,
                start: (0.08 + (start + i) * 0.018).clamp(0.0, 0.8),
                end: (0.08 + (start + i) * 0.018 + 0.45).clamp(0.2, 1.0),
                child: _VideoCard(
                  video: video,
                  dateLabel: group.dateOf(video),
                  onTap: () => _open(video),
                  onLongPress: () => _showActions(video),
                ),
              );
            }, childCount: group.items.length),
          ),
        ),
      );
      index += group.items.length;
    }
    return slivers;
  }

  // ---------- 文件管理 ----------

  Future<void> _showActions(YbLocalVideo video) async {
    final action = await showModalBottomSheet<_VideoAction>(
      context: context,
      backgroundColor: Colors.transparent,
      barrierColor: Colors.black.withValues(alpha: 0.42),
      isScrollControlled: true,
      builder: (_) => _ActionSheet(video: video),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case _VideoAction.rename:
        await _rename(video);
      case _VideoAction.delete:
        await _delete(video);
    }
  }

  Future<void> _requestMediaAccess() async {
    final granted = await ref
        .read(libraryControllerProvider.notifier)
        .requestPermission();
    if (!granted && mounted) {
      _toast('未获得权限，可到系统设置里手动开启');
    }
  }

  Future<void> _rename(YbLocalVideo video) async {
    final dot = video.title.lastIndexOf('.');
    final base = dot > 0 ? video.title.substring(0, dot) : video.title;
    final ext = dot > 0 ? video.title.substring(dot) : '';
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _RenameDialog(initial: base, extension: ext),
    );
    final next = name?.trim();
    if (!mounted || next == null || next.isEmpty || next == base) return;
    try {
      final finalName = await YbMedia.rename(video.id, next);
      if (!mounted) return;
      await ref.read(libraryControllerProvider.notifier).reload();
      if (!mounted) return;
      _toast('已重命名为 ${finalName ?? next}');
    } on YbMediaException catch (e) {
      if (!mounted) return;
      _toast(e.code == 'cancelled' ? '已取消' : '重命名失败：${e.message ?? e.code}');
    }
  }

  Future<void> _delete(YbLocalVideo video) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => _DeleteDialog(video: video),
    );
    if (!mounted || ok != true) return;
    try {
      final result = await YbMedia.delete(video.id);
      await ref.read(progressRepositoryProvider).remove(video.uri);
      if (!mounted) return;
      await ref.read(libraryControllerProvider.notifier).reload();
      if (!mounted) return;
      if (result.needSaf && result.path != null) {
        final path = result.path!;
        _toast(
          result.indexGone ? '已移出媒体库，文件仍残留' : '删除未完成，需要授权文件夹',
          action: SnackBarAction(
            label: '授权文件夹',
            textColor: context.yb.accent,
            onPressed: () => _grantFolderFor(path),
          ),
        );
      } else if (result.fileLeft) {
        _toast('已移出媒体库，文件仍被系统占用');
      } else {
        _toast('已删除「${video.title}」');
      }
    } on YbMediaException catch (e) {
      if (!mounted) return;
      _toast(e.code == 'cancelled' ? '已取消' : '删除失败：${e.message ?? e.code}');
    }
  }

  /// 残留文件没有目录授权时，引导用户选一次文件夹，授权后立刻补删。
  Future<void> _grantFolderFor(String path) async {
    try {
      final folder = await YbMedia.pickManageFolder();
      if (!mounted || folder == null) return;
      final removed = await YbMedia.deletePath(path);
      if (!mounted) return;
      if (removed) {
        await ref.read(libraryControllerProvider.notifier).reload();
        if (!mounted) return;
      }
      _toast(removed ? '残留文件已清理' : '已授权 ${folder.name}，后续删除会直接走系统文件');
    } on YbMediaException catch (e) {
      if (!mounted) return;
      _toast('授权失败：${e.message ?? e.code}');
    }
  }

  void _toast(String message, {SnackBarAction? action}) {
    final yb = context.yb;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            message,
            style: TextStyle(fontSize: 13, color: yb.text),
          ),
          action: action,
          behavior: SnackBarBehavior.floating,
          backgroundColor: yb.surfaceAlt,
          elevation: 0,
          margin: const EdgeInsets.fromLTRB(YbSpace.x6, 0, YbSpace.x6, 96),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(YbRadius.pill),
            side: BorderSide(color: yb.line.withValues(alpha: 0.9), width: 0.8),
          ),
        ),
      );
  }

  Future<void> _showSortSheet(BuildContext context, LibrarySort current) async {
    final picked = await showModalBottomSheet<LibrarySort>(
      context: context,
      backgroundColor: Colors.transparent,
      barrierColor: Colors.black.withValues(alpha: 0.42),
      isScrollControlled: true,
      builder: (_) => _SortSheet(current: current),
    );
    if (picked != null && picked != current) {
      ref.read(libraryQueryProvider.notifier).sort(picked);
      _entry.forward(from: 0);
    }
  }

  void _open(YbLocalVideo video) {
    final thumb = ref.read(videoThumbProvider(video.id)).value;
    context.push(
      Uri(
        path: YbRoutes.player,
        queryParameters: {
          'uri': video.uri,
          'id': video.id,
          'title': video.title,
          if (video.durationMs > 0) 'duration': formatClock(video.durationMs),
          'cover': ?thumb,
        },
      ).toString(),
    );
  }

  List<_Group> _groupsFor(List<YbLocalVideo> items, LibrarySort sort) {
    final cached = _groups;
    if (cached != null &&
        identical(items, _groupsFrom) &&
        sort == _groupsSort) {
      return cached;
    }
    final next = _group(items, sort);
    _groups = next;
    _groupsFrom = items;
    _groupsSort = sort;
    return next;
  }

  List<_Group> _group(List<YbLocalVideo> items, LibrarySort sort) {
    if (items.isEmpty) return const [];
    if (sort != LibrarySort.recent) {
      return [_Group('全部', items, dateLabel: (_) => '')];
    }
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final buckets = <String, List<YbLocalVideo>>{};
    for (final v in items) {
      final t = v.dateModifiedMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(v.dateModifiedMs)
          : now;
      final day = DateTime(t.year, t.month, t.day);
      final diff = today.difference(day).inDays;
      final label = switch (diff) {
        <= 0 => '今天',
        1 => '昨天',
        < 7 => '本周',
        _ => '更早',
      };
      buckets.putIfAbsent(label, () => []).add(v);
    }
    const order = ['今天', '昨天', '本周', '更早'];
    return [
      for (final label in order)
        if (buckets[label] case final list?)
          _Group(
            label,
            list,
            dateLabel: switch (label) {
              '今天' || '昨天' => (v) => _clock(v.dateModifiedMs),
              _ => (v) => _monthDay(v.dateModifiedMs),
            },
          ),
    ];
  }

  static String _clock(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  }

  static String _monthDay(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${t.month}-${t.day.toString().padLeft(2, '0')}';
  }
}

class _Group {
  const _Group(this.label, this.items, {required this.dateLabel});

  final String label;
  final List<YbLocalVideo> items;
  final String Function(YbLocalVideo) dateLabel;

  String dateOf(YbLocalVideo v) => dateLabel(v);
}

class _Header extends StatelessWidget {
  const _Header({
    required this.count,
    required this.totalBytes,
    required this.granted,
    required this.searchOpen,
    required this.onSearch,
    required this.onSort,
  });

  final int count;
  final int totalBytes;
  final bool granted;
  final bool searchOpen;
  final VoidCallback onSearch;
  final VoidCallback onSort;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('媒体库', style: yb.display),
              const SizedBox(height: YbSpace.x3),
              Row(
                children: [
                  Container(
                    width: 24,
                    height: 1,
                    color: yb.accent.withValues(alpha: 0.7),
                  ),
                  const SizedBox(width: YbSpace.x2),
                  Text(
                    granted && count > 0 ? 'LIBRARY · 私人片库' : 'LIBRARY · 本地视频',
                    style: yb.eyebrow,
                  ),
                ],
              ),
            ],
          ),
        ),
        _GlassBtn(
          icon: searchOpen ? Icons.close_rounded : Icons.search_rounded,
          onTap: onSearch,
        ),
        const SizedBox(width: YbSpace.x2),
        _GlassBtn(icon: Icons.swap_vert_rounded, onTap: onSort),
      ],
    );
  }
}

class _SearchField extends StatelessWidget {
  const _SearchField({
    required this.controller,
    required this.focusNode,
    required this.onClose,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return Row(
      children: [
        Expanded(
          child: TextField(
            controller: controller,
            focusNode: focusNode,
            style: yb.body.copyWith(fontSize: 14),
            cursorColor: yb.accent,
            textInputAction: TextInputAction.search,
            decoration: InputDecoration(
              isDense: true,
              hintText: '搜索文件名或文件夹',
              hintStyle: yb.bodyMuted.copyWith(fontSize: 13),
              prefixIcon: Icon(
                Icons.search_rounded,
                size: 19,
                color: yb.textMuted,
              ),
              prefixIconConstraints: const BoxConstraints(
                minWidth: 40,
                minHeight: 40,
              ),
              suffixIcon: IconButton(
                icon: Icon(Icons.close_rounded, size: 16, color: yb.textMuted),
                onPressed: onClose,
                splashRadius: 18,
              ),
              filled: true,
              fillColor: yb.surfaceAlt.withValues(
                alpha: yb.isDark ? 0.72 : 0.9,
              ),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: YbSpace.x3,
                vertical: 12,
              ),
              border: _border(yb),
              enabledBorder: _border(yb),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(YbRadius.pill),
                borderSide: BorderSide(
                  color: yb.accent.withValues(alpha: 0.55),
                  width: 1,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  OutlineInputBorder _border(YbPalette yb) => OutlineInputBorder(
    borderRadius: BorderRadius.circular(YbRadius.pill),
    borderSide: BorderSide(color: yb.line.withValues(alpha: 0.9), width: 0.8),
  );
}

/// 文件夹：极简排片表标签，选中只留一道金线。
class _FolderTabs extends StatelessWidget {
  const _FolderTabs({
    required this.folders,
    required this.total,
    required this.current,
    required this.onSelect,
  });

  final List<(String, int)> folders;
  final int total;
  final String? current;
  final ValueChanged<String?> onSelect;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return SizedBox(
      height: 42,
      child: Stack(
        children: [
          ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(YbSpace.x6, 0, YbSpace.x8, 0),
            itemCount: folders.length + 1,
            separatorBuilder: (_, _) => const SizedBox(width: YbSpace.x5),
            itemBuilder: (context, i) {
              final isAll = i == 0;
              final name = isAll ? '全部' : folders[i - 1].$1;
              final count = isAll ? total : folders[i - 1].$2;
              return _Tab(
                label: isAll ? name : _folderLabel(name),
                count: count,
                selected: isAll ? current == null : current == name,
                onTap: () => onSelect(isAll ? null : name),
              );
            },
          ),
          Positioned(
            top: 0,
            bottom: 0,
            right: 0,
            width: 26,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [
                      yb.page.colors.first.withValues(alpha: 0),
                      yb.page.colors.first,
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Tab extends StatelessWidget {
  const _Tab({
    required this.label,
    required this.count,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final int count;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: label,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.2,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    letterSpacing: 0.3,
                    color: selected ? yb.accent : yb.textMuted,
                  ),
                ),
                TextSpan(
                  text: '  $count',
                  style: TextStyle(
                    fontSize: 10,
                    height: 1.2,
                    letterSpacing: 0.4,
                    color: (selected ? yb.accent : yb.textMuted).withValues(
                      alpha: 0.55,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 5),
          AnimatedContainer(
            duration: YbMotion.base,
            curve: YbMotion.curve,
            height: 1.5,
            width: selected ? 18 : 0,
            decoration: BoxDecoration(
              color: yb.accent,
              borderRadius: BorderRadius.circular(1),
            ),
          ),
        ],
      ),
    );
  }
}

class _VideoCard extends ConsumerWidget {
  const _VideoCard({
    required this.video,
    required this.dateLabel,
    required this.onTap,
    required this.onLongPress,
  });

  final YbLocalVideo video;
  final String dateLabel;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final yb = context.yb;
    final thumb = ref.watch(videoThumbProvider(video.id)).value;
    // 解码尺寸贴住实际显示宽（卡片约 150dp），别让每张封面按源图全尺寸解码。
    final decodeW = (MediaQuery.devicePixelRatioOf(context) * 160).round();

    return _CardPress(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(
            aspectRatio: 16 / 9,
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(YbRadius.tile),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(
                      alpha: yb.isDark ? 0.42 : 0.085,
                    ),
                    blurRadius: 18,
                    offset: const Offset(0, 8),
                  ),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(YbRadius.tile),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Hero(
                      tag: 'yb-cover-${video.id}',
                      child: thumb == null
                          ? const _CardPlaceholder()
                          : Image.file(
                              File(thumb),
                              fit: BoxFit.cover,
                              cacheWidth: decodeW,
                              filterQuality: FilterQuality.low,
                              errorBuilder: (_, _, _) =>
                                  const _CardPlaceholder(),
                            ),
                    ),
                    // 极淡压暗，只压底部，给角标让位
                    DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          stops: const [0.55, 1],
                          colors: [
                            Colors.transparent,
                            Colors.black.withValues(alpha: 0.45),
                          ],
                        ),
                      ),
                    ),
                    Positioned(
                      left: 8,
                      top: 7,
                      child: Text(
                        _folderLabel(video.folder),
                        style: const TextStyle(
                          fontSize: 9.5,
                          height: 1.3,
                          letterSpacing: 0.6,
                          fontWeight: FontWeight.w500,
                          color: Colors.white70,
                          shadows: [
                            Shadow(color: Colors.black45, blurRadius: 4),
                          ],
                        ),
                      ),
                    ),
                    if (video.durationMs > 0)
                      Positioned(
                        right: 7,
                        bottom: 6,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 5,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.5),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            formatClock(video.durationMs),
                            style: const TextStyle(
                              fontSize: 9.5,
                              height: 1.35,
                              color: Colors.white,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      ),
                    // 内侧一像素描边，压住封面高光
                    IgnorePointer(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(YbRadius.tile),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.07),
                            width: 0.8,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 9),
          Text(
            video.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: yb.body.copyWith(
              fontSize: 13,
              fontWeight: FontWeight.w500,
              letterSpacing: 0.1,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            '${formatBytes(video.sizeBytes)} · $dateLabel',
            maxLines: 1,
            style: yb.caption.copyWith(fontSize: 10.5),
          ),
        ],
      ),
    );
  }
}

/// 抽不到封面时的「未冲洗底片」：墨底 + 一线暖金片匣。
class _CardPlaceholder extends StatelessWidget {
  const _CardPlaceholder();

  @override
  Widget build(BuildContext context) {
    return const Stack(
      fit: StackFit.expand,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xFF1B1718), Color(0xFF0D0C0D)],
            ),
          ),
        ),
        // 很淡的一团暖光，像暗匣里漏进的放映灯
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: Alignment(0, -0.15),
              radius: 0.95,
              colors: [Color(0x16E8B768), Color(0x00E8B768)],
            ),
          ),
        ),
        Center(
          child: SizedBox(
            width: 58,
            height: 33,
            child: CustomPaint(painter: _ReelMarkPainter()),
          ),
        ),
      ],
    );
  }
}

class _ReelMarkPainter extends CustomPainter {
  const _ReelMarkPainter();

  @override
  void paint(Canvas canvas, Size size) {
    const gold = Color(0xFFE8B768);
    final frame = RRect.fromRectAndRadius(
      Offset.zero & size,
      const Radius.circular(3.5),
    );
    canvas.drawRRect(
      frame,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.9
        ..color = gold.withValues(alpha: 0.34),
    );

    final hole = Paint()..color = gold.withValues(alpha: 0.2);
    for (var i = 0; i < 3; i++) {
      final top = 5.5 + i * 7.5;
      for (final left in [4.5, size.width - 6.1]) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(left, top, 1.6, 4.5),
            const Radius.circular(0.8),
          ),
          hole,
        );
      }
    }

    final c = size.center(Offset.zero);
    final arrow = Path()
      ..moveTo(c.dx - 3.5, c.dy - 5.5)
      ..lineTo(c.dx + 6.5, c.dy)
      ..lineTo(c.dx - 3.5, c.dy + 5.5)
      ..close();
    canvas.drawPath(
      arrow,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.1
        ..strokeJoin = StrokeJoin.round
        ..color = gold.withValues(alpha: 0.68),
    );
  }

  @override
  bool shouldRepaint(covariant _ReelMarkPainter oldDelegate) => false;
}

/// 卡片按压：轻微内缩 + 回弹
class _CardPress extends StatefulWidget {
  const _CardPress({
    required this.child,
    required this.onTap,
    required this.onLongPress,
  });

  final Widget child;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  State<_CardPress> createState() => _CardPressState();
}

class _CardPressState extends State<_CardPress> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTapDown: (_) => setState(() => _down = true),
      onTapCancel: () => setState(() => _down = false),
      onTapUp: (_) => setState(() => _down = false),
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      child: AnimatedScale(
        scale: _down ? 0.965 : 1,
        duration: YbMotion.fast,
        curve: YbMotion.curve,
        child: widget.child,
      ),
    );
  }
}

class _GlassBtn extends StatelessWidget {
  const _GlassBtn({required this.icon, required this.onTap});

  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return GestureDetector(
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
        child: Icon(icon, size: 18, color: yb.textMuted),
      ),
    );
  }
}

/// 排序：磨砂玻璃面板，和播放页控制层同一套语言
enum _VideoAction { rename, delete }

/// 长按封面弹出的文件操作面板。
class _ActionSheet extends StatelessWidget {
  const _ActionSheet({required this.video});

  final YbLocalVideo video;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    final bottom = MediaQuery.paddingOf(context).bottom;
    return Container(
      padding: EdgeInsets.fromLTRB(
        YbSpace.x6,
        YbSpace.x5,
        YbSpace.x6,
        YbSpace.x4 + bottom,
      ),
      decoration: BoxDecoration(
        color: yb.isDark ? yb.surfaceAlt : yb.surface,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(YbRadius.sheet),
        ),
        border: Border(
          top: BorderSide(color: yb.line.withValues(alpha: 0.8), width: 0.8),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            video.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: yb.body.copyWith(
              fontSize: 16.5,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.2,
            ),
          ),
          const SizedBox(height: YbSpace.x1),
          Text(
            '${formatBytes(video.sizeBytes)} · ${_folderLabel(video.folder)}',
            style: yb.caption,
          ),
          const SizedBox(height: YbSpace.x4),
          _SheetAction(
            icon: Icons.drive_file_rename_outline_rounded,
            label: '重命名',
            onTap: () => Navigator.of(context).pop(_VideoAction.rename),
          ),
          const SizedBox(height: YbSpace.x1),
          _SheetAction(
            icon: Icons.delete_outline_rounded,
            label: '删除文件',
            danger: true,
            onTap: () => Navigator.of(context).pop(_VideoAction.delete),
          ),
          const SizedBox(height: YbSpace.x3),
          _SheetAction(
            icon: Icons.close_rounded,
            label: '取消',
            onTap: () => Navigator.of(context).pop(),
          ),
        ],
      ),
    );
  }
}

class _SheetAction extends StatelessWidget {
  const _SheetAction({
    required this.icon,
    required this.label,
    required this.onTap,
    this.danger = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 13),
        child: Row(
          children: [
            Icon(icon, size: 19, color: danger ? yb.danger : yb.textMuted),
            const SizedBox(width: YbSpace.x3),
            Text(
              label,
              style: TextStyle(
                fontSize: 14.5,
                fontWeight: FontWeight.w500,
                color: danger ? yb.danger : yb.text,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _RenameDialog extends StatefulWidget {
  const _RenameDialog({required this.initial, required this.extension});

  final String initial;
  final String extension;

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final TextEditingController _controller =
      TextEditingController(text: widget.initial)
        ..selection = TextSelection(
          baseOffset: 0,
          extentOffset: widget.initial.length,
        );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 32),
      child: Container(
        padding: const EdgeInsets.fromLTRB(
          YbSpace.x5,
          YbSpace.x5,
          YbSpace.x5,
          YbSpace.x4,
        ),
        decoration: BoxDecoration(
          color: yb.isDark ? yb.surfaceAlt : yb.surface,
          borderRadius: BorderRadius.circular(YbRadius.sheet),
          border: Border.all(color: yb.line.withValues(alpha: 0.8), width: 0.8),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '重命名',
              style: yb.body.copyWith(
                fontSize: 18,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.2,
              ),
            ),
            const SizedBox(height: YbSpace.x1),
            Text(
              widget.extension.isEmpty
                  ? '文件会直接在设备上改名'
                  : '扩展名 ${widget.extension} 会保留',
              style: yb.caption,
            ),
            const SizedBox(height: YbSpace.x4),
            TextField(
              controller: _controller,
              autofocus: true,
              style: yb.body,
              cursorColor: yb.accent,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _submit(),
              decoration: InputDecoration(
                isDense: true,
                filled: true,
                fillColor: yb.surfaceAlt,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: YbSpace.x3,
                  vertical: 13,
                ),
                border: _border(yb.line),
                enabledBorder: _border(yb.line),
                focusedBorder: _border(yb.accent.withValues(alpha: 0.6)),
              ),
            ),
            const SizedBox(height: YbSpace.x4),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text('取消', style: yb.bodyMuted),
                ),
                const SizedBox(width: YbSpace.x2),
                TextButton(
                  onPressed: _submit,
                  child: Text(
                    '保存',
                    style: yb.body.copyWith(
                      color: yb.accent,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  OutlineInputBorder _border(Color color) => OutlineInputBorder(
    borderRadius: BorderRadius.circular(YbRadius.field),
    borderSide: BorderSide(color: color.withValues(alpha: 0.9), width: 0.8),
  );

  void _submit() {
    final text = _controller.text.trim();
    if (text.isEmpty) return;
    Navigator.of(context).pop(text);
  }
}

class _DeleteDialog extends StatelessWidget {
  const _DeleteDialog({required this.video});

  final YbLocalVideo video;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 32),
      child: Container(
        padding: const EdgeInsets.fromLTRB(
          YbSpace.x5,
          YbSpace.x5,
          YbSpace.x5,
          YbSpace.x3,
        ),
        decoration: BoxDecoration(
          color: yb.isDark ? yb.surfaceAlt : yb.surface,
          borderRadius: BorderRadius.circular(YbRadius.sheet),
          border: Border.all(color: yb.line.withValues(alpha: 0.8), width: 0.8),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '删除文件？',
              style: yb.body.copyWith(
                fontSize: 18,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.2,
              ),
            ),
            const SizedBox(height: YbSpace.x2),
            Text('「${video.title}」会从设备上删除，不进回收站。', style: yb.bodyMuted),
            const SizedBox(height: YbSpace.x4),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(false),
                  child: Text('取消', style: yb.bodyMuted),
                ),
                const SizedBox(width: YbSpace.x2),
                TextButton(
                  onPressed: () => Navigator.of(context).pop(true),
                  child: Text(
                    '删除',
                    style: yb.body.copyWith(
                      color: yb.danger,
                      fontWeight: FontWeight.w600,
                    ),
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

class _SortSheet extends StatelessWidget {
  const _SortSheet({required this.current});

  final LibrarySort current;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    final bottom = MediaQuery.paddingOf(context).bottom;
    return ClipRRect(
      borderRadius: const BorderRadius.vertical(
        top: Radius.circular(YbRadius.sheet),
      ),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 26, sigmaY: 26),
        child: Container(
          padding: EdgeInsets.fromLTRB(
            YbSpace.x6,
            YbSpace.x5,
            YbSpace.x6,
            YbSpace.x6 + bottom,
          ),
          decoration: BoxDecoration(
            color: yb.surface.withValues(alpha: yb.isDark ? 0.82 : 0.84),
            border: Border(
              top: BorderSide(
                color: yb.line.withValues(alpha: 0.8),
                width: 0.8,
              ),
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 24,
                    height: 1,
                    color: yb.accent.withValues(alpha: 0.7),
                  ),
                  const SizedBox(width: YbSpace.x2),
                  Text('排序', style: yb.eyebrow),
                ],
              ),
              const SizedBox(height: YbSpace.x3),
              for (final option in LibrarySort.values)
                _SortRow(
                  label: option.label,
                  selected: option == current,
                  onTap: () => Navigator.of(context).pop(option),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SortRow extends StatelessWidget {
  const _SortRow({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return InkWell(
      borderRadius: BorderRadius.circular(YbRadius.field),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 4),
        child: Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: yb.body.copyWith(
                  fontSize: 15,
                  color: selected ? yb.accent : yb.text,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
            if (selected) Icon(Icons.check_rounded, size: 17, color: yb.accent),
          ],
        ),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({
    required this.icon,
    required this.title,
    required this.message,
    required this.actionLabel,
    required this.onAction,
  });

  final IconData icon;
  final String title;
  final String message;
  final String actionLabel;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: YbSpace.x8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: yb.accent.withValues(alpha: yb.isDark ? 0.10 : 0.09),
                border: Border.all(
                  color: yb.accent.withValues(alpha: 0.28),
                  width: 0.8,
                ),
              ),
              child: Icon(icon, size: 26, color: yb.accent),
            ),
            const SizedBox(height: YbSpace.x4),
            Text(title, style: yb.section),
            const SizedBox(height: YbSpace.x2),
            Text(
              message,
              textAlign: TextAlign.center,
              style: yb.bodyMuted.copyWith(height: 1.7),
            ),
            const SizedBox(height: YbSpace.x6),
            GestureDetector(
              onTap: onAction,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: YbSpace.x6,
                  vertical: 11,
                ),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(YbRadius.pill),
                  border: Border.all(
                    color: yb.accent.withValues(alpha: 0.55),
                    width: 0.9,
                  ),
                  color: yb.accent.withValues(alpha: yb.isDark ? 0.12 : 0.1),
                ),
                child: Text(
                  actionLabel,
                  style: yb.body.copyWith(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: yb.accent,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 入场：自下 14 上浮 + 淡入，按索引错峰
class _RiseIn extends StatelessWidget {
  const _RiseIn({
    required this.animation,
    required this.start,
    required this.end,
    required this.child,
  });

  final Animation<double> animation;
  final double start;
  final double end;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final curved = CurvedAnimation(
      parent: animation,
      curve: Interval(start, end, curve: YbMotion.curve),
    );
    return AnimatedBuilder(
      animation: curved,
      builder: (context, _) {
        final t = curved.value;
        return Opacity(
          opacity: t,
          child: Transform.translate(
            offset: Offset(0, (1 - t) * 14),
            child: child,
          ),
        );
      },
    );
  }
}
