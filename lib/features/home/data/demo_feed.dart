/// 原型用的演示数据：封面为本地资源，进度是假的，只为看排版与动效手感。
/// M1 接入媒体库后，这里换成 repo 查询结果。
class DemoVideo {
  const DemoVideo({
    required this.id,
    required this.title,
    required this.meta,
    required this.cover,
    this.progress = 0,
    this.durationText,
  });

  final String id;
  final String title;

  /// 例如 “2024 · 剧情 · 112 分钟”
  final String meta;
  final String cover;

  /// 0–1，0 表示未看
  final double progress;
  final String? durationText;

  String get heroTag => 'yb-cover-$id';

  Duration? get duration {
    final text = durationText;
    if (text == null) return null;
    final parts = text.split(':').map(int.tryParse).toList();
    if (parts.any((p) => p == null)) return null;
    if (parts.length == 3) {
      return Duration(hours: parts[0]!, minutes: parts[1]!, seconds: parts[2]!);
    }
    if (parts.length == 2) {
      return Duration(minutes: parts[0]!, seconds: parts[1]!);
    }
    return null;
  }

  /// “剩 1:09:26”，用于继续观看卡
  String get remainingText {
    final total = duration;
    if (total == null) return '';
    final left = total * (1 - progress);
    return '剩 ${formatTimecode(left)}';
  }
}

const demoContinue = DemoVideo(
  id: 'coast',
  title: '潮汐之后',
  meta: '2024 · 剧情 · 112 分钟',
  cover: 'assets/covers/coast.jpg',
  progress: 0.38,
  durationText: '01:52:30',
);

const demoGrid = <DemoVideo>[
  DemoVideo(
    id: 'alley',
    title: '雨后巷子',
    meta: '2023 · 悬疑 · 98 分钟',
    cover: 'assets/covers/alley.jpg',
    progress: 0.12,
    durationText: '01:38:00',
  ),
  DemoVideo(
    id: 'valley',
    title: '山谷来信',
    meta: '2025 · 纪录 · 74 分钟',
    cover: 'assets/covers/valley.jpg',
  ),
  DemoVideo(
    id: 'window',
    title: '窗边的夜',
    meta: '2022 · 文艺 · 121 分钟',
    cover: 'assets/covers/window.jpg',
    progress: 0.86,
    durationText: '02:01:00',
  ),
  DemoVideo(
    id: 'coast-2',
    title: '潮汐之后 · 花絮',
    meta: '2024 · 短片 · 12 分钟',
    cover: 'assets/covers/coast.jpg',
  ),
  DemoVideo(
    id: 'alley-2',
    title: '旧城雨',
    meta: '2021 · 剧情 · 105 分钟',
    cover: 'assets/covers/alley.jpg',
    progress: 0.55,
    durationText: '01:45:00',
  ),
  DemoVideo(
    id: 'valley-2',
    title: '雾中孤树',
    meta: '2025 · 纪录 · 61 分钟',
    cover: 'assets/covers/valley.jpg',
  ),
];

/// 秒 → `mm:ss` / `h:mm:ss`
String formatTimecode(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return h > 0 ? '$h:$m:$s' : '$m:$s';
}
