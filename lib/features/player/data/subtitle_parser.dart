/// 一条字幕：起止时间 + 文本（多行以 \n 连接）。
class SubtitleCue {
  const SubtitleCue({
    required this.start,
    required this.end,
    required this.text,
  });

  final Duration start;
  final Duration end;
  final String text;
}

/// SRT / WebVTT 轻量解析：只取时间轴与纯文本，样式标签一律剥掉。
///
/// 与原生 `YbSrtParser` 行为一致：时间行解析失败的整条跳过，不抛异常，
/// 保证一份坏字幕不会拖垮播放。
List<SubtitleCue> parseSubtitles(String content) {
  final normalized = content
      .replaceAll('\uFEFF', '')
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n');
  final cues = <SubtitleCue>[];

  for (final block in normalized.split(RegExp(r'\n{2,}'))) {
    final lines = block
        .split('\n')
        .where((line) => line.trim().isNotEmpty)
        .toList();
    if (lines.isEmpty) continue;

    final timeIndex = lines.indexWhere((line) => line.contains('-->'));
    if (timeIndex < 0) continue;

    final times = _parseTimeLine(lines[timeIndex]);
    if (times == null) continue;

    final text = lines
        .skip(timeIndex + 1)
        .map(_stripTags)
        .where((line) => line.isNotEmpty)
        .join('\n')
        .trim();
    if (text.isEmpty) continue;

    // 时间轴异常（结束早于开始）的条目直接丢掉
    if (times[1] <= times[0]) continue;
    cues.add(SubtitleCue(start: times[0], end: times[1], text: text));
  }

  cues.sort((a, b) => a.start.compareTo(b.start));
  return cues;
}

/// 当前播放位置的字幕文本；没有命中返回 null。
///
/// 二分找到最后一条已开始的字幕，再向前兜两条：
/// VTT 允许时间轴重叠，这样叠字时不会漏掉较早的一条。
String? cueTextAt(List<SubtitleCue> cues, Duration position) {
  if (cues.isEmpty) return null;
  final ms = position.inMilliseconds;
  var low = 0;
  var high = cues.length - 1;
  var index = -1;
  while (low <= high) {
    final mid = (low + high) >> 1;
    if (cues[mid].start.inMilliseconds <= ms) {
      index = mid;
      low = mid + 1;
    } else {
      high = mid - 1;
    }
  }
  if (index < 0) return null;

  final active = <String>[];
  for (var i = index; i >= 0 && i >= index - 2; i--) {
    final cue = cues[i];
    if (cue.start.inMilliseconds <= ms && cue.end.inMilliseconds > ms) {
      active.insert(0, cue.text);
    }
  }
  return active.isEmpty ? null : active.join('\n');
}

List<Duration>? _parseTimeLine(String line) {
  final parts = line.split('-->');
  if (parts.length != 2) return null;
  final start = _parseTimestamp(parts[0]);
  final end = _parseTimestamp(parts[1]);
  if (start == null || end == null) return null;
  return [start, end];
}

/// "00:00:01,600" / "00:00.600"（VTT 常省略小时）→ Duration
Duration? _parseTimestamp(String raw) {
  final withHours = RegExp(
    r'(\d+):(\d{1,2}):(\d{1,2})[.,](\d{1,3})',
  ).firstMatch(raw);
  if (withHours != null) {
    final h = int.parse(withHours.group(1)!);
    final m = int.parse(withHours.group(2)!);
    final s = int.parse(withHours.group(3)!);
    final ms = _padMillis(withHours.group(4)!);
    return Duration(hours: h, minutes: m, seconds: s, milliseconds: ms);
  }
  final short = RegExp(r'(\d+):(\d{1,2})[.,](\d{1,3})').firstMatch(raw);
  if (short == null) return null;
  final m = int.parse(short.group(1)!);
  final s = int.parse(short.group(2)!);
  final ms = _padMillis(short.group(3)!);
  return Duration(minutes: m, seconds: s, milliseconds: ms);
}

int _padMillis(String digits) {
  final padded = digits.padRight(3, '0').substring(0, 3);
  return int.parse(padded);
}

/// 去掉 `<i>` / `<font>` / `<v Bob>` / `{\\an8}` 这类样式与位置标记
String _stripTags(String line) {
  return line
      .replaceAll(RegExp(r'<[^>]*>'), '')
      .replaceAll(RegExp(r'\{[^}]*\}'), '')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .trim();
}
