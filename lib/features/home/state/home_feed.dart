import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:yingbox_core/yingbox_core.dart';

import '../../../app/providers.dart';
import '../../../data/repo/progress_repository.dart';
import '../../library/data/video_item.dart';

/// 首页「继续观看」条目：真实视频 + 真实续播进度。
class HomeContinueItem {
  const HomeContinueItem({required this.video, required this.progress});

  final YbLocalVideo video;
  final PlayProgress progress;

  double get ratio => progress.ratio.clamp(0.0, 1.0);

  /// 「剩 1:09:26」；不足 3 秒视为看完，返回空串。
  String get remainingText {
    final left = progress.durationMs - progress.positionMs;
    if (left < 3000) return '';
    final total = (left / 1000).round();
    final h = total ~/ 3600;
    final m = (total % 3600) ~/ 60;
    final s = total % 60;
    final mm = h > 0 ? m.toString().padLeft(2, '0') : m.toString();
    final ss = s.toString().padLeft(2, '0');
    return '剩 ${h > 0 ? '$h:$mm:$ss' : '$mm:$ss'}';
  }
}

/// 首页「最近入库」条目：视频 + 已看进度（可能为空）。
class HomeRecentItem {
  const HomeRecentItem({required this.video, this.progress});

  final YbLocalVideo video;
  final PlayProgress? progress;

  double get ratio => progress?.ratio.clamp(0.0, 1.0) ?? 0;
  String get meta => '${video.folder} · ${formatClock(video.durationMs)}';
}

/// 首页一屏数据。
class HomeFeed {
  const HomeFeed({
    required this.granted,
    required this.continueItem,
    required this.recentItems,
  });

  final bool granted;

  /// null = 没有未看完的本地视频，隐藏继续观看卡。
  final HomeContinueItem? continueItem;
  final List<HomeRecentItem> recentItems;
}

/// 权限 → MediaStore 全量（按修改时间倒序）→ 续播表按 uri 配对。
class HomeFeedController extends AsyncNotifier<HomeFeed> {
  @override
  Future<HomeFeed> build() => _load();

  Future<HomeFeed> _load() async {
    final granted = await YbMedia.hasPermission();
    if (!granted) {
      return const HomeFeed(
        granted: false,
        continueItem: null,
        recentItems: [],
      );
    }
    final videos = await YbMedia.listVideos();
    final byUri = {for (final video in videos) video.uri: video};
    Map<String, PlayProgress>? progressByUri;
    try {
      final progressRepo = ref.read(progressRepositoryProvider);
      final recent = await progressRepo.recent(limit: 40);
      progressByUri = {for (final p in recent) p.uri: p};
    } catch (_) {
      // 续播表读不到不影响首页其它区块
    }

    // 继续观看：续播表按最近观看倒序，取第一条「还在库里且没看完」的
    HomeContinueItem? continueItem;
    if (progressByUri != null) {
      for (final entry in progressByUri.entries) {
        final video = byUri[entry.key];
        if (video == null) continue;
        if (entry.value.resumePositionMs <= 0) continue;
        continueItem = HomeContinueItem(video: video, progress: entry.value);
        break;
      }
    }
    final recentItems = videos
        .take(6)
        .map(
          (video) =>
              HomeRecentItem(video: video, progress: progressByUri?[video.uri]),
        )
        .toList();

    return HomeFeed(
      granted: true,
      continueItem: continueItem,
      recentItems: recentItems,
    );
  }

  /// 申请读取权限；拿到后立即重扫。
  Future<bool> requestPermission() async {
    final granted = await YbMedia.requestPermission();
    state = const AsyncLoading();
    state = await AsyncValue.guard(_load);
    return granted;
  }

  /// 播放回来 / 切回首页等场景静默刷新：不闪骨架，失败保持旧数据。
  Future<void> reload() async {
    try {
      state = AsyncData(await _load());
    } catch (_) {
      // 刷新失败保持旧数据，不打断当前页面
    }
  }
}

final homeFeedProvider = AsyncNotifierProvider<HomeFeedController, HomeFeed>(
  HomeFeedController.new,
);
