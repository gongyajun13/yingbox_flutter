import 'package:yingbox_core/yingbox_core.dart';

/// 媒体库里的一行：系统扫描结果 + 播放页需要的展示字段。
class VideoItem {
  const VideoItem({required this.source, this.thumbPath});

  final YbLocalVideo source;
  final String? thumbPath;

  String get id => source.id;
  String get uri => source.uri;
  String get title => source.title;
  String get folder => source.folder;
  int get durationMs => source.durationMs;
  int get sizeBytes => source.sizeBytes;
  int get dateModifiedMs => source.dateModifiedMs;

  String get durationText => formatClock(durationMs);
  String get sizeText => formatBytes(sizeBytes);
  bool get hasProgress => false;

  VideoItem withThumb(String? path) =>
      VideoItem(source: source, thumbPath: path);
}

/// 12:34 / 1:02:03
String formatClock(int ms) {
  final total = (ms / 1000).round();
  final h = total ~/ 3600;
  final m = (total % 3600) ~/ 60;
  final s = total % 60;
  final mm = h > 0 ? m.toString().padLeft(2, '0') : m.toString();
  final ss = s.toString().padLeft(2, '0');
  return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
}

/// 320 MB / 1.4 GB
String formatBytes(int bytes) {
  if (bytes <= 0) return '未知大小';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  final text = value >= 100 || unit == 0
      ? value.round().toString()
      : value.toStringAsFixed(1);
  return '$text ${units[unit]}';
}

/// 秒 → `mm:ss` / `h:mm:ss`
String formatTimecode(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return h > 0 ? '$h:$m:$s' : '$m:$s';
}
