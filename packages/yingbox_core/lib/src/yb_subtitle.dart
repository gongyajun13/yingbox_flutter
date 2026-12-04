import 'package:flutter/services.dart';

/// 一个可挂载的外挂字幕文件（同名字幕或手动选择）。
class YbSubtitleFile {
  const YbSubtitleFile({
    required this.uri,
    required this.name,
    required this.label,
  });

  final String uri;
  final String name;

  /// 面板上展示的来源说明：「外挂：xxx.srt」「手动：xxx.srt」
  final String label;

  factory YbSubtitleFile.fromMap(Map<Object?, Object?> map) => YbSubtitleFile(
    uri: map['uri'] as String? ?? '',
    name: map['name'] as String? ?? '',
    label: map['label'] as String? ?? '',
  );
}

/// 解码后的字幕正文与字符集名称。
class YbSubtitleText {
  const YbSubtitleText({
    required this.text,
    required this.charset,
    this.timedCues,
  });

  final String text;
  final String charset;
  final List<YbTimedSubtitle>? timedCues;
}

class YbTimedSubtitle {
  const YbTimedSubtitle(this.startMs, this.endMs, this.text);
  final int startMs;
  final int endMs;
  final String text;
}

/// 外挂字幕的原生能力：同目录匹配、SAF 选择、按字符集解码。
///
/// 解析与渲染都在 Flutter 侧完成，两套内核共用同一份字幕。
abstract final class YbSubtitle {
  static const MethodChannel _channel = MethodChannel('yingbox_core/player');

  /// 视频同目录、与视频同名的字幕（.srt / .vtt），最优候选在前。
  static Future<List<YbSubtitleFile>> listFor(String videoUri) async {
    try {
      final raw = await _channel.invokeListMethod<dynamic>('listSubtitles', {
        'uri': videoUri,
      });
      return (raw ?? const [])
          .whereType<Map>()
          .map(YbSubtitleFile.fromMap)
          .where((file) => file.uri.isNotEmpty)
          .toList();
    } on PlatformException {
      return const [];
    }
  }

  /// 手动选择字幕文件；取消返回 null。
  static Future<YbSubtitleFile?> pick() async {
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'pickSubtitle',
      );
      if (raw == null) return null;
      final file = YbSubtitleFile.fromMap(raw);
      return file.uri.isEmpty ? null : file;
    } on PlatformException {
      return null;
    }
  }

  /// 读取并解码字幕正文；读不到返回 null。
  static Future<YbSubtitleText?> read(String uri, {String? name}) async {
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'readSubtitle',
        {'uri': uri, 'name': name},
      );
      if (raw == null) return null;
      return YbSubtitleText(
        text: raw['text'] as String? ?? '',
        charset: raw['charset'] as String? ?? '',
        timedCues: (raw['cues'] as List?)
            ?.whereType<Map>()
            .map(
              (cue) => YbTimedSubtitle(
                cue['startMs'] as int,
                cue['endMs'] as int,
                cue['text'] as String,
              ),
            )
            .toList(),
      );
    } on PlatformException {
      return null;
    }
  }
}
