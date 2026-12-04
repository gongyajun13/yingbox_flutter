import 'yb_media.dart';

import 'dart:async';

import 'package:flutter/services.dart';

/// MediaStore 里的一个本地视频条目。
class YbLocalVideo {
  const YbLocalVideo({
    required this.id,
    required this.uri,
    required this.title,
    required this.durationMs,
    required this.sizeBytes,
    this.folder = '其他',
    this.width = 0,
    this.height = 0,
    this.dateModifiedMs = 0,
    this.mimeType,
  });

  factory YbLocalVideo.fromMap(Map<dynamic, dynamic> map) => YbLocalVideo(
    id: map['id'] as String? ?? '',
    uri: map['uri'] as String? ?? '',
    title: map['title'] as String? ?? '未命名视频',
    durationMs: (map['durationMs'] as num?)?.toInt() ?? 0,
    sizeBytes: (map['sizeBytes'] as num?)?.toInt() ?? 0,
    folder: map['folder'] as String? ?? '其他',
    width: (map['width'] as num?)?.toInt() ?? 0,
    height: (map['height'] as num?)?.toInt() ?? 0,
    dateModifiedMs: (map['dateModifiedMs'] as num?)?.toInt() ?? 0,
    mimeType: map['mimeType'] as String?,
  );

  final String id;
  final String uri;
  final String title;
  final int durationMs;
  final int sizeBytes;

  /// 所在目录名（MediaStore RELATIVE_PATH 的最后一段）
  final String folder;
  final int width;
  final int height;
  final int dateModifiedMs;
  final String? mimeType;
}

/// 原生播放器发回的事件（position / state / videoSize / error 等）。
class YbPlayerEvent {
  const YbPlayerEvent(this.type, this.data);

  final String type;
  final Map<String, dynamic> data;

  int get positionMs => (data['positionMs'] as num?)?.toInt() ?? 0;
  int get durationMs => (data['durationMs'] as num?)?.toInt() ?? 0;
  int get bufferedMs => (data['bufferedMs'] as num?)?.toInt() ?? 0;
  int get videoWidth => (data['width'] as num?)?.toInt() ?? 0;
  int get videoHeight => (data['height'] as num?)?.toInt() ?? 0;

  /// 视频自带旋转角（0/90/180/270），由 Dart 侧旋转显示。
  int get rotation => (data['rotation'] as num?)?.toInt() ?? 0;
  bool get isPlaying => data['playing'] as bool? ?? false;

  /// audioTracks 事件随带的最新音轨列表
  List<YbAudioTrack> get audioTracks => (data['tracks'] as List? ?? const [])
      .whereType<Map>()
      .map(YbAudioTrack.fromMap)
      .toList();

  List<YbSubtitleTrack> get subtitleTracks =>
      (data['tracks'] as List? ?? const [])
          .whereType<Map>()
          .map(YbSubtitleTrack.fromMap)
          .toList();

  String? get state => data['state'] as String?;
  String? get message => data['message'] as String?;
}

/// 一条可切换的音轨（由内核上报，label 已本地化）。
class YbAudioTrack {
  const YbAudioTrack({
    required this.index,
    required this.label,
    required this.selected,
    this.language,
    this.channels = 0,
  });

  factory YbAudioTrack.fromMap(Map<dynamic, dynamic> map) => YbAudioTrack(
    index: (map['index'] as num?)?.toInt() ?? 0,
    label: map['label'] as String? ?? '音轨',
    selected: map['selected'] as bool? ?? false,
    language: map['language'] as String?,
    channels: (map['channels'] as num?)?.toInt() ?? 0,
  );

  final int index;
  final String label;
  final bool selected;
  final String? language;
  final int channels;
}

class YbSubtitleTrack {
  const YbSubtitleTrack(this.id, this.label, this.language);
  factory YbSubtitleTrack.fromMap(Map<dynamic, dynamic> map) => YbSubtitleTrack(
    map['id'] as String,
    map['label'] as String?,
    map['language'] as String?,
  );

  final String id;
  final String? label;
  final String? language;
}

/// 播放内核：ExoPlayer 覆盖主流容器，ijkplayer 兜底 WMV/ASF/RM/RMVB。
enum YbEngine { exo, ijk }

/// 该地址是否只能交给 ijkplayer（按扩展名判断，网络地址同样适用）。
bool ybNeedsIjk(String uri, {String? displayName}) {
  // content:// 地址不带后缀，优先看真实文件名
  for (final raw in [?displayName, uri]) {
    final path = Uri.tryParse(raw)?.path ?? raw;
    final dot = path.lastIndexOf('.');
    if (dot < 0 || dot == path.length - 1) continue;
    final ext = path.substring(dot + 1).toLowerCase();
    if (const {'wmv', 'asf', 'rm', 'rmvb'}.contains(ext)) return true;
  }
  return false;
}

/// 纹理播放器：画面走 Flutter Texture，控件与手势全在 Dart 侧。
class YbPlayer {
  YbPlayer._(this.playerId, this.textureId, this.engine);

  static const MethodChannel _channel = MethodChannel('yingbox_core/player');
  static const EventChannel _eventChannel = EventChannel(
    'yingbox_core/player_events',
  );

  /// 事件通道全局只订阅一次，再按 playerId 分发给各自的 controller。
  ///
  /// 之前每个播放页各自 listen / cancel 广播流：退出页面后原生 sink 置空，
  /// 二次进入时 sink 与订阅的建立有先后差，会出现「只出首帧、没有进度和时长」
  /// 的半死状态。常驻订阅后，原生 sink 不再反复重建。
  static bool _sourceReady = false;
  static final Map<int, StreamController<YbPlayerEvent>> _channels = {};

  static void _ensureSource() {
    if (_sourceReady) return;
    _sourceReady = true;
    _eventChannel.receiveBroadcastStream().listen(
      (raw) {
        if (raw is! Map) return;
        final id = (raw['playerId'] as num?)?.toInt();
        final target = id == null ? null : _channels[id];
        if (target == null || target.isClosed) return;
        target.add(
          YbPlayerEvent(
            raw['type'] as String? ?? 'unknown',
            Map<String, dynamic>.from(raw),
          ),
        );
      },
      onError: (_) {},
    );
  }

  final int playerId;
  final int textureId;
  final YbEngine engine;

  static Future<YbPlayer> create({YbEngine engine = YbEngine.exo}) async {
    _ensureSource();
    final result = await _channel.invokeMapMethod<String, dynamic>(
      'createPlayer',
      {'engine': engine.name},
    );
    final playerId = (result?['playerId'] as num?)?.toInt();
    final textureId = (result?['textureId'] as num?)?.toInt();
    if (playerId == null || textureId == null) {
      throw PlatformException(code: 'create_failed', message: '原生播放器创建失败');
    }
    _channels[playerId] = StreamController<YbPlayerEvent>.broadcast();
    return YbPlayer._(playerId, textureId, engine);
  }

  /// 设备上可播放的本地视频（MediaStore，最近修改优先）。
  ///
  /// 媒体库请直接用 `YbMedia.listVideos`（多带目录、分辨率、时间戳）。
  static Future<List<YbLocalVideo>> listVideos({int limit = 800}) =>
      YbMedia.listVideos(limit: limit);

  /// 拉取本地视频（系统文件选择器），取消时返回 null。
  static Future<String?> pickVideo() =>
      _channel.invokeMethod<String>('pickVideo');

  /// 当前播放器的事件流，由全局订阅按 playerId 转发，多实例互不干扰。
  Stream<YbPlayerEvent> get events =>
      _channels[playerId]?.stream ?? const Stream.empty();

  Future<void> open(String uri, {String? title}) => _channel.invokeMethod(
    'open',
    {'playerId': playerId, 'uri': uri, 'title': title},
  );

  Future<bool> selectSubtitleTrack(String? trackId) async =>
      await _channel.invokeMethod<bool>('selectSubtitleTrack', {
        'playerId': playerId,
        'trackId': trackId,
      }) ??
      false;

  Future<bool> setMediaControls({
    required bool enabled,
    required bool previous,
    required bool next,
  }) async =>
      await _channel.invokeMethod<bool>('setMediaControls', {
        'playerId': playerId,
        'enabled': enabled,
        'previous': previous,
        'next': next,
      }) ??
      false;

  Future<void> play() => _channel.invokeMethod('play', {'playerId': playerId});

  Future<void> pause() =>
      _channel.invokeMethod('pause', {'playerId': playerId});

  Future<void> seekTo(Duration position) => _channel.invokeMethod('seekTo', {
    'playerId': playerId,
    'positionMs': position.inMilliseconds,
  });

  Future<void> setSpeed(double speed) =>
      _channel.invokeMethod('setSpeed', {'playerId': playerId, 'speed': speed});

  /// 当前媒体的音轨列表；只有一条或内核不支持时返回空列表。
  Future<List<YbAudioTrack>> listAudioTracks() async {
    try {
      final raw = await _channel.invokeListMethod<dynamic>('listAudioTracks', {
        'playerId': playerId,
      });
      return (raw ?? const [])
          .whereType<Map>()
          .map(YbAudioTrack.fromMap)
          .toList();
    } on PlatformException {
      return const [];
    }
  }

  /// 切到第 [index] 条音轨，-1 恢复自动；native 返回 false 表示没生效。
  Future<bool> selectAudioTrack(int index) async {
    try {
      return await _channel.invokeMethod<bool>('selectAudioTrack', {
            'playerId': playerId,
            'index': index,
          }) ??
          false;
    } on PlatformException {
      return false;
    }
  }

  Future<void> dispose() async {
    final controller = _channels.remove(playerId);
    await controller?.close();
    await _channel.invokeMethod('disposePlayer', {'playerId': playerId});
  }
}
