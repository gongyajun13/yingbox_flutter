import 'dart:io' show File;
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:yingbox_core/yingbox_core.dart';

import '../../../app/router.dart';
import '../../../core/theme/yb_theme.dart';
import '../../../data/repo/progress_repository.dart' show PlayProgress;
import '../../library/data/video_item.dart' show formatClock;
import '../../library/state/library_providers.dart';
import '../state/home_feed.dart';

/// 首页动效原型：滚动视差 + 光晕衰减 + 逐个入场 + 封面共享元素。
/// 数据源：MediaStore 真实视频 + 续播表（home_feed.dart）。
class HomePage extends ConsumerStatefulWidget {
  const HomePage({super.key});

  @override
  ConsumerState<HomePage> createState() => _HomePageState();
}

class _HomePageState extends ConsumerState<HomePage>
    with SingleTickerProviderStateMixin {
  late final AnimationController _entry = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1000),
  );

  double _scroll = 0;

  @override
  void initState() {
    super.initState();
    _entry.forward();
  }

  @override
  void dispose() {
    _entry.dispose();
    super.dispose();
  }

  void _open(YbLocalVideo video, {PlayProgress? progress}) {
    HapticFeedback.lightImpact();
    context.push(
      Uri(
        path: YbRoutes.player,
        queryParameters: {
          'uri': video.uri,
          'id': video.id,
          'title': video.title,
          if (video.durationMs > 0) 'duration': formatClock(video.durationMs),
          if (progress != null && progress.ratio > 0)
            'progress': progress.ratio.toStringAsFixed(3),
        },
      ).toString(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    final feedAsync = ref.watch(homeFeedProvider);
    // 顶栏随滚动轻微上移并淡出，让画面先让位给内容
    final headT = (_scroll / 220).clamp(0.0, 1.0);

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: yb.overlayStyle,
      child: Scaffold(
        body: DecoratedBox(
          decoration: BoxDecoration(gradient: yb.page),
          child: SafeArea(
            bottom: false,
            child: NotificationListener<ScrollUpdateNotification>(
              onNotification: (n) {
                final p = n.metrics.pixels.clamp(0.0, 400.0);
                if ((p - _scroll).abs() > 0.5) {
                  setState(() => _scroll = p);
                }
                return false;
              },
              child: CustomScrollView(
                physics: const BouncingScrollPhysics(
                  parent: AlwaysScrollableScrollPhysics(),
                ),
                slivers: [
                  SliverToBoxAdapter(
                    child: Opacity(
                      opacity: 1 - headT * 0.75,
                      child: Transform.translate(
                        offset: Offset(0, -headT * 10),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(
                            YbSpace.x6,
                            YbSpace.x6,
                            YbSpace.x6,
                            YbSpace.x4,
                          ),
                          child: _Reveal(
                            animation: _entry,
                            start: 0,
                            end: 0.55,
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Expanded(child: _Wordmark()),
                                _GlassIconButton(
                                  icon: Icons.search_rounded,
                                  onTap: () {
                                    // 搜索入口落在媒体库：切分支并聚焦搜索框
                                    ref
                                        .read(
                                          librarySearchFocusProvider.notifier,
                                        )
                                        .request();
                                    context.go(YbRoutes.library);
                                  },
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(
                        YbSpace.x6,
                        YbSpace.x2,
                        YbSpace.x6,
                        YbSpace.x6,
                      ),
                      child: _Reveal(
                        animation: _entry,
                        start: 0.12,
                        end: 0.72,
                        offset: 18,
                        child: _buildContinue(feedAsync),
                      ),
                    ),
                  ),
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(
                        YbSpace.x6,
                        YbSpace.x2,
                        YbSpace.x6,
                        YbSpace.x3,
                      ),
                      child: _Reveal(
                        animation: _entry,
                        start: 0.18,
                        end: 0.68,
                        child: Card(
                          margin: EdgeInsets.zero,
                          child: ListTile(
                            leading: const Icon(Icons.link_rounded),
                            title: const Text('在线视频'),
                            trailing: const Icon(Icons.chevron_right_rounded),
                            onTap: () => context.push(YbRoutes.online),
                          ),
                        ),
                      ),
                    ),
                  ),
                  SliverToBoxAdapter(
                    child: _Reveal(
                      animation: _entry,
                      start: 0.2,
                      end: 0.7,
                      child: feedAsync.when(
                        data: (feed) =>
                            feed.granted && feed.recentItems.isNotEmpty
                            ? Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  YbSpace.x6,
                                  YbSpace.x2,
                                  YbSpace.x6,
                                  YbSpace.x3,
                                ),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: [
                                    Text('最近入库', style: yb.section),
                                    const SizedBox(width: YbSpace.x2),
                                    Text(
                                      '${feed.recentItems.length} 部 · 本地',
                                      style: yb.caption,
                                    ),
                                  ],
                                ),
                              )
                            : const SizedBox.shrink(),
                        loading: () => const SizedBox.shrink(),
                        error: (_, _) => const SizedBox.shrink(),
                      ),
                    ),
                  ),
                  ..._buildRecentGrid(feedAsync),
                  const SliverToBoxAdapter(child: SizedBox(height: 120)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 继续观看卡：真实续播记录；无权限给引导，没有在看的隐藏。
  Widget _buildContinue(AsyncValue<HomeFeed> feedAsync) {
    return feedAsync.when(
      loading: () => const _ContinueSkeleton(),
      error: (_, _) => const SizedBox.shrink(),
      data: (feed) {
        if (!feed.granted) {
          return _PermissionCard(
            scrollT: (_scroll / 320).clamp(0.0, 1.0),
            onRequest: () {
              ref.read(homeFeedProvider.notifier).requestPermission();
            },
          );
        }
        final item = feed.continueItem;
        if (item == null) return const SizedBox.shrink();
        return _ContinueCard(
          item: item,
          scrollT: (_scroll / 320).clamp(0.0, 1.0),
          onTap: () => _open(item.video, progress: item.progress),
        );
      },
    );
  }

  /// 最近入库网格：loading 占位 / 空态文案 / 真实视频。
  List<Widget> _buildRecentGrid(AsyncValue<HomeFeed> feedAsync) {
    return feedAsync.when(
      loading: () => const [_RecentLoadingGrid()],
      error: (_, _) => const [],
      data: (feed) {
        if (!feed.granted || feed.recentItems.isEmpty) {
          return const [];
        }
        return [
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: YbSpace.x6),
            sliver: SliverGrid(
              gridDelegate:
                  const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 2,
                    mainAxisSpacing: YbSpace.x6,
                    crossAxisSpacing: YbSpace.x4,
                    childAspectRatio: 0.62,
                  ),
              delegate: SliverChildBuilderDelegate((context, i) {
                final item = feed.recentItems[i];
                final start = 0.28 + i * 0.02;
                return _Reveal(
                  animation: _entry,
                  start: start,
                  end: math.min(start + 0.5, 1.0),
                  offset: 22,
                  child: _CoverTile(
                    item: item,
                    onTap: () => _open(item.video, progress: item.progress),
                  ),
                );
              }, childCount: feed.recentItems.length),
            ),
          ),
        ];
      },
    );
  }
}

class _Wordmark extends StatelessWidget {
  const _Wordmark();

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('映匣', style: yb.brand),
        const SizedBox(height: YbSpace.x2),
        Row(
          children: [
            Container(
              width: 14,
              height: 1,
              color: yb.accent.withValues(alpha: 0.7),
            ),
            const SizedBox(width: YbSpace.x2),
            Text('YINGBOX · PRIVATE CINEMA', style: yb.eyebrow),
          ],
        ),
      ],
    );
  }
}

/// 继续观看：整卡随滚动缩到 0.96，封面视差上移，暖金光晕淡出。
class _ContinueCard extends StatelessWidget {
  const _ContinueCard({
    required this.item,
    required this.scrollT,
    required this.onTap,
  });

  final HomeContinueItem item;
  final double scrollT;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    final video = item.video;
    return Transform.scale(
      scale: 1 - 0.04 * scrollT,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(YbRadius.card),
          boxShadow: [
            BoxShadow(
              color: yb.accent.withValues(alpha: 0.10 * (1 - scrollT)),
              blurRadius: 46,
              spreadRadius: -8,
              offset: const Offset(0, 10),
            ),
          ],
        ),
        child: _Pressable(
          onTap: onTap,
          child: AspectRatio(
            aspectRatio: 16 / 9,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(YbRadius.card),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Hero(
                    tag: 'yb-cover-${video.id}',
                    child: Transform.scale(
                      scale: 1.06,
                      child: Transform.translate(
                        offset: Offset(0, -6 * scrollT),
                        child: _VideoThumb(videoId: video.id),
                      ),
                    ),
                  ),
                  const DecoratedBox(
                    decoration: BoxDecoration(gradient: YbGradients.coverScrim),
                  ),
                  Positioned(
                    left: YbSpace.x4,
                    top: YbSpace.x3,
                    child: Row(
                      children: [
                        Container(
                          width: 4,
                          height: 4,
                          decoration: BoxDecoration(
                            color: yb.accent,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          '继续观看',
                          style: YbText.eyebrow.copyWith(
                            color: YbColors.text.withValues(alpha: 0.85),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Positioned(
                    left: YbSpace.x4,
                    right: YbSpace.x4,
                    bottom: YbSpace.x3,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Expanded(
                              child: Text(
                                video.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: YbText.display,
                              ),
                            ),
                            const SizedBox(width: YbSpace.x3),
                            Text(
                              item.remainingText,
                              style: YbText.caption.copyWith(
                                color: YbColors.text.withValues(alpha: 0.7),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '${video.folder} · ${formatClock(video.durationMs)}',
                          style: YbText.caption.copyWith(
                            color: YbColors.text.withValues(alpha: 0.62),
                          ),
                        ),
                        const SizedBox(height: YbSpace.x3),
                        _HairlineProgress(value: item.ratio, onImage: true),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 2px 暖金细线进度 + 尾部光点
class _HairlineProgress extends StatelessWidget {
  const _HairlineProgress({
    required this.value,
    this.dot = true,
    this.onImage = false,
  });

  final double value;

  /// 列表封面用无光点的极简线，避免在缩略图上显得脏
  final bool dot;

  /// 压在封面图上时恒用浅色，不跟随明暗主题
  final bool onImage;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    final track = (onImage ? YbColors.text : yb.text).withValues(alpha: 0.18);
    final line = onImage ? YbGradients.goldLine : yb.goldLine;
    final dotColor = onImage ? YbColors.accent : yb.accent;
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
                  gradient: line,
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
                      color: dotColor,
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: dotColor.withValues(alpha: 0.55),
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

class _CoverTile extends StatefulWidget {
  const _CoverTile({required this.item, required this.onTap});

  final HomeRecentItem item;
  final VoidCallback onTap;

  @override
  State<_CoverTile> createState() => _CoverTileState();
}

class _CoverTileState extends State<_CoverTile> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final v = widget.item;
    final yb = context.yb;
    return GestureDetector(
      onTapDown: (_) => setState(() => _down = true),
      onTapCancel: () => setState(() => _down = false),
      onTapUp: (_) => setState(() => _down = false),
      onTap: widget.onTap,
      child: AnimatedScale(
        scale: _down ? 0.965 : 1,
        duration: YbMotion.fast,
        curve: YbMotion.curve,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(YbRadius.tile),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Hero(
                      tag: 'yb-cover-${v.video.id}',
                      child: _VideoThumb(videoId: v.video.id),
                    ),
                    DecoratedBox(
                      decoration: BoxDecoration(gradient: yb.coverFade),
                    ),
                  ],
                ),
              ),
            ),
            if (v.ratio > 0) ...[
              const SizedBox(height: 7),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: _HairlineProgress(value: v.ratio, dot: false),
              ),
            ],
            SizedBox(height: v.ratio > 0 ? 6 : YbSpace.x2 + 2),
            Text(
              v.video.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: yb.body.copyWith(
                fontSize: 14,
                fontWeight: FontWeight.w500,
              ),
            ),
            const SizedBox(height: 2),
            Text(v.meta, maxLines: 1, style: yb.caption),
          ],
        ),
      ),
    );
  }
}

/// MediaStore 缩略图：YbMedia 内部带缓存，失败/未就绪回落占位。
class _VideoThumb extends StatelessWidget {
  const _VideoThumb({required this.videoId});

  final String videoId;

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<String?>(
      future: YbMedia.thumbnail(videoId),
      builder: (context, snap) {
        final path = snap.data;
        if (path == null) return const _ThumbPlaceholder();
        return Image.file(
          File(path),
          fit: BoxFit.cover,
          cacheWidth: 480,
          filterQuality: FilterQuality.low,
          errorBuilder: (_, _, _) => const _ThumbPlaceholder(),
        );
      },
    );
  }
}

class _ThumbPlaceholder extends StatelessWidget {
  const _ThumbPlaceholder();

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return DecoratedBox(
      decoration: BoxDecoration(color: yb.surfaceAlt.withValues(alpha: 0.8)),
      child: Center(
        child: Icon(
          Icons.movie_creation_outlined,
          size: 26,
          color: yb.text.withValues(alpha: 0.28),
        ),
      ),
    );
  }
}

/// 继续观看卡读取中的占位（保持 16:9 结构避免首页跳动）。
class _ContinueSkeleton extends StatelessWidget {
  const _ContinueSkeleton();

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return AspectRatio(
      aspectRatio: 16 / 9,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: yb.surfaceAlt.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(YbRadius.card),
        ),
      ),
    );
  }
}

/// 未授予媒体库权限时的引导卡，压在继续观看卡的位置。
class _PermissionCard extends StatelessWidget {
  const _PermissionCard({required this.scrollT, required this.onRequest});

  final double scrollT;
  final VoidCallback onRequest;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return Transform.scale(
      scale: 1 - 0.04 * scrollT,
      child: Container(
        padding: const EdgeInsets.all(YbSpace.x5),
        decoration: BoxDecoration(
          color: yb.surfaceAlt.withValues(alpha: yb.isDark ? 0.65 : 0.85),
          borderRadius: BorderRadius.circular(YbRadius.card),
          border: Border.all(color: yb.line.withValues(alpha: 0.7), width: 0.7),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.video_library_outlined,
              size: 26,
              color: yb.text.withValues(alpha: 0.55),
            ),
            const SizedBox(height: YbSpace.x3),
            Text('开启媒体库权限，展示你的视频', style: yb.body),
            const SizedBox(height: 4),
            Text(
              '扫描结果仅保存在本机，用于继续观看与最近入库',
              style: yb.caption,
            ),
            const SizedBox(height: YbSpace.x4),
            FilledButton.icon(
              onPressed: onRequest,
              icon: const Icon(Icons.shield_outlined, size: 16),
              label: const Text('去授权'),
            ),
          ],
        ),
      ),
    );
  }
}

/// 最近入库读取中的灰色占位网格。
class _RecentLoadingGrid extends StatelessWidget {
  const _RecentLoadingGrid();

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: YbSpace.x6),
      child: GridView.builder(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        padding: EdgeInsets.zero,
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 2,
          mainAxisSpacing: YbSpace.x6,
          crossAxisSpacing: YbSpace.x4,
          childAspectRatio: 0.62,
        ),
        itemCount: 4,
        itemBuilder: (context, _) => DecoratedBox(
          decoration: BoxDecoration(
            color: yb.surfaceAlt.withValues(alpha: 0.5),
            borderRadius: BorderRadius.circular(YbRadius.tile),
          ),
        ),
      ),
    );
  }
}

/// 卡片按压：轻微内缩，松手回弹
class _Pressable extends StatefulWidget {
  const _Pressable({required this.child, required this.onTap});

  final Widget child;
  final VoidCallback onTap;

  @override
  State<_Pressable> createState() => _PressableState();
}

class _PressableState extends State<_Pressable> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTapDown: (_) => setState(() => _down = true),
      onTapCancel: () => setState(() => _down = false),
      onTapUp: (_) => setState(() => _down = false),
      onTap: widget.onTap,
      child: AnimatedScale(
        scale: _down ? 0.978 : 1,
        duration: YbMotion.fast,
        curve: YbMotion.curve,
        child: widget.child,
      ),
    );
  }
}

class _GlassIconButton extends StatelessWidget {
  const _GlassIconButton({required this.icon, required this.onTap});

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
        child: Icon(icon, size: 19, color: yb.text.withValues(alpha: 0.8)),
      ),
    );
  }
}

/// 入场：位移 + 淡入，按 Interval 错峰
class _Reveal extends StatelessWidget {
  const _Reveal({
    required this.animation,
    required this.start,
    required this.end,
    required this.child,
    this.offset = 16,
  });

  final Animation<double> animation;
  final double start;
  final double end;
  final double offset;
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
            offset: Offset(0, (1 - t) * offset),
            child: child,
          ),
        );
      },
    );
  }
}
