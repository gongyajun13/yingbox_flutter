import 'dart:async';
import 'dart:io';
import 'dart:math' show Random, cos, pi, sin;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yingbox_core/yingbox_core.dart';

import '../../../app/providers.dart';
import '../../../core/layout/yb_orientation.dart';
import '../../../core/system/yb_device_control.dart';
import '../../../core/theme/yb_theme.dart';
import '../../../data/repo/progress_repository.dart';
import '../../downloads/state/download_providers.dart';
import '../../downloads/view/download_queue_toast.dart';
import '../../home/data/demo_feed.dart';
import '../data/subtitle_parser.dart';
import '../../library/data/video_item.dart' show formatClock;
import '../../library/state/library_providers.dart';

/// 工具面板页签：选集 / 字幕 / 音轨 / 播放（顺序+连播）/ 定时
enum _PanelTab { episodes, subtitle, audio, playback, sleep }

/// 播放顺序，与原生 YbPlaybackMode 一致
enum _PlaybackMode {
  sequential('顺序'),
  loop('循环'),
  shuffle('随机');

  const _PlaybackMode(this.label);

  final String label;
}

/// 播放页动效原型：封面共享元素落地 + Ken Burns 假画面 + 玻璃控制层
/// 自动下沉 + 视频内缩 + 拖动气泡 + 长按倍速波纹。
///
/// 这一版不接播放器内核，进度与画面都是模拟的。
class PlayerPage extends ConsumerStatefulWidget {
  const PlayerPage({
    super.key,
    this.uri,
    this.title,
    this.cover,
    this.videoId,
    this.progress = 0,
    this.durationText,
  });

  final String? uri;
  final String? title;
  final String? cover;
  final String? videoId;
  final double progress;
  final String? durationText;

  @override
  ConsumerState<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends ConsumerState<PlayerPage>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  /// 没有 uri 的演示条目走模拟进度，保持首页概念稿能动；媒体库的真实文件一律走内核。
  bool get _demo => _uri == null || _uri!.isEmpty;
  bool get _online => Uri.tryParse(_uri ?? '')?.scheme == 'https';

  late final Duration _demoDuration =
      _parseDuration(widget.durationText) ??
      const Duration(minutes: 112, seconds: 30);

  Duration _duration = Duration.zero;
  Duration _position = Duration.zero;
  Duration _buffered = Duration.zero;

  YbPlayer? _player;
  StreamSubscription<YbPlayerEvent>? _events;
  ProgressRepository? _repo;
  Timer? _saveTimer;

  bool _playing = false;
  bool _buffering = false;
  bool _ready = false;

  /// 画面未揭幕前先压住播放，等画面出来再出声
  bool _pendingPlay = false;
  bool _ended = false;
  bool _onlineClosing = false;
  bool _downloadSubmitting = false;
  String? _error;

  /// 内核给的画面旋转与旋转后的宽高比
  int _rotation = 0;
  double _videoAspect = 16 / 9;
  int _videoW = 0;
  int _videoH = 0;

  /// 方向策略：由视频内容的横竖决定（横片自动横屏，竖片锁竖屏）
  bool _videoLandscape = false;
  bool _orientationDecided = false;

  /// 用户主动退出全屏：横片也先回竖屏，再退页
  bool _exitFullscreen = false;

  /// 方向判定完成（旋转落定）后才放出画面，避免先竖着露一帧再转
  bool _stageSettled = false;
  YbEngine _engine = YbEngine.exo;

  /// 首帧就绪后要落到的续播位置（一次）
  int? _resumeMs;

  late final AnimationController _kb = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 22),
  )..repeat(reverse: true);

  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1000),
  );

  Timer? _ticker;
  Timer? _hideTimer;

  bool _controlsVisible = true;
  bool _locked = false;

  bool _dragging = false;
  double _dragValue = 0;

  /// 横滑 seek 是否已越过误触门槛（12px），未越过时松手不做 seek
  bool _seekArmed = false;
  double _seekAccum = 0;

  bool _speedHud = false;
  double _speed = 1;

  /// 倍速气泡：锚在倍速按钮上，宽度与按钮一致
  static const double _speedPopW = 50;
  static const double _speedPopH = 162;

  /// 上次选中的倍速：跨播放页、跨启动沿用（同原生 YbPlaybackProgress）
  static const _pipChannel = MethodChannel('yingbox/pip');
  static const _autoPipKey = 'yb.autoPip';
  static const _mediaControlsKey = 'yb.mediaControls';

  bool _pipSupported = false;
  bool _autoPip = false;
  bool _inPip = false;
  bool _pipMenuOpen = false;
  bool _mediaControls = false;
  bool _sessionActive = false;
  bool _background = false;
  bool _switching = false;
  double _holdSpeed = 2;
  double _holdStart = 2;

  static const String _speedKey = 'yb.playbackSpeed';
  static const String _autoNextKey = 'yb.autoNext';
  static const String _modeKey = 'yb.playbackMode';
  static const String _subEnabledKey = 'yb.subEnabled';
  static const String _subSizeKey = 'yb.subSize';
  static const String _sleepMinutesKey = 'yb.sleepMinutes';
  static const String _sleepDeadlineKey = 'yb.sleepDeadline';

  // ---- 当前媒体：连播切集原地替换，不重进页面 ----
  String? _uri;
  String? _title;
  String? _cover;
  String? _videoId;

  // ---- 选集：同文件夹的视频与当前下标 ----
  List<YbLocalVideo> _queue = const [];
  int _queueIndex = -1;

  // ---- 连播与播放顺序 ----
  bool _autoNext = true;
  _PlaybackMode _mode = _PlaybackMode.sequential;

  // ---- 定时关闭：0=关闭 -1=片尾 >0=分钟 ----
  int _sleepMinutes = 0;
  DateTime? _sleepDeadline;
  int _sleepRemaining = 0;
  Timer? _sleepTimer;

  // ---- 字幕 ----
  static const List<double> _subSizes = [14, 18, 24];
  bool _subEnabled = true;
  int _subSizeIdx = 1;
  bool _subLoading = false;
  List<SubtitleCue> _cues = const [];
  String? _subLabel;
  String? _subCharset;
  String? _embeddedTrackId;
  String? _embeddedCue;
  int _subtitleRequest = 0;
  List<YbSubtitleTrack> _subtitleTracks = const [];
  String get _subtitleKey => 'yb.embeddedSubtitle.${_videoId ?? _uri}';
  String? get _subtitleText =>
      _embeddedTrackId == null ? cueTextAt(_cues, _position) : _embeddedCue;
  String? _manualSubUri;

  // ---- 音轨 ----
  List<YbAudioTrack> _audioTracks = const [];
  bool _audioTracksLoading = false;

  // ---- 工具面板：null=收起 ----
  _PanelTab? _panelTab;

  /// 连播切集时的「即将播放」提示
  String? _nextHint;
  Timer? _hintTimer;

  /// 倍速档位随内核能力变化：ijk 软解上限 4×，Media3 硬解上限 8×
  List<double> get _speeds => _engine == YbEngine.ijk
      ? const [0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4]
      : const [0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4, 6, 8];
  final LayerLink _speedLink = LayerLink();

  // 亮度 / 音量手势
  double _brightness = 0.5;
  double _volume = 0.5;
  bool _hudBrightness = true;
  bool _hudVisible = false;
  Timer? _hudTimer;
  OverlayEntry? _speedEntry;

  double _seekPreview = 0; // 横滑预览的秒数增减
  bool _seeking = false;

  double get _value => _dragging ? _dragValue : _progressValue;
  double get _progressValue => _duration.inMilliseconds == 0
      ? 0
      : (_position.inMilliseconds / _duration.inMilliseconds).clamp(0.0, 1.0);

  double get _effectiveSpeed => _speedHud ? _holdSpeed : _speed;

  double get _bufferedRatio => _duration.inMilliseconds == 0
      ? 0
      : (_buffered.inMilliseconds / _duration.inMilliseconds).clamp(0.0, 1.0);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    YbOrientation.lockPortrait();
    _uri = widget.uri;
    _title = widget.title;
    _cover = widget.cover;
    _videoId = widget.videoId;
    final prefs = ref.read(preferencesProvider);
    _speed = prefs.getDouble(_speedKey) ?? 1;
    // 长按倍速起始档跟随播放偏好（唯一事实源），不再单独记忆上次值
    _holdSpeed = ref.read(playbackPrefsProvider).holdSpeed.clamp(2, 6);
    _autoPip = prefs.getBool(_autoPipKey) ?? false;
    _mediaControls = prefs.getBool(_mediaControlsKey) ?? false;
    _autoNext = prefs.getBool(_autoNextKey) ?? true;
    _mode = _PlaybackMode.values.firstWhere(
      (m) => m.name == prefs.getString(_modeKey),
      orElse: () => _PlaybackMode.sequential,
    );
    _subEnabled = prefs.getBool(_subEnabledKey) ?? true;
    _subSizeIdx = (prefs.getInt(_subSizeKey) ?? 1).clamp(0, 2);
    _restoreSleep(prefs);
    if (!_demo) _loadQueue();
    if (_demo) {
      _duration = _demoDuration;
      _position = _duration * widget.progress.clamp(0.0, 1.0);
      _playing = true;
      _stageSettled = true;
      _startDemoTicker();
    } else {
      // 看片不熄屏；退出播放页在 dispose 里撤销
      YbDeviceControl.keepScreenOn(true);
      unawaited(_setupPip());
      _buffering = true;
      _repo = ref.read(progressRepositoryProvider);
      _bindPlayer();
      _resolveSubtitle();
      _saveTimer = Timer.periodic(
        const Duration(seconds: 5),
        (_) => _saveProgress(),
      );
    }
    _scheduleHide();
    _loadDeviceLevels();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_demo) return;
    if (state == AppLifecycleState.resumed) {
      _background = false;
      if (_mediaControls && !_sessionActive) unawaited(_updateMediaControls());
    }
    if (state == AppLifecycleState.paused) {
      _background = true;
      _endHoldSpeed();
      _saveProgress();
      unawaited(_pauseIfBackgrounded());
    }
  }

  Future<void> _pauseIfBackgrounded() async {
    final player = _player;
    final pip =
        _pipSupported &&
        (await _pipChannel.invokeMethod<bool>('active') ?? false);
    if (mounted &&
        _background &&
        !pip &&
        !_sessionActive &&
        player == _player) {
      await player?.pause();
    }
  }

  Future<void> _setupPip() async {
    _pipChannel.setMethodCallHandler((call) async {
      if (call.method != 'changed' || !mounted) return;
      _endHoldSpeed();
      final wasInPip = _inPip;
      setState(() {
        _inPip = call.arguments == true;
        _panelTab = null;
        _hudVisible = false;
        _seeking = false;
        _dragging = false;
      });
      _closeSpeedPop();
      if (wasInPip && !_inPip && _background) {
        // The resume event can follow the mode change when expanding PiP.
        Future<void>.delayed(const Duration(milliseconds: 250), () {
          if (mounted) unawaited(_pauseIfBackgrounded());
        });
      }
    });
    final supported =
        await _pipChannel.invokeMethod<bool>('supported') ?? false;
    if (!mounted) return;
    setState(() => _pipSupported = supported);
    _syncPip();
  }

  void _syncPip() {
    if (!_pipSupported) return;
    final eligible = _ready && _error == null && !_ended;
    unawaited(
      _pipChannel.invokeMethod<void>('configure', {
        'width': eligible ? _videoW : 0,
        'height': eligible ? _videoH : 0,
        'auto':
            eligible &&
            _playing &&
            _autoPip &&
            !_pipMenuOpen &&
            !_downloadSubmitting,
      }),
    );
  }

  Future<void> _openPipMenu() async {
    _pipMenuOpen = true;
    _syncPip();
    final enter = await showModalBottomSheet<bool>(
      context: context,
      builder: (context) => SafeArea(
        child: StatefulBuilder(
          builder: (context, refresh) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                enabled: _ready && _videoW > 0 && _error == null && !_ended,
                title: const Text('立即进入小窗'),
                onTap: () => Navigator.pop(context, true),
              ),
              SwitchListTile(
                title: const Text('自动进小窗'),
                value: _autoPip,
                onChanged: (enabled) {
                  _setAutoPip(enabled);
                  refresh(() {});
                },
              ),
            ],
          ),
        ),
      ),
    );
    _pipMenuOpen = false;
    if (!mounted) return;
    _syncPip();
    if (enter == true) await _enterPip();
  }

  void _setAutoPip(bool enabled) {
    setState(() => _autoPip = enabled);
    ref.read(preferencesProvider).setBool(_autoPipKey, enabled);
    _syncPip();
  }

  Future<void> _enterPip() async {
    _syncPip();
    final entered = await _pipChannel.invokeMethod<bool>('enter') ?? false;
    if (mounted && !entered) _showHint('无法进入小窗，请检查系统画中画权限');
  }

  Future<void> _updateMediaControls() async {
    final player = _player;
    if (player == null || player.engine != YbEngine.exo) {
      _sessionActive = false;
      return;
    }
    final active = await player.setMediaControls(
      enabled: _mediaControls,
      previous: _queueIndex > 0,
      next: _queueIndex >= 0 && _queueIndex + 1 < _queue.length,
    );
    if (mounted && player == _player) _sessionActive = active;
  }

  Future<void> _toggleMediaControls() async {
    final enabled = !_mediaControls;
    setState(() => _mediaControls = enabled);
    ref.read(preferencesProvider).setBool(_mediaControlsKey, enabled);
    await _updateMediaControls();
    if (mounted && enabled && !_sessionActive) _showHint('媒体通知暂时无法启用');
  }

  void _startHoldSpeed() {
    if (_locked) return;
    HapticFeedback.mediumImpact();
    _pulse.repeat();
    _hideTimer?.cancel();
    _holdStart = _holdSpeed;
    _player?.setSpeed(_holdSpeed);
    setState(() {
      _speedHud = true;
      _controlsVisible = false;
    });
  }

  void _updateHoldSpeed(LongPressMoveUpdateDetails details) {
    if (!_speedHud) return;
    final distancePerStep = (context.size!.width / 5).clamp(48, 100);
    final rate = (_holdStart + details.offsetFromOrigin.dx / distancePerStep)
        .clamp(2.0, 6.0);
    if ((rate - _holdSpeed).abs() < 0.01) return;
    setState(() => _holdSpeed = rate);
    _player?.setSpeed(rate);
  }

  void _endHoldSpeed() {
    if (!_speedHud) return;
    _pulse.stop();
    _pulse.reset();
    _player?.setSpeed(_speed);
    // 本次长按的滑动只作临时探索；结束即回到偏好默认档，下次长按从那里起步
    setState(() {
      _speedHud = false;
      _holdSpeed = ref.read(playbackPrefsProvider).holdSpeed;
    });
  }

  Future<void> _downloadOnlineVideo() async {
    final link = _uri;
    if (link == null || _downloadSubmitting) return;
    setState(() => _downloadSubmitting = true);
    _syncPip();
    bool isActive() => mounted && !_onlineClosing;
    try {
      final result = await enqueueVideoDownload(
        link,
        _title ?? '',
        isActive: isActive,
      );
      if (!mounted || _onlineClosing || result == null) return;
      if (result.alreadyExists) {
        DownloadQueueToast.showExisting(context);
      } else {
        DownloadQueueToast.show(context);
      }
    } on PlatformException catch (error) {
      if (isActive()) _showHint(error.message ?? '无法添加下载');
    } catch (_) {
      if (isActive()) _showHint('无法添加下载，请重试');
    } finally {
      if (isActive()) {
        setState(() => _downloadSubmitting = false);
        _syncPip();
        _scheduleHide();
      }
    }
  }

  // ---------------- 选集 / 连播 ----------------

  /// 同文件夹其它视频做播放队列，顺序沿用媒体库当前的排序口径。
  void _loadQueue() {
    final data = ref.read(libraryControllerProvider).value;
    final id = _videoId;
    if (data == null || id == null) return;
    YbLocalVideo? current;
    for (final v in data.videos) {
      if (v.id == id) {
        current = v;
        break;
      }
    }
    if (current == null) return;
    final list = data.videos.where((v) => v.folder == current!.folder).toList();
    switch (ref.read(libraryQueryProvider).sort) {
      case LibrarySort.recent:
        list.sort((a, b) => b.dateModifiedMs.compareTo(a.dateModifiedMs));
      case LibrarySort.name:
        list.sort(
          (a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
        );
      case LibrarySort.duration:
        list.sort((a, b) => b.durationMs.compareTo(a.durationMs));
    }
    _queue = list;
    _queueIndex = list.indexWhere((v) => v.id == id);
  }

  /// 连播/选集换集：内核与状态原地重置，页面不重建，避免重走入场动画。
  Future<void> _switchTo(YbLocalVideo v) async {
    if (v.uri == _uri) {
      _setPanel(null);
      return;
    }
    _saveProgress();
    if (_switching) return;
    _switching = true;
    _endHoldSpeed();
    final old = _player;
    final nextEngine = switch (ref.read(playbackPrefsProvider).engineMode) {
      YbEngineMode.exo => YbEngine.exo,
      YbEngineMode.ijk => YbEngine.ijk,
      YbEngineMode.auto =>
        ybNeedsIjk(v.uri, displayName: v.title) ? YbEngine.ijk : YbEngine.exo,
    };
    final reuse = old?.engine == YbEngine.exo && nextEngine == YbEngine.exo
        ? old
        : null;
    _player = null;
    _events?.cancel();
    _events = null;
    setState(() {
      _uri = v.uri;
      _title = v.title;
      _videoId = v.id;
      _cover = null;
      _queueIndex = _queue.indexWhere((e) => e.id == v.id);
      _error = null;
      _ready = false;
      _buffering = true;
      _ended = false;
      _position = Duration.zero;
      _duration = Duration.zero;
      _buffered = Duration.zero;
      _rotation = 0;
      _videoAspect = 16 / 9;
      _videoW = 0;
      _videoH = 0;
      _orientationDecided = false;
      _resumeMs = null;
      _panelTab = null;
      _cues = const [];
      _subLabel = null;
      _subLoading = false;
      _subCharset = null;
      _embeddedCue = null;
      _embeddedTrackId = null;
      _subtitleTracks = const [];
      _manualSubUri = null;
      _audioTracks = const [];
      _audioTracksLoading = false;
    });
    _syncPip();
    try {
      if (reuse == null) {
        _sessionActive = false;
        await old?.dispose();
      }
      if (!mounted) {
        await reuse?.dispose();
        return;
      }
      _kb.repeat(reverse: true);
      await _bindPlayer(reuse: reuse);
      if (!mounted) return;
      _loadCover(v.id);
      _resolveSubtitle();
    } finally {
      _switching = false;
    }
  }

  Future<void> _loadCover(String id) async {
    final path = await YbMedia.thumbnail(id);
    if (!mounted || _videoId != id || path == null) return;
    setState(() => _cover = path);
  }

  /// 播完一集之后：片尾定时优先，其次按连播开关与播放顺序决定下一集。
  void _onEnded() {
    if (_sleepMinutes == -1) {
      _setSleep(0);
      return;
    }
    if (!_autoNext) {
      _showHint('本集播放结束，已停止自动连播');
      return;
    }
    _advance();
  }

  void _advance() {
    if (_queue.length < 2 || _queueIndex < 0) return;
    final int next;
    switch (_mode) {
      case _PlaybackMode.sequential:
        if (_queueIndex >= _queue.length - 1) return;
        next = _queueIndex + 1;
      case _PlaybackMode.loop:
        next = (_queueIndex + 1) % _queue.length;
      case _PlaybackMode.shuffle:
        final pool = [
          for (var i = 0; i < _queue.length; i++)
            if (i != _queueIndex) i,
        ];
        next = pool[Random().nextInt(pool.length)];
    }
    final item = _queue[next];
    _showHint('即将播放：${item.title}');
    _switchTo(item);
  }

  void _showHint(String message) {
    _hintTimer?.cancel();
    setState(() => _nextHint = message);
    _hintTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _nextHint = null);
    });
  }

  // ---------------- 定时关闭 ----------------

  void _restoreSleep(SharedPreferences prefs) {
    final minutes = prefs.getInt(_sleepMinutesKey) ?? 0;
    if (minutes > 0) {
      final deadline = prefs.getInt(_sleepDeadlineKey) ?? 0;
      final at = DateTime.fromMillisecondsSinceEpoch(deadline);
      if (deadline > 0 && at.isAfter(DateTime.now())) {
        _sleepMinutes = minutes;
        _sleepDeadline = at;
        _sleepRemaining = at.difference(DateTime.now()).inSeconds;
        _startSleepTicker();
        return;
      }
      prefs.remove(_sleepMinutesKey);
      prefs.remove(_sleepDeadlineKey);
      _sleepMinutes = 0;
      return;
    }
    _sleepMinutes = minutes == -1 ? -1 : 0;
  }

  /// 0=关闭 -1=片尾 >0=分钟
  void _setSleep(int minutes) {
    final prefs = ref.read(preferencesProvider);
    _sleepTimer?.cancel();
    _sleepTimer = null;
    if (minutes > 0) {
      final at = DateTime.now().add(Duration(minutes: minutes));
      _sleepMinutes = minutes;
      _sleepDeadline = at;
      _sleepRemaining = minutes * 60;
      prefs.setInt(_sleepMinutesKey, minutes);
      prefs.setInt(_sleepDeadlineKey, at.millisecondsSinceEpoch);
      _startSleepTicker();
    } else {
      _sleepMinutes = minutes;
      _sleepDeadline = null;
      _sleepRemaining = 0;
      prefs.setInt(_sleepMinutesKey, minutes);
      prefs.remove(_sleepDeadlineKey);
    }
    if (mounted) setState(() {});
  }

  void _startSleepTicker() {
    _sleepTimer?.cancel();
    _sleepTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      final deadline = _sleepDeadline;
      if (deadline == null) {
        t.cancel();
        return;
      }
      final left = deadline.difference(DateTime.now()).inSeconds;
      if (!mounted) return;
      if (left <= 0) {
        t.cancel();
        _sleepTimer = null;
        // 到点先暂停；开关归位成「关闭」，避免下次进页面又立刻暂停
        if (_player != null) {
          _player!.pause();
        } else {
          _playing = false; // 概念稿没有内核，直接停模拟进度
        }
        _setSleep(0);
        _setControls(true);
        return;
      }
      if (left != _sleepRemaining) setState(() => _sleepRemaining = left);
    });
  }

  /// 底栏徽标：分钟档显示剩余倒计时，片尾档显示「片尾」
  String _sleepLabel() {
    if (_sleepDeadline != null) {
      final s = _sleepRemaining;
      final mm = (s ~/ 60).toString().padLeft(2, '0');
      final ss = (s % 60).toString().padLeft(2, '0');
      return '$mm:$ss';
    }
    return _sleepMinutes == -1 ? '片尾' : '';
  }

  // ---------------- 工具面板 ----------------

  void _setPanel(_PanelTab? tab) {
    _hideTimer?.cancel();
    setState(() {
      _panelTab = tab;
      _controlsVisible = true;
    });
    if (tab == null) _scheduleHide();
  }

  void _toggleTools() {
    if (_panelTab != null) {
      _setPanel(null);
      return;
    }
    _closeSpeedPop();
    _setPanel(_PanelTab.episodes);
  }

  void _selectMode(_PlaybackMode mode) {
    if (mode == _mode) return;
    setState(() => _mode = mode);
    ref.read(preferencesProvider).setString(_modeKey, mode.name);
  }

  Future<void> _loadDeviceLevels() async {
    final b = await YbDeviceControl.brightness();
    final v = await YbDeviceControl.volume();
    if (!mounted) return;
    setState(() {
      _brightness = b;
      _volume = v;
    });
  }

  void _onVerticalStart(DragStartDetails d) {
    if (_locked) return;
    _hideTimer?.cancel();
    final w = MediaQuery.sizeOf(context).width;
    setState(() {
      _hudBrightness = d.localPosition.dx < w / 2;
      _hudVisible = true;
    });
    _hudTimer?.cancel();
  }

  void _onVerticalUpdate(DragUpdateDetails d) {
    if (_locked) return;
    final h = MediaQuery.sizeOf(context).height;
    final delta = -d.delta.dy / (h * 0.22);
    if (_hudBrightness) {
      final v = (_brightness + delta).clamp(0.02, 1.0);
      if ((v - _brightness).abs() < 0.003) return;
      setState(() => _brightness = v);
      YbDeviceControl.setBrightness(v);
    } else {
      final v = (_volume + delta).clamp(0.0, 1.0);
      if ((v - _volume).abs() < 0.003) return;
      setState(() => _volume = v);
      YbDeviceControl.setVolume(v);
    }
    _scheduleHudHide();
  }

  void _onVerticalEnd() {
    if (_locked) return;
    _scheduleHudHide();
    if (_controlsVisible) _scheduleHide();
  }

  void _scheduleHudHide() {
    _hudTimer?.cancel();
    _hudTimer = Timer(const Duration(milliseconds: 800), () {
      if (mounted) setState(() => _hudVisible = false);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _hudTimer?.cancel();
    _speedEntry?.remove();
    _speedEntry = null;
    _ticker?.cancel();
    _saveTimer?.cancel();
    _hideTimer?.cancel();
    _sleepTimer?.cancel();
    _hintTimer?.cancel();
    if (!_demo) {
      _saveProgress();
      _events?.cancel();
      _player?.dispose();
      _pipChannel.setMethodCallHandler(null);
      if (_pipSupported) unawaited(_pipChannel.invokeMethod<void>('configure'));
      // 恢复系统级状态：常亮标记与手势期覆盖的窗口亮度
      YbDeviceControl.keepScreenOn(false);
      YbDeviceControl.resetBrightness();
    }
    _kb.dispose();
    _pulse.dispose();
    YbOrientation.lockPortrait();
    SystemChrome.setEnabledSystemUIMode(
      SystemUiMode.manual,
      overlays: SystemUiOverlay.values,
    );
    super.dispose();
  }

  /// 演示条目（首页概念稿）没有真实文件，用计时器模拟进度。
  void _startDemoTicker() {
    _ticker = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (!_playing || _dragging || _seeking) return;
      if (_duration == Duration.zero) return;
      setState(() {
        _position += Duration(milliseconds: (250 * _effectiveSpeed).round());
        if (_position >= _duration) {
          _position = _duration;
          _playing = false;
        }
      });
    });
  }

  // ---------------- 内核 ----------------

  Future<void> _bindPlayer({YbPlayer? reuse}) async {
    final uri = _uri!;
    final repo = _repo;
    final playbackPrefs = ref.read(playbackPrefsProvider);
    var resume = 0;
    if (repo != null && playbackPrefs.autoResume) {
      try {
        final saved = await repo.of(uri);
        resume = saved?.resumePositionMs ?? 0;
      } catch (_) {
        // 续播读不到就从头发车
      }
    }

    try {
      final engine = switch (playbackPrefs.engineMode) {
        YbEngineMode.exo => YbEngine.exo,
        YbEngineMode.ijk => YbEngine.ijk,
        YbEngineMode.auto =>
          ybNeedsIjk(uri, displayName: _title) ? YbEngine.ijk : YbEngine.exo,
      };
      _engine = engine;
      // 档位随内核变化：超出当前内核上限的倍速回落到就近档
      if (!_speeds.contains(_speed)) {
        _speed = _speeds.where((s) => s <= _speed).lastOrNull ?? 1;
      }
      final player = reuse ?? await YbPlayer.create(engine: engine);
      if (!mounted) {
        await player.dispose();
        return;
      }
      _events = player.events.listen(_onEvent, onError: (_) {});
      setState(() {
        _player = player;
        _resumeMs = resume > 0 ? resume : null;
        _buffering = true;
      });
      await player.open(uri, title: _title);
      await _updateMediaControls();
      if (_background && !_inPip && !_sessionActive) {
        await _pauseIfBackgrounded();
      }
    } catch (e) {
      if (!mounted) return;
      _kb.stop(); // 错误态不再呼吸：黑色底上的 KenBurns 同样会持续拉帧
      setState(() {
        _error = e is PlatformException ? (e.message ?? '播放失败') : '$e';
        _buffering = false;
      });
    }
  }

  void _onEvent(YbPlayerEvent event) {
    if (!mounted) return;
    switch (event.type) {
      case 'state':
        final state = event.state;
        setState(() {
          _buffering = state == 'buffering' || state == 'idle';
          if (state == 'ready') _ready = true;
          if (state == 'ended') {
            _ended = true;
            _playing = false;
            _position = _duration;
            _controlsVisible = true;
            _hideTimer?.cancel();
          }
        });
        if (state == 'ended') {
          if (_online) _saveProgress();
          _onEnded();
        }
        if (state == 'ready') {
          _kb.stop();
          // 开播 / 切集就绪后沿用页面倍速，保证底栏显示与实际一致
          _player?.setSpeed(_effectiveSpeed);
          // 画面还没揭幕：先压住声音，等 settled 再起播
          if (!_stageSettled) {
            _pendingPlay = true;
            _player?.pause();
          }
          _loadAudioTracks();
        }
      case 'playing':
        setState(() => _playing = event.isPlaying);
        if (event.isPlaying) {
          _kb.stop();
          _scheduleHide();
        }
      case 'progress':
        if (_dragging || _seeking) break;
        setState(() {
          _position = Duration(milliseconds: event.positionMs);
          _buffered = Duration(milliseconds: event.bufferedMs);
          if (event.durationMs > 0) {
            _duration = Duration(milliseconds: event.durationMs);
          }
        });
        // 拿到真实时长之后再决定要不要续播，避免用假时长落位
        _consumeResume();
      case 'audioTracks':
        setState(() {
          _audioTracks = event.audioTracks;
          _audioTracksLoading = false;
        });
      case 'videoSize':
        final w = event.videoWidth;
        final h = event.videoHeight;
        if (w <= 0 || h <= 0) break;
        setState(() {
          _rotation = event.rotation;
          final turned = _rotation == 90 || _rotation == 270;
          _videoAspect = (turned ? h / w : w / h).clamp(0.3, 3.5);
          _videoW = turned ? h : w;
          _videoH = turned ? w : h;
        });
        _decideOrientationByVideo();
      case 'subtitleTracks':
        final tracks = event.subtitleTracks;
        final id = ref.read(preferencesProvider).getString(_subtitleKey);
        setState(() => _subtitleTracks = tracks);
        final next = tracks.any((track) => track.id == id) ? id : null;
        if (next != _embeddedTrackId) {
          setState(() => _embeddedTrackId = next);
          if (next == null) unawaited(_resolveSubtitle());
        }
        if (next != null && _subEnabled) _player?.selectSubtitleTrack(next);
      case 'subtitleCue':
        setState(() => _embeddedCue = event.data['text'] as String?);
      case 'mediaSkip':
        final delta = event.data['direction'] as int? ?? 0;
        final index = _queueIndex + delta;
        if (delta != 0 && index >= 0 && index < _queue.length) {
          final item = _queue[index];
          _showHint('即将播放：${item.title}');
          unawaited(_switchTo(item));
        }
      case 'error':
        setState(() {
          _error = event.message ?? '播放失败';
          _playing = false;
          _buffering = false;
        });
    }
    if (const {'state', 'playing', 'videoSize', 'error'}.contains(event.type)) {
      _syncPip();
    }
  }

  /// 竖屏显示「进横屏」，横屏显示「回竖屏」
  _GlyphKind get _rotateGlyph =>
      MediaQuery.orientationOf(context) == Orientation.landscape
      ? _GlyphKind.rotatePortrait
      : _GlyphKind.rotate;

  /// 时间码：比正文更小，靠字距和透明度区分层级
  TextStyle _timeStyle({required double alpha}) => YbText.timecode.copyWith(
    fontSize: 10.5,
    letterSpacing: 0.2,
    fontFeatures: const [FontFeature.tabularFigures()],
    color: YbColors.text.withValues(alpha: alpha),
  );

  String _speedLabel() {
    final v = _speed;
    return v == v.roundToDouble()
        ? '${v.toStringAsFixed(1)}×'
        : '${v.toStringAsFixed(2)}×';
  }

  /// 选档即生效并落盘：下次进播放页、连播切集都沿用这个档位
  void _applySpeed(double v) {
    setState(() => _speed = v);
    _player?.setSpeed(v);
    ref.read(preferencesProvider).setDouble(_speedKey, v);
  }

  // ---------------------------------------------------------------------------
  // 外挂字幕：原生负责找文件与解码，这里负责解析、记忆与渲染
  // ---------------------------------------------------------------------------

  String _manualSubKey(String id) => 'yb.sub.$id';
  String _manualSubNameKey(String id) => 'yb.subName.$id';

  /// 打开播放 / 切集时确定字幕来源：手动指定优先，否则用同目录同名的第一条
  Future<void> _resolveSubtitle() async {
    final id = _videoId;
    final uri = _uri;
    if (id == null || uri == null || _embeddedTrackId != null) return;
    final request = ++_subtitleRequest;
    final prefs = ref.read(preferencesProvider);
    _manualSubUri = prefs.getString(_manualSubKey(id));
    if (!_subEnabled) return;

    setState(() {
      _cues = const [];
      _subLabel = null;
      _subCharset = null;
      _subLoading = true;
    });

    YbSubtitleFile? file;
    final manual = _manualSubUri;
    if (manual != null && manual.isNotEmpty) {
      final name = prefs.getString(_manualSubNameKey(id)) ?? '字幕文件';
      file = YbSubtitleFile(uri: manual, name: name, label: '手动：$name');
    } else {
      final files = await YbSubtitle.listFor(uri);
      if (files.isNotEmpty) file = files.first;
    }
    if (!mounted || _videoId != id || request != _subtitleRequest) return;

    if (file == null) {
      setState(() {
        _subLoading = false;
        _subLabel = '未找到同名字幕';
      });
      return;
    }
    await _loadSubtitleFile(file, id, request);
  }

  Future<void> _loadSubtitleFile(
    YbSubtitleFile file,
    String id,
    int request,
  ) async {
    final decoded = await YbSubtitle.read(file.uri, name: file.name);
    if (!mounted || _videoId != id || request != _subtitleRequest) return;
    final cues = decoded == null
        ? const <SubtitleCue>[]
        : decoded.timedCues
                  ?.map(
                    (cue) => SubtitleCue(
                      start: Duration(milliseconds: cue.startMs),
                      end: Duration(milliseconds: cue.endMs),
                      text: cue.text,
                    ),
                  )
                  .toList() ??
              parseSubtitles(decoded.text);
    setState(() {
      _subLoading = false;
      _subCharset = decoded?.charset;
      _subLabel = decoded == null ? '字幕读取失败' : file.label;
      _cues = cues;
    });
  }

  /// 手动挑一个字幕文件，并记住到这一集，下次直接复用
  Future<void> _pickSubtitle() async {
    final id = _videoId;
    if (id == null) return;
    final file = await YbSubtitle.pick();
    if (file == null || !mounted || _videoId != id) return;
    await _selectEmbeddedTrack(null, resolveExternal: false);
    if (!mounted || _videoId != id) return;
    final prefs = ref.read(preferencesProvider);
    prefs.setString(_manualSubKey(id), file.uri);
    prefs.setString(_manualSubNameKey(id), file.name);
    _manualSubUri = file.uri;
    setState(() {
      _subLoading = true;
      _subLabel = file.label;
    });
    await _loadSubtitleFile(file, id, ++_subtitleRequest);
  }

  /// 忘掉手动指定的字幕，回到同目录自动匹配
  Future<void> _clearManualSubtitle() async {
    final id = _videoId;
    if (id == null) return;
    final prefs = ref.read(preferencesProvider);
    prefs.remove(_manualSubKey(id));
    prefs.remove(_manualSubNameKey(id));
    _manualSubUri = null;
    await _resolveSubtitle();
  }

  Future<void> _selectEmbeddedTrack(
    String? id, {
    bool resolveExternal = true,
  }) async {
    final prefs = ref.read(preferencesProvider);
    ++_subtitleRequest;
    setState(() {
      _embeddedTrackId = id;
      _embeddedCue = null;
      _subCharset = null;
      _cues = const [];
      _subLoading = false;
    });
    if (id == null) {
      unawaited(prefs.remove(_subtitleKey));
    } else {
      unawaited(prefs.setString(_subtitleKey, id));
    }
    if (_engine == YbEngine.exo) {
      await _player?.selectSubtitleTrack(_subEnabled ? id : null);
    }
    if (mounted && id == null && resolveExternal) await _resolveSubtitle();
  }

  void _setSubEnabled(bool on) {
    if (on == _subEnabled) return;
    ++_subtitleRequest;
    ref.read(preferencesProvider).setBool(_subEnabledKey, on);
    setState(() {
      _subEnabled = on;
      if (!on) {
        _cues = const [];
        _subLabel = null;
        _subLoading = false;
      }
    });
    if (_engine == YbEngine.exo) {
      _player?.selectSubtitleTrack(on ? _embeddedTrackId : null);
    }
    if (on && _embeddedTrackId == null) _resolveSubtitle();
  }

  void _setSubSize(int index) {
    final next = index.clamp(0, _subSizes.length - 1);
    if (next == _subSizeIdx) return;
    setState(() => _subSizeIdx = next);
    ref.read(preferencesProvider).setInt(_subSizeKey, next);
  }

  // ---------------------------------------------------------------------------
  // 音轨：能力全部来自内核，这里只做列表与切换
  // ---------------------------------------------------------------------------

  Future<void> _loadAudioTracks() async {
    final player = _player;
    if (player == null) return;
    setState(() => _audioTracksLoading = true);
    final tracks = await player.listAudioTracks();
    if (!mounted || _player != player) return;
    setState(() {
      _audioTracks = tracks;
      _audioTracksLoading = false;
    });
  }

  Future<void> _selectAudioTrack(int index) async {
    final player = _player;
    if (player == null) return;
    final ok = await player.selectAudioTrack(index);
    if (!mounted) return;
    if (!ok) {
      setState(() => _audioTracksLoading = false);
      return;
    }
    await _loadAudioTracks();
  }

  /// 音轨底边与字幕共用同一套避让规则
  double _subtitleBottom(double safeBottom, bool landscape) {
    if (_panelTab != null) return safeBottom + (landscape ? 196 : 268);
    if (_controlsVisible) return safeBottom + (landscape ? 74 : 104);
    return safeBottom + 22;
  }

  /// 倍速：在按钮上方弹出与按钮同宽的气泡，点档即选并收起
  void _toggleSpeedPop() {
    if (_speedEntry != null) {
      _closeSpeedPop();
      return;
    }
    // 倍速气泡与工具面板互斥
    if (_panelTab != null) _setPanel(null);
    _hideTimer?.cancel();
    _speedEntry = OverlayEntry(
      builder: (_) => Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _closeSpeedPop,
            ),
          ),
          CompositedTransformFollower(
            link: _speedLink,
            showWhenUnlinked: false,
            targetAnchor: Alignment.topCenter,
            followerAnchor: Alignment.bottomCenter,
            offset: const Offset(0, -2),
            child: Material(
              type: MaterialType.transparency,
              child: _SpeedPop(
                width: _speedPopW,
                height: _speedPopH,
                speeds: _speeds,
                current: _speed,
                onPick: (v) {
                  _closeSpeedPop();
                  if (v != _speed) _applySpeed(v);
                },
              ),
            ),
          ),
        ],
      ),
    );
    Overlay.of(context, rootOverlay: true).insert(_speedEntry!);
  }

  void _closeSpeedPop() {
    _speedEntry?.remove();
    _speedEntry = null;
    if (mounted) _scheduleHide();
  }

  /// 副标题：清晰度取自真实画面尺寸，解码方式跟随引擎。
  String _metaLine() {
    final parts = <String>[];
    if (_videoW > 0 && _videoH > 0) {
      final short = _videoW < _videoH ? _videoW : _videoH;
      final label = short >= 1440
          ? '2K'
          : short >= 1080
          ? '1080P'
          : short >= 720
          ? '720P'
          : short >= 480
          ? '480P'
          : '${short}P';
      parts.add(label);
    }
    parts.add(_engine == YbEngine.ijk ? '软解' : '硬解');
    return parts.join(' · ');
  }

  /// 拿到真实时长后落一次续播位置；离结尾不足 3 秒就当没看过。
  void _consumeResume() {
    final resume = _resumeMs;
    if (resume == null) return;
    if (_duration.inMilliseconds <= 0) return;
    _resumeMs = null;
    if (_duration.inMilliseconds - resume < 3000) return;
    final target = Duration(milliseconds: resume);
    setState(() => _position = target);
    _player?.seekTo(target);
  }

  void _saveProgress() {
    final repo = _repo;
    final uri = _uri;
    if (repo == null || uri == null || uri.isEmpty || _onlineClosing) return;
    if (_ended && !_online) {
      repo.remove(uri);
      return;
    }
    if (_resumeMs != null ||
        _duration.inMilliseconds <= 0 ||
        (!_ended && _position.inMilliseconds < 3000)) {
      return;
    }
    repo.save(
      uri: uri,
      title: _title ?? '',
      positionMs: _ended ? 0 : _position.inMilliseconds,
      durationMs: _duration.inMilliseconds,
    );
  }

  Future<void> _retry() async {
    final old = _player;
    _player = null;
    _events?.cancel();
    _events = null;
    setState(() {
      _error = null;
      _ready = false;
      _buffering = true;
      _ended = false;
      _position = Duration.zero;
      _duration = Duration.zero;
      _rotation = 0;
      _videoAspect = 16 / 9;
    });
    _kb.repeat(reverse: true);
    await old?.dispose();
    if (mounted) await _bindPlayer();
  }

  static Duration? _parseDuration(String? text) {
    if (text == null) return null;
    final parts = text.split(':').map(int.tryParse).toList();
    if (parts.any((p) => p == null)) return null;
    final parsed = switch (parts.length) {
      3 => Duration(hours: parts[0]!, minutes: parts[1]!, seconds: parts[2]!),
      2 => Duration(minutes: parts[0]!, seconds: parts[1]!),
      _ => null,
    };
    return parsed == Duration.zero ? null : parsed;
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    // 面板展开时控制栏不自动隐藏，否则面板会跟着一起消失
    if (!_playing || _dragging || _panelTab != null) return;
    _hideTimer = Timer(const Duration(seconds: 5), () {
      if (!mounted) return;
      setState(() => _controlsVisible = false);
    });
  }

  void _setControls(bool visible) {
    setState(() => _controlsVisible = visible);
    if (visible) {
      _scheduleHide();
    } else {
      _hideTimer?.cancel();
    }
  }

  void _toggleControls() {
    if (_locked) return;
    // 面板开着时单击画面先收面板，控制栏保持显示（同原生）
    if (_panelTab != null) {
      _setPanel(null);
      return;
    }
    _setControls(!_controlsVisible);
  }

  void _togglePlay() {
    final player = _player;
    if (player == null) {
      setState(() {
        _playing = !_playing;
        if (_position >= _duration) _position = Duration.zero;
      });
      _setControls(true);
      return;
    }
    if (_ended) {
      setState(() {
        _ended = false;
        _position = Duration.zero;
        _playing = true;
      });
      player.seekTo(Duration.zero);
      player.play();
    } else if (_playing) {
      setState(() => _playing = false);
      player.pause();
      _saveProgress();
    } else {
      setState(() => _playing = true);
      player.play();
    }
    _setControls(true);
  }

  void _seekTo(double value) {
    final target = _duration * value.clamp(0.0, 1.0);
    setState(() {
      _position = target;
      _ended = false;
    });
    _player?.seekTo(target);
  }

  /// 是否横屏：横片自动横屏；用户返回过一次则先落回竖屏
  bool get _wantFullscreen => _videoLandscape && !_exitFullscreen;

  /// 视频尺寸到手后按内容方向定一次：横片自动横屏，竖片保持竖屏
  Future<void> _decideOrientationByVideo() async {
    if (_orientationDecided) return;
    _orientationDecided = true;
    final landscape = _videoW > _videoH;
    _videoLandscape = landscape;
    await _applyOrientation();
    if (!mounted) return;
    setState(() {});
    // 等窗口真正转到目标方向，再留一点缓冲后放画面
    await _waitOrientation(landscape);
    if (!mounted) return;
    setState(() => _stageSettled = true);
    if (_pendingPlay) {
      _pendingPlay = false;
      if (!_background || _inPip || _sessionActive) _player?.play();
    }
  }

  Future<void> _waitOrientation(bool wantLandscape) async {
    final deadline = DateTime.now().add(const Duration(milliseconds: 900));
    while (mounted && DateTime.now().isBefore(deadline)) {
      if (_windowIsLandscape() == wantLandscape) break;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    await Future<void>.delayed(const Duration(milliseconds: 120));
  }

  bool _windowIsLandscape() {
    final size =
        WidgetsBinding.instance.platformDispatcher.views.first.physicalSize;
    return size.width > size.height;
  }

  Future<void> _applyOrientation() async {
    if (_locked) {
      // 锁定后冻结当前方向
      final r = await YbDeviceControl.rotation();
      await SystemChrome.setPreferredOrientations(
        r == 1
            ? const [DeviceOrientation.landscapeLeft]
            : r == 3
            ? const [DeviceOrientation.landscapeRight]
            : r == 2
            ? const [DeviceOrientation.portraitDown]
            : const [DeviceOrientation.portraitUp],
      );
      return;
    }
    if (_wantFullscreen) {
      await SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      await SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
      ]);
      await SystemChrome.setEnabledSystemUIMode(
        SystemUiMode.manual,
        overlays: SystemUiOverlay.values,
      );
    }
  }

  Future<void> _toggleFullscreen() async {
    setState(() => _exitFullscreen = _wantFullscreen);
    await _applyOrientation();
    _setControls(true);
  }

  /// 横屏时返回先落回竖屏，竖屏时再退页
  void _handleBack() {
    if (_wantFullscreen) {
      setState(() => _exitFullscreen = true);
      _applyOrientation();
      _setControls(true);
      return;
    }
    Navigator.of(context).maybePop();
  }

  @override
  Widget build(BuildContext context) {
    final padding = MediaQuery.paddingOf(context);
    final landscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;

    final pipPlayer = _player;
    if (_inPip) {
      return Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          fit: StackFit.expand,
          children: [
            if (pipPlayer != null)
              Center(
                child: AspectRatio(
                  aspectRatio: _videoAspect,
                  child: RotatedBox(
                    quarterTurns: _rotation ~/ 90,
                    child: Texture(textureId: pipPlayer.textureId),
                  ),
                ),
              ),
            if (_subEnabled && _subtitleText != null)
              Align(
                alignment: Alignment.bottomCenter,
                child: _SubtitleLine(text: _subtitleText, fontSize: 11),
              ),
          ],
        ),
      );
    }

    return PopScope(
      // 横屏时先回竖屏，不直接退出播放页
      canPop: !_wantFullscreen,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          if (_online) {
            _saveProgress();
            _onlineClosing = true;
          }
          return;
        }
        if (_wantFullscreen) {
          setState(() => _exitFullscreen = true);
          _applyOrientation();
          _setControls(true);
        }
      },
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        child: Scaffold(
          backgroundColor: Colors.black,
          body: Stack(
            fit: StackFit.expand,
            children: [
              _PlayerStage(
                cover: _cover,
                videoId: _videoId,
                kenBurns: _kb,
                player: _player,
                aspect: _videoAspect,
                rotation: _rotation,
                ready: _ready,
                buffering: _buffering,
                settled: _stageSettled,
                error: _error,
                onRetry: _retry,
              ),
              // 暂停态中央播放箭头：纯展示，不拦手势（同原生）
              IgnorePointer(
                child: Center(
                  child: AnimatedOpacity(
                    opacity:
                        _stageSettled &&
                            _ready &&
                            !_playing &&
                            !_buffering &&
                            _error == null
                        ? 1
                        : 0,
                    duration: const Duration(milliseconds: 160),
                    curve: YbMotion.curve,
                    child: _Glyph(
                      _GlyphKind.play,
                      size: 38,
                      weight: 1.3,
                      color: YbColors.text.withValues(alpha: 0.42),
                    ),
                  ),
                ),
              ),
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  // 锁定时单击/双击都不响应，只留顶部解锁胶囊
                  onTap: _locked ? null : _toggleControls,
                  onDoubleTap: _locked ? null : _togglePlay,
                  onLongPressStart: (_) => _startHoldSpeed(),
                  onLongPressMoveUpdate: _updateHoldSpeed,
                  onLongPressEnd: (_) => _endHoldSpeed(),
                  onLongPressCancel: _endHoldSpeed,
                  onVerticalDragStart: _onVerticalStart,
                  onVerticalDragUpdate: _onVerticalUpdate,
                  onVerticalDragEnd: (_) => _onVerticalEnd(),
                  onVerticalDragCancel: _onVerticalEnd,
                  onHorizontalDragStart: (_) {
                    if (_locked) return;
                    _hideTimer?.cancel();
                    setState(() {
                      _seeking = true;
                      _seekArmed = false;
                      _seekAccum = 0;
                      _seekPreview = 0;
                    });
                  },
                  onHorizontalDragUpdate: (d) {
                    if (_locked) return;
                    setState(() {
                      if (!_seekArmed) {
                        _seekAccum += d.delta.dx;
                        if (_seekAccum.abs() < 12) return;
                        _seekArmed = true;
                      }
                      // 每 6px ≈ 1 秒，松手才真正落位
                      _seekPreview = (_seekPreview + d.delta.dx / 6).clamp(
                        -_position.inSeconds.toDouble(),
                        (_duration - _position).inSeconds.toDouble(),
                      );
                    });
                  },
                  onHorizontalDragEnd: (_) {
                    if (!_seeking) return;
                    if (!_seekArmed) {
                      setState(() {
                        _seeking = false;
                        _seekPreview = 0;
                      });
                      _scheduleHide();
                      return;
                    }
                    final target =
                        _position +
                        Duration(milliseconds: (_seekPreview * 1000).round());
                    setState(() {
                      _position = target;
                      _ended = false;
                      _seeking = false;
                      _seekArmed = false;
                      _seekAccum = 0;
                      _seekPreview = 0;
                    });
                    _player?.seekTo(target);
                    _scheduleHide();
                  },
                  onHorizontalDragCancel: () {
                    // 手势被系统打断时复位，避免顶部预览卡住
                    if (!_seeking) return;
                    setState(() {
                      _seeking = false;
                      _seekArmed = false;
                      _seekAccum = 0;
                      _seekPreview = 0;
                    });
                    _scheduleHide();
                  },
                ),
              ),

              // 亮度 / 音量 HUD：贴边的竖向进度条
              Positioned.fill(
                child: IgnorePointer(
                  child: AnimatedOpacity(
                    opacity: _hudVisible ? 1 : 0,
                    duration: const Duration(milliseconds: 160),
                    curve: YbMotion.curve,
                    child: Align(
                      alignment: _hudBrightness
                          ? Alignment.centerLeft
                          : Alignment.centerRight,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        child: _LevelHud(
                          brightness: _hudBrightness,
                          value: _hudBrightness ? _brightness : _volume,
                        ),
                      ),
                    ),
                  ),
                ),
              ),

              // 亮度 / 音量 HUD：顶部横向胶囊（与贴边竖条并存）
              Positioned.fill(
                child: IgnorePointer(
                  child: AnimatedOpacity(
                    opacity: _hudVisible ? 1 : 0,
                    duration: const Duration(milliseconds: 160),
                    curve: YbMotion.curve,
                    child: Align(
                      alignment: Alignment.topCenter,
                      child: SafeArea(
                        bottom: false,
                        child: Padding(
                          padding: EdgeInsets.only(
                            top:
                                MediaQuery.orientationOf(context) ==
                                    Orientation.landscape
                                ? 10
                                : 96,
                          ),
                          child: _LevelPill(
                            brightness: _hudBrightness,
                            value: _hudBrightness ? _brightness : _volume,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),

              // 顶部压暗，标题直接浮在画面上
              if (_controlsVisible)
                Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  height: 190,
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            Colors.black.withValues(alpha: 0.62),
                            Colors.black.withValues(alpha: 0.22),
                            Colors.transparent,
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              _FadeSlide(
                visible: _controlsVisible,
                offset: const Offset(0, -0.6),
                child: Align(
                  alignment: Alignment.topCenter,
                  child: SafeArea(
                    bottom: false,
                    child: Padding(
                      padding: landscape
                          ? const EdgeInsets.fromLTRB(26, 6, 26, 0)
                          : const EdgeInsets.fromLTRB(20, 10, 14, 0),
                      child: SizedBox(
                        height: landscape ? 44 : null,
                        child: Row(
                          children: [
                            _GlassCircle(
                              glyph: _GlyphKind.back,
                              size: landscape ? 36 : 40,
                              onTap: _handleBack,
                            ),
                            SizedBox(width: landscape ? 12 : 14),
                            if (landscape)
                              Expanded(
                                child: Row(
                                  children: [
                                    Flexible(
                                      child: Text(
                                        _title ?? '未命名',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: YbText.body.copyWith(
                                          fontSize: 14.5,
                                          fontWeight: FontWeight.w500,
                                          letterSpacing: 0.2,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    _MetaTags(text: _metaLine()),
                                  ],
                                ),
                              )
                            else
                              Expanded(
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      _title ?? '未命名',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: YbText.body.copyWith(
                                        fontSize: 15,
                                        fontWeight: FontWeight.w500,
                                        letterSpacing: 0.2,
                                      ),
                                    ),
                                    const SizedBox(height: 5),
                                    _MetaTags(text: _metaLine()),
                                  ],
                                ),
                              ),
                            if (!_demo && _pipSupported) ...[
                              _ToolChip(
                                label: '小窗',
                                selected: _autoPip,
                                onTap: _openPipMenu,
                              ),
                              const SizedBox(width: 6),
                            ],
                            if (!_demo && _engine == YbEngine.exo) ...[
                              _ToolChip(
                                label: '通知',
                                selected: _mediaControls,
                                onTap: _toggleMediaControls,
                              ),
                              const SizedBox(width: 6),
                            ],
                            if (canDownloadVideo(Uri.tryParse(_uri ?? '')))
                              IconButton(
                                tooltip: '下载视频',
                                onPressed: _downloadSubmitting
                                    ? null
                                    : _downloadOnlineVideo,
                                icon: const Icon(
                                  Icons.download_rounded,
                                  size: 21,
                                ),
                                color: YbColors.text,
                              ),
                            const SizedBox(width: 8),
                            _GlassCircle(
                              glyph: _GlyphKind.lock,
                              size: landscape ? 36 : 40,
                              onTap: () {
                                setState(() => _locked = true);
                                _setControls(false);
                                _applyOrientation();
                              },
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),

              // 底部控制层：去面板化，只留渐变与浮动控件
              if (_controlsVisible)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  height: 130,
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            Colors.transparent,
                            Colors.black.withValues(alpha: 0.52),
                            Colors.black.withValues(alpha: 0.94),
                          ],
                          stops: const [0, 0.42, 1],
                        ),
                      ),
                    ),
                  ),
                ),
              // 底部控制层：单行——播放、进度（含时间）、倍速、全屏
              if (_controlsVisible)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: RepaintBoundary(
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(
                        landscape ? 30 : 18,
                        0,
                        landscape ? 30 : 18,
                        padding.bottom + (landscape ? 8 : 10),
                      ),
                      child: Center(
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: landscape ? 980 : 760,
                          ),
                          child: Row(
                            children: [
                              _GlyphButton(
                                glyph: _playing
                                    ? _GlyphKind.pause
                                    : _GlyphKind.play,
                                size: landscape ? 21 : 22,
                                box: landscape ? 36 : 38,
                                color: YbColors.accent.withValues(alpha: 0.95),
                                onTap: _togglePlay,
                              ),
                              SizedBox(width: landscape ? 10 : 8),
                              Expanded(
                                child: _SeekBar(
                                  value: _value,
                                  buffered: _bufferedRatio,
                                  dragging: _dragging,
                                  targetSeconds:
                                      _dragValue * _duration.inSeconds,
                                  onTap: (v) {
                                    _seekTo(v);
                                    _scheduleHide();
                                  },
                                  onDragStart: () {
                                    _hideTimer?.cancel();
                                    setState(() {
                                      _dragging = true;
                                      _dragValue = _progressValue;
                                    });
                                  },
                                  onDragUpdate: (v) =>
                                      setState(() => _dragValue = v),
                                  onDragEnd: () {
                                    _seekTo(_dragValue);
                                    setState(() => _dragging = false);
                                    _scheduleHide();
                                  },
                                  onDragCancel: () =>
                                      setState(() => _dragging = false),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text.rich(
                                TextSpan(
                                  children: [
                                    TextSpan(
                                      text: formatTimecode(
                                        _dragging
                                            ? _duration * _dragValue
                                            : _position,
                                      ),
                                    ),
                                    TextSpan(
                                      text: '/',
                                      style: _timeStyle(alpha: 0.3),
                                    ),
                                    TextSpan(
                                      text: formatTimecode(_duration),
                                      style: _timeStyle(alpha: 0.42),
                                    ),
                                  ],
                                ),
                                style: _timeStyle(alpha: 0.88),
                              ),
                              SizedBox(width: landscape ? 12 : 10),
                              CompositedTransformTarget(
                                link: _speedLink,
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: _toggleSpeedPop,
                                  child: SizedBox(
                                    width: _speedPopW,
                                    height: 34,
                                    child: Center(
                                      child: Text(
                                        _speedLabel(),
                                        style: YbText.caption.copyWith(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w500,
                                          color: YbColors.accent.withValues(
                                            alpha: 0.9,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 2),
                              _GlyphButton(
                                glyph: _GlyphKind.tools,
                                size: landscape ? 19 : 20,
                                box: landscape ? 34 : 36,
                                color: _panelTab != null
                                    ? YbColors.accent.withValues(alpha: 0.95)
                                    : _sleepMinutes != 0
                                    ? YbColors.accent.withValues(alpha: 0.7)
                                    : null,
                                onTap: _toggleTools,
                              ),
                              if (_sleepMinutes != 0) ...[
                                const SizedBox(width: 2),
                                Text(
                                  _sleepLabel(),
                                  style: YbText.timecode.copyWith(
                                    fontSize: 10,
                                    color: YbColors.accent.withValues(
                                      alpha: 0.78,
                                    ),
                                  ),
                                ),
                              ],
                              if (_videoLandscape) ...[
                                SizedBox(width: landscape ? 8 : 6),
                                _GlyphButton(
                                  glyph: _rotateGlyph,
                                  size: landscape ? 19 : 20,
                                  box: landscape ? 34 : 36,
                                  onTap: _toggleFullscreen,
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),

              // 外挂字幕：自绘在画面下方，控制栏 / 面板出现时上抬避让
              if (_subEnabled && _subtitleText != null)
                Positioned(
                  left: 20,
                  right: 20,
                  bottom: _subtitleBottom(padding.bottom, landscape),
                  child: _SubtitleLine(
                    text: _subtitleText,
                    fontSize: _subSizes[_subSizeIdx],
                  ),
                ),

              // 工具面板：选集 / 字幕 / 播放顺序与连播 / 定时关闭
              if (_panelTab != null && _controlsVisible)
                Positioned(
                  left: landscape ? 30 : 18,
                  right: landscape ? 30 : 18,
                  bottom: padding.bottom + (landscape ? 52 : 56),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: landscape ? 980 : 760,
                      ),
                      child: _ToolsPanel(
                        tab: _panelTab!,
                        queue: _queue,
                        currentIndex: _queueIndex,
                        mode: _mode,
                        autoNext: _autoNext,
                        sleepMinutes: _sleepMinutes,
                        sleepRemaining: _sleepRemaining,
                        subEnabled: _subEnabled,
                        subSizeIdx: _subSizeIdx,
                        subLabel: _subLabel,
                        subCharset: _subCharset,
                        subtitleTracks: _subtitleTracks,
                        embeddedTrackId: _embeddedTrackId,
                        onEmbeddedTrack: _selectEmbeddedTrack,
                        subLoading: _subLoading,
                        hasManualSub: _manualSubUri != null,
                        onTab: (t) => setState(() => _panelTab = t),
                        onPickEpisode: (i) => _switchTo(_queue[i]),
                        onMode: _selectMode,
                        onAutoNext: (v) => setState(() {
                          _autoNext = v;
                          ref
                              .read(preferencesProvider)
                              .setBool(_autoNextKey, v);
                        }),
                        onSleep: _setSleep,
                        audioTracks: _audioTracks,
                        audioTracksLoading: _audioTracksLoading,
                        audioHint: _engine == YbEngine.ijk
                            ? '当前内核不支持切换音轨'
                            : '这条视频只有一条音轨',
                        onAudioTrack: _selectAudioTrack,
                        onSubEnabled: _setSubEnabled,
                        onSubSize: _setSubSize,
                        onPickSubtitle: _pickSubtitle,
                        onClearManualSub: _clearManualSubtitle,
                      ),
                    ),
                  ),
                ),

              // 连播切集提示
              if (_nextHint != null)
                IgnorePointer(
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: SafeArea(
                      bottom: false,
                      child: Padding(
                        padding: const EdgeInsets.only(top: 46),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 7,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.42),
                            borderRadius: BorderRadius.circular(YbRadius.pill),
                            border: Border.all(
                              color: YbColors.accent.withValues(alpha: 0.22),
                              width: 0.8,
                            ),
                          ),
                          child: Text(
                            _nextHint!,
                            style: YbText.caption.copyWith(
                              fontSize: 11.5,
                              color: YbColors.text.withValues(alpha: 0.82),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),

              // 横滑 seek：顶部显示目标进度，不压画面中心
              if (_seeking && _seekArmed)
                Align(
                  alignment: Alignment.topCenter,
                  child: SafeArea(
                    bottom: false,
                    child: Padding(
                      padding: EdgeInsets.only(
                        top:
                            MediaQuery.orientationOf(context) ==
                                Orientation.landscape
                            ? 10
                            : 96,
                      ),
                      child: _SeekPreview(
                        target: Duration(
                          milliseconds:
                              (_position.inMilliseconds + _seekPreview * 1000)
                                  .round()
                                  .clamp(0, _duration.inMilliseconds),
                        ),
                        duration: _duration,
                      ),
                    ),
                  ),
                ),

              // 长按倍速：顶部一枚小胶囊，不压画面
              IgnorePointer(
                child: Align(
                  alignment: Alignment.topCenter,
                  child: SafeArea(
                    bottom: false,
                    child: Padding(
                      padding: const EdgeInsets.only(top: YbSpace.x2),
                      child: AnimatedSlide(
                        offset: _speedHud ? Offset.zero : const Offset(0, -0.4),
                        duration: YbMotion.base,
                        curve: YbMotion.curve,
                        child: AnimatedOpacity(
                          opacity: _speedHud ? 1 : 0,
                          duration: YbMotion.fast,
                          child: Container(
                            padding: const EdgeInsets.fromLTRB(12, 6, 13, 6),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.42),
                              borderRadius: BorderRadius.circular(
                                YbRadius.pill,
                              ),
                              border: Border.all(
                                color: YbColors.accent.withValues(alpha: 0.3),
                                width: 0.8,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                AnimatedBuilder(
                                  animation: _pulse,
                                  builder: (context, _) => Container(
                                    width: 5,
                                    height: 5,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: YbColors.accent.withValues(
                                        alpha: 0.3 + 0.7 * _pulse.value,
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 7),
                                Text(
                                  '${_effectiveSpeed.toStringAsFixed(1)}×',
                                  style: YbText.timecode.copyWith(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w600,
                                    color: YbColors.accent,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  '倍速',
                                  style: YbText.caption.copyWith(
                                    fontSize: 10,
                                    color: YbColors.text.withValues(
                                      alpha: 0.55,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),

              // 锁屏提示
              if (_locked)
                Align(
                  alignment: Alignment.topCenter,
                  child: SafeArea(
                    child: Padding(
                      padding: const EdgeInsets.only(top: YbSpace.x3),
                      child: GestureDetector(
                        onTap: () {
                          setState(() => _locked = false);
                          _applyOrientation();
                          _setControls(true);
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: YbSpace.x3,
                            vertical: 7,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.4),
                            borderRadius: BorderRadius.circular(YbRadius.pill),
                            border: Border.all(
                              color: YbColors.text.withValues(alpha: 0.08),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _Glyph(
                                _GlyphKind.lock,
                                size: 12,
                                weight: 1.9,
                                color: YbColors.text.withValues(alpha: 0.6),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                '已锁定 · 点按解锁',
                                style: YbText.caption.copyWith(
                                  fontSize: 10,
                                  color: YbColors.text.withValues(alpha: 0.6),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 画面层：内核纹理 + 封面过渡 + 加载 / 错误态。
///
/// 纹理一旦创建就常驻，封面盖在上面淡出，避免切层时黑闪。
class _PlayerStage extends StatelessWidget {
  const _PlayerStage({
    required this.cover,
    required this.videoId,
    required this.kenBurns,
    required this.player,
    required this.aspect,
    required this.rotation,
    required this.ready,
    required this.buffering,
    required this.settled,
    required this.error,
    required this.onRetry,
  });

  final String? cover;
  final String? videoId;
  final Animation<double> kenBurns;
  final YbPlayer? player;
  final double aspect;
  final int rotation;
  final bool ready;
  final bool buffering;
  final bool settled;
  final String? error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    // 媒体库传的是原生生成的封面文件路径，演示数据传的是 asset
    final isFile = cover != null && !cover!.startsWith('assets/');
    final image = _KenBurns(
      animation: kenBurns,
      child: cover == null
          ? const ColoredBox(color: Colors.black)
          : isFile
          ? Image.file(
              File(cover!),
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => const ColoredBox(color: Colors.black),
            )
          : Image.asset(cover!, fit: BoxFit.cover),
    );

    // 影院画幅：封面按 16:9 居中，上下留黑
    final coverLayer = AspectRatio(
      aspectRatio: 16 / 9,
      child: Stack(
        fit: StackFit.expand,
        children: [
          image,
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                stops: [0, 0.3, 0.7, 1],
                colors: [
                  Color(0x55000000),
                  Color(0x11000000),
                  Color(0x22000000),
                  Color(0x77000000),
                ],
              ),
            ),
          ),
        ],
      ),
    );

    final engine = player;
    return ColoredBox(
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          // 影院墙：极淡的暖金光，避免黑边变成死黑
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: RadialGradient(
                center: Alignment(0, -0.35),
                radius: 1.15,
                colors: [Color(0x14E8B768), Color(0x00000000)],
              ),
            ),
          ),
          if (engine != null)
            IgnorePointer(
              child: AnimatedOpacity(
                opacity: settled ? 1 : 0,
                duration: const Duration(milliseconds: 220),
                curve: YbMotion.curve,
                child: Center(
                  child: AspectRatio(
                    aspectRatio: aspect,
                    child: RotatedBox(
                      quarterTurns: rotation ~/ 90,
                      child: Texture(textureId: engine.textureId),
                    ),
                  ),
                ),
              ),
            ),
          IgnorePointer(
            child: AnimatedOpacity(
              opacity: !settled ? 0 : (ready && error == null ? 0 : 1),
              duration: const Duration(milliseconds: 380),
              curve: YbMotion.curve,
              child: Center(child: coverLayer),
            ),
          ),
          // 首帧前与中途 seek/缓冲都显示，淡入避免闪一下。
          // 隐藏后必须冻结转圈动画（TickerMode）：不然 120Hz 下透明的
          // CircularProgressIndicator 会持续按帧调度，页面常驻 70%+ CPU
          if (error == null)
            Center(
              child: AnimatedOpacity(
                opacity: buffering || !settled ? 1 : 0,
                duration: const Duration(milliseconds: 140),
                curve: YbMotion.curve,
                child: TickerMode(
                  enabled: buffering || !settled,
                  child: const SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.6,
                      valueColor: AlwaysStoppedAnimation(YbColors.accent),
                    ),
                  ),
                ),
              ),
            ),
          if (error != null)
            Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: YbSpace.x6),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.error_outline_rounded,
                      size: 26,
                      color: YbColors.accent.withValues(alpha: 0.8),
                    ),
                    const SizedBox(height: YbSpace.x3),
                    Text(
                      error!,
                      textAlign: TextAlign.center,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: YbText.caption.copyWith(
                        fontSize: 12,
                        color: YbColors.text.withValues(alpha: 0.7),
                      ),
                    ),
                    const SizedBox(height: YbSpace.x4),
                    GestureDetector(
                      onTap: onRetry,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: YbSpace.x5,
                          vertical: 9,
                        ),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(YbRadius.pill),
                          border: Border.all(
                            color: YbColors.accent.withValues(alpha: 0.55),
                            width: 0.9,
                          ),
                        ),
                        child: Text(
                          '重试',
                          style: YbText.caption.copyWith(
                            fontSize: 12,
                            color: YbColors.accent,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 极慢推近：让静帧看起来“在呼吸”
class _KenBurns extends StatelessWidget {
  const _KenBurns({required this.animation, required this.child});

  final Animation<double> animation;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: animation,
      builder: (context, child) =>
          Transform.scale(scale: 1.02 + 0.05 * animation.value, child: child),
      child: child,
    );
  }
}

/// 顶部/底部控制层：透明 + 位移，进出都走同一条曲线
class _FadeSlide extends StatelessWidget {
  const _FadeSlide({
    required this.visible,
    required this.offset,
    required this.child,
  });

  final bool visible;
  final Offset offset;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: !visible,
      child: AnimatedSlide(
        offset: visible ? Offset.zero : offset,
        duration: YbMotion.slow,
        curve: YbMotion.curve,
        child: AnimatedOpacity(
          opacity: visible ? 1 : 0,
          duration: YbMotion.base,
          child: child,
        ),
      ),
    );
  }
}

class _SeekBar extends StatelessWidget {
  const _SeekBar({
    required this.value,
    required this.buffered,
    required this.dragging,
    required this.targetSeconds,
    required this.onTap,
    required this.onDragStart,
    required this.onDragUpdate,
    required this.onDragEnd,
    required this.onDragCancel,
  });

  final double value;
  final double buffered;
  final bool dragging;
  final double targetSeconds;
  final ValueChanged<double> onTap;
  final VoidCallback onDragStart;
  final ValueChanged<double> onDragUpdate;
  final VoidCallback onDragEnd;
  final VoidCallback onDragCancel;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, c) {
        final w = c.maxWidth;
        final barW = w - 10;
        final x = 5 + barW * value.clamp(0.0, 1.0);

        void update(Offset local) {
          onDragUpdate(((local.dx - 5) / barW).clamp(0.0, 1.0));
        }

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (d) =>
              onTap(((d.localPosition.dx - 5) / barW).clamp(0.0, 1.0)),
          onHorizontalDragStart: (d) {
            onDragStart();
            update(d.localPosition);
          },
          onHorizontalDragUpdate: (d) => update(d.localPosition),
          onHorizontalDragEnd: (_) => onDragEnd(),
          onHorizontalDragCancel: onDragCancel,
          child: SizedBox(
            height: 30,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned(
                  left: 5,
                  right: 5,
                  top: 14,
                  child: Container(
                    height: 2.4,
                    decoration: BoxDecoration(
                      color: YbColors.text.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(1),
                    ),
                  ),
                ),
                if (buffered > 0.001)
                  Positioned(
                    left: 5,
                    top: 14,
                    width: barW * buffered.clamp(0.0, 1.0),
                    child: Container(
                      height: 2.4,
                      decoration: BoxDecoration(
                        color: YbColors.text.withValues(alpha: 0.28),
                        borderRadius: BorderRadius.circular(1),
                      ),
                    ),
                  ),
                Positioned(
                  left: 5,
                  top: 14,
                  child: Container(
                    width: (x - 5).clamp(2.0, barW),
                    height: 2,
                    decoration: const BoxDecoration(
                      gradient: YbGradients.goldLine,
                      borderRadius: BorderRadius.all(Radius.circular(1)),
                    ),
                  ),
                ),
                Positioned(
                  left: x - (dragging ? 7.5 : 4),
                  top: 15 - (dragging ? 7.5 : 4),
                  child: AnimatedContainer(
                    duration: YbMotion.fast,
                    curve: YbMotion.curve,
                    width: dragging ? 15 : 8,
                    height: dragging ? 15 : 8,
                    decoration: BoxDecoration(
                      color: YbColors.accent,
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: YbColors.accent.withValues(alpha: 0.5),
                          blurRadius: dragging ? 14 : 6,
                        ),
                      ],
                    ),
                  ),
                ),
                if (dragging)
                  Positioned(
                    left: (x - 34).clamp(0.0, w - 68),
                    top: -58,
                    child: TweenAnimationBuilder<double>(
                      tween: Tween(begin: 0.8, end: 1),
                      duration: YbMotion.base,
                      curve: Curves.easeOutBack,
                      builder: (context, s, child) =>
                          Transform.scale(scale: s, child: child),
                      child: Container(
                        width: 68,
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: YbColors.surfaceAlt,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: YbColors.accent.withValues(alpha: 0.25),
                          ),
                          boxShadow: const [
                            BoxShadow(color: Colors.black54, blurRadius: 12),
                          ],
                        ),
                        child: Text(
                          formatTimecode(
                            Duration(seconds: targetSeconds.round()),
                          ),
                          style: YbText.timecode.copyWith(
                            color: YbColors.accent,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 播放器自绘字形：45° 切角 + 方头笔画的科技线稿，统一 24 画布
enum _GlyphKind {
  back,
  rotate,
  rotatePortrait,
  replay10,
  forward10,
  play,
  pause,
  subtitle,
  speed,
  rewind,
  lock,
  tools,
}

class _Glyph extends StatelessWidget {
  const _Glyph(this.kind, {this.size = 22, this.color, this.weight = 1.65});

  final _GlyphKind kind;
  final double size;
  final Color? color;
  final double weight;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _GlyphPainter(
          kind,
          color ?? YbColors.text.withValues(alpha: 0.82),
          weight,
        ),
      ),
    );
  }
}

class _GlyphPainter extends CustomPainter {
  _GlyphPainter(this.kind, this.color, this.weight);

  final _GlyphKind kind;
  final Color color;
  final double weight;

  Paint get _stroke => Paint()
    ..color = color
    ..style = PaintingStyle.stroke
    ..strokeWidth = weight
    ..strokeCap = StrokeCap.square
    ..strokeJoin = StrokeJoin.miter;

  Paint get _fill => Paint()
    ..color = color
    ..style = PaintingStyle.fill;

  /// 45° 切角矩形：科技面板的基础轮廓
  Path _chamfer(Rect r, double cut) => Path()
    ..moveTo(r.left + cut, r.top)
    ..lineTo(r.right - cut, r.top)
    ..lineTo(r.right, r.top + cut)
    ..lineTo(r.right, r.bottom - cut)
    ..lineTo(r.right - cut, r.bottom)
    ..lineTo(r.left + cut, r.bottom)
    ..lineTo(r.left, r.bottom - cut)
    ..lineTo(r.left, r.top + cut)
    ..close();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 24);
    if (kind == _GlyphKind.back) {
      canvas.drawLine(const Offset(19.0, 12), const Offset(5.4, 12), _stroke);
      canvas.drawPath(
        Path()
          ..moveTo(10.8, 6.0)
          ..lineTo(4.8, 12)
          ..lineTo(10.8, 18.0),
        _stroke,
      );
    } else if (kind == _GlyphKind.play) {
      final path = Path()
        ..moveTo(8.4, 4.8)
        ..lineTo(19.4, 11.6)
        ..lineTo(19.4, 12.4)
        ..lineTo(8.4, 19.2)
        ..close();
      canvas.drawPath(path, _stroke);
    } else if (kind == _GlyphKind.pause) {
      canvas.drawPath(
        _chamfer(const Rect.fromLTWH(6.7, 5.2, 4.3, 13.6), 0.9),
        _fill,
      );
      canvas.drawPath(
        _chamfer(const Rect.fromLTWH(13.0, 5.2, 4.3, 13.6), 0.9),
        _fill,
      );
    } else if (kind == _GlyphKind.replay10 || kind == _GlyphKind.forward10) {
      const center = Offset(12, 12.4);
      const r = 7.3;
      canvas.save();
      if (kind == _GlyphKind.forward10) {
        canvas.translate(24, 0);
        canvas.scale(-1, 1);
      }
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: r),
        -0.22 * pi,
        -1.62 * pi,
        false,
        _stroke,
      );
      _arrow(canvas, center, r, -0.22 * pi, -1, 3.8, 2.4);
      canvas.restore();
      _mark(canvas, '10', const Offset(12.2, 12.9), 9.4);
    } else if (kind == _GlyphKind.tools) {
      // 三条滑杆：选集 / 播放 / 定时共用这一枚入口
      const rows = [(7.0, 9.4), (12.0, 15.2), (17.0, 11.4)];
      for (final row in rows) {
        canvas.drawLine(
          Offset(4.4, row.$1),
          Offset(19.6, row.$1),
          _stroke..strokeWidth = weight * 0.85,
        );
        canvas.drawCircle(Offset(row.$2, row.$1), 1.9, _fill);
      }
    } else if (kind == _GlyphKind.subtitle) {
      canvas.drawPath(
        _chamfer(const Rect.fromLTWH(3.0, 5.8, 18.0, 12.4), 2.2),
        _stroke,
      );
      canvas.drawPath(
        _chamfer(const Rect.fromLTWH(6.2, 12.4, 4.6, 2.6), 0.6),
        _fill,
      );
      canvas.drawPath(
        _chamfer(const Rect.fromLTWH(11.8, 12.4, 6.0, 2.6), 0.6),
        _fill,
      );
    } else if (kind == _GlyphKind.speed || kind == _GlyphKind.rewind) {
      canvas.save();
      if (kind == _GlyphKind.rewind) {
        canvas.translate(24, 0);
        canvas.scale(-1, 1);
      }
      const center = Offset(12, 13.6);
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: 6.2),
        0.82 * pi,
        1.36 * pi,
        false,
        _stroke,
      );
      canvas.drawLine(
        center,
        center + Offset(cos(-0.32 * pi), sin(-0.32 * pi)) * 5.0,
        _stroke..strokeWidth = weight * 1.2,
      );
      canvas.drawCircle(center, weight * 1.15, _fill);
      canvas.restore();
    } else if (kind == _GlyphKind.rotate || kind == _GlyphKind.rotatePortrait) {
      canvas.save();
      if (kind == _GlyphKind.rotatePortrait) {
        canvas.translate(0, 24);
        canvas.scale(1, -1);
      }
      // 四角取景框：进横屏＝铺满；返回竖屏＝内收
      const inset = 3.6;
      const len = 5.4;
      final flip = kind == _GlyphKind.rotatePortrait;
      for (final sx in const [1, -1]) {
        for (final sy in const [1, -1]) {
          final x = sx > 0
              ? (flip ? inset + len : inset)
              : (flip ? 24 - inset - len : 24 - inset);
          final y = sy > 0
              ? (flip ? inset + len : inset)
              : (flip ? 24 - inset - len : 24 - inset);
          final ax = flip ? -sx : sx;
          final ay = flip ? -sy : sy;
          canvas.drawPath(
            Path()
              ..moveTo(x + ax * len, y)
              ..lineTo(x, y)
              ..lineTo(x, y + ay * len),
            _stroke,
          );
        }
      }
    } else if (kind == _GlyphKind.lock) {
      canvas.drawPath(
        _chamfer(const Rect.fromLTWH(6.6, 10.6, 10.8, 8.8), 2.0),
        _stroke,
      );
      canvas.drawArc(
        Rect.fromCircle(center: const Offset(12, 10.7), radius: 3.4),
        pi,
        pi,
        false,
        _stroke,
      );
      canvas.drawLine(
        const Offset(12, 14.3),
        const Offset(12, 16.3),
        _stroke..strokeWidth = weight * 1.25,
      );
    }
    canvas.restore();
  }

  void _arrow(
    Canvas canvas,
    Offset center,
    double r,
    double angle,
    double dir,
    double len,
    double halfW,
  ) {
    final tip = center + Offset(cos(angle), sin(angle)) * r;
    final t = Offset(-sin(angle), cos(angle)) * dir;
    final n = Offset(cos(angle), sin(angle));
    final base = tip - t * len;
    canvas.drawPath(
      Path()
        ..moveTo(tip.dx, tip.dy)
        ..lineTo((base + n * halfW).dx, (base + n * halfW).dy)
        ..lineTo((base - n * halfW).dx, (base - n * halfW).dy)
        ..close(),
      _fill,
    );
  }

  void _mark(Canvas canvas, String text, Offset center, double fontSize) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: color,
          fontSize: fontSize,
          fontWeight: FontWeight.w600,
          height: 1,
          letterSpacing: -0.4,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, center - Offset(tp.width / 2, tp.height / 2));
  }

  @override
  bool shouldRepaint(_GlyphPainter old) =>
      old.kind != kind || old.color != color || old.weight != weight;
}

/// 无底、无环的扁平字形按钮，所有播放操作统一这一种规格
class _GlyphButton extends StatefulWidget {
  const _GlyphButton({
    required this.glyph,
    required this.onTap,
    this.size = 22,
    this.box = 40,
    this.color,
  });

  final _GlyphKind glyph;
  final VoidCallback onTap;
  final double size;
  final double box;
  final Color? color;

  @override
  State<_GlyphButton> createState() => _GlyphButtonState();
}

class _GlyphButtonState extends State<_GlyphButton> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => setState(() => _down = true),
      onTapUp: (_) => setState(() => _down = false),
      onTapCancel: () => setState(() => _down = false),
      onTap: widget.onTap,
      child: SizedBox(
        width: widget.box,
        height: widget.box,
        child: Center(
          child: AnimatedScale(
            scale: _down ? 0.88 : 1,
            duration: const Duration(milliseconds: 110),
            curve: Curves.easeOut,
            child: _Glyph(
              widget.glyph,
              size: widget.size,
              color: widget.color ?? YbColors.text.withValues(alpha: 0.82),
            ),
          ),
        ),
      ),
    );
  }
}

class _GlassCircle extends StatelessWidget {
  const _GlassCircle({
    required this.glyph,
    required this.onTap,
    this.size = 44,
  });

  final _GlyphKind glyph;
  final VoidCallback onTap;
  final double size;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Colors.black.withValues(alpha: 0.28),
          border: Border.all(
            color: YbColors.text.withValues(alpha: 0.08),
            width: 0.8,
          ),
        ),
        child: Center(
          child: _Glyph(
            glyph,
            size: size * 0.44,
            color: YbColors.text.withValues(alpha: 0.88),
          ),
        ),
      ),
    );
  }
}

/// 参数标记：480P / 软解，描边胶囊，不做成一行灰字
class _MetaTags extends StatelessWidget {
  const _MetaTags({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final parts = text
        .split(' · ')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < parts.length; i++) ...[
          if (i > 0) const SizedBox(width: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(3),
              border: Border.all(
                color: YbColors.accent.withValues(alpha: 0.22),
                width: 0.7,
              ),
            ),
            child: Text(
              parts[i],
              style: TextStyle(
                fontSize: 9,
                height: 1.15,
                letterSpacing: 0.4,
                fontWeight: FontWeight.w500,
                color: YbColors.accent.withValues(alpha: 0.7),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// 倍速气泡：宽度与倍速按钮一致，固定高度内可滚动
class _SpeedPop extends StatefulWidget {
  const _SpeedPop({
    required this.width,
    required this.height,
    required this.speeds,
    required this.current,
    required this.onPick,
  });

  final double width;
  final double height;
  final List<double> speeds;
  final double current;
  final ValueChanged<double> onPick;

  @override
  State<_SpeedPop> createState() => _SpeedPopState();
}

class _SpeedPopState extends State<_SpeedPop> {
  static const double _rowStep = 32;

  late final ScrollController _scroll = ScrollController(
    initialScrollOffset: _initialOffset(),
  );

  double _initialOffset() {
    final i = widget.speeds.indexWhere(
      (v) => (v - widget.current).abs() < 0.001,
    );
    if (i < 0) return 0;
    final target = i * _rowStep - (widget.height - _rowStep) / 2;
    final max = (widget.speeds.length * _rowStep - widget.height).clamp(
      0.0,
      9999.0,
    );
    return target.clamp(0.0, max);
  }

  String _label(double v) => v == v.roundToDouble()
      ? '${v.toStringAsFixed(1)}×'
      : '${v.toStringAsFixed(2)}×';

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(11),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
        child: Container(
          width: widget.width,
          height: widget.height,
          color: YbColors.surfaceAlt.withValues(alpha: 0.62),
          child: SingleChildScrollView(
            controller: _scroll,
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final v in widget.speeds)
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => widget.onPick(v),
                    child: Container(
                      height: 30,
                      margin: const EdgeInsets.symmetric(
                        horizontal: 3,
                        vertical: 1,
                      ),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: (v - widget.current).abs() < 0.001
                            ? YbColors.accent.withValues(alpha: 0.16)
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(7),
                      ),
                      child: Text(
                        _label(v),
                        style: YbText.caption.copyWith(
                          fontSize: 11.5,
                          fontWeight: (v - widget.current).abs() < 0.001
                              ? FontWeight.w600
                              : FontWeight.w400,
                          color: (v - widget.current).abs() < 0.001
                              ? YbColors.accent
                              : YbColors.text.withValues(alpha: 0.72),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 自绘字幕：白字 + 黑描边 + 淡衬底，空文本时整块不占位。
/// 不用原生字幕轨，硬解 / 软解两套内核表现一致。
class _SubtitleLine extends StatelessWidget {
  const _SubtitleLine({required this.text, required this.fontSize});

  final String? text;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final value = text;
    if (value == null || value.isEmpty) return const SizedBox.shrink();
    return IgnorePointer(
      child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: MediaQuery.sizeOf(context).width * 0.88,
          ),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.28),
              borderRadius: BorderRadius.circular(5),
            ),
            child: Text(
              value,
              textAlign: TextAlign.center,
              style: YbText.body.copyWith(
                fontSize: fontSize,
                height: 1.32,
                fontWeight: FontWeight.w500,
                color: YbColors.text,
                shadows: const [
                  Shadow(color: Colors.black, blurRadius: 5),
                  Shadow(color: Colors.black, blurRadius: 2),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 播放工具面板：选集 / 字幕 / 播放顺序与连播 / 定时关闭。
/// 与倍速气泡同一套材质（模糊 + 半透明 + 细边框），贴在底栏上方。
class _ToolsPanel extends StatelessWidget {
  const _ToolsPanel({
    required this.tab,
    required this.queue,
    required this.currentIndex,
    required this.mode,
    required this.autoNext,
    required this.sleepMinutes,
    required this.sleepRemaining,
    required this.subEnabled,
    required this.subSizeIdx,
    required this.subLabel,
    required this.subCharset,
    required this.subtitleTracks,
    required this.embeddedTrackId,
    required this.onEmbeddedTrack,
    required this.subLoading,
    required this.hasManualSub,
    required this.audioTracks,
    required this.audioTracksLoading,
    required this.audioHint,
    required this.onTab,
    required this.onPickEpisode,
    required this.onMode,
    required this.onAutoNext,
    required this.onSleep,
    required this.onSubEnabled,
    required this.onSubSize,
    required this.onPickSubtitle,
    required this.onClearManualSub,
    required this.onAudioTrack,
  });

  final _PanelTab tab;
  final List<YbLocalVideo> queue;
  final int currentIndex;
  final _PlaybackMode mode;
  final bool autoNext;
  final int sleepMinutes;
  final int sleepRemaining;
  final bool subEnabled;
  final int subSizeIdx;
  final String? subLabel;
  final String? subCharset;
  final List<YbSubtitleTrack> subtitleTracks;
  final String? embeddedTrackId;
  final ValueChanged<String?> onEmbeddedTrack;
  final bool subLoading;
  final bool hasManualSub;
  final List<YbAudioTrack> audioTracks;
  final bool audioTracksLoading;
  final String audioHint;
  final ValueChanged<_PanelTab> onTab;
  final ValueChanged<int> onPickEpisode;
  final ValueChanged<_PlaybackMode> onMode;
  final ValueChanged<bool> onAutoNext;
  final ValueChanged<int> onSleep;
  final ValueChanged<bool> onSubEnabled;
  final ValueChanged<int> onSubSize;
  final VoidCallback onPickSubtitle;
  final VoidCallback onClearManualSub;
  final ValueChanged<int> onAudioTrack;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
        child: Container(
          padding: const EdgeInsets.fromLTRB(6, 6, 6, 8),
          decoration: BoxDecoration(
            color: YbColors.surfaceAlt.withValues(alpha: 0.72),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: YbColors.text.withValues(alpha: 0.07)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  _tab(_PanelTab.episodes, '选集'),
                  _tab(_PanelTab.subtitle, '字幕'),
                  _tab(_PanelTab.audio, '音轨'),
                  _tab(_PanelTab.playback, '播放'),
                  _tab(_PanelTab.sleep, '定时'),
                ],
              ),
              const SizedBox(height: 5),
              switch (tab) {
                _PanelTab.episodes => SizedBox(
                  height: 156,
                  child: queue.length < 2
                      ? Center(
                          child: Text(
                            '当前文件夹没有其它选集',
                            style: YbText.caption.copyWith(
                              fontSize: 11.5,
                              color: YbColors.text.withValues(alpha: 0.42),
                            ),
                          ),
                        )
                      : ListView.builder(
                          padding: EdgeInsets.zero,
                          itemCount: queue.length,
                          itemBuilder: (_, i) => _episodeRow(i),
                        ),
                ),
                _PanelTab.subtitle => ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.sizeOf(context).height * 0.48,
                  ),
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _section('字幕', [
                          _ToolChip(
                            label: '开',
                            selected: subEnabled,
                            onTap: () => onSubEnabled(true),
                          ),
                          _ToolChip(
                            label: '关',
                            selected: !subEnabled,
                            onTap: () => onSubEnabled(false),
                          ),
                        ]),
                        _section('字号', [
                          for (var i = 0; i < 3; i++)
                            _ToolChip(
                              label: const ['小', '中', '大'][i],
                              selected: subSizeIdx == i,
                              onTap: () => onSubSize(i),
                            ),
                        ]),
                        if (subtitleTracks.isNotEmpty)
                          _section('字幕轨', [
                            _ToolChip(
                              label: '外挂',
                              selected: embeddedTrackId == null,
                              onTap: () => onEmbeddedTrack(null),
                            ),
                            for (final (i, track) in subtitleTracks.indexed)
                              _ToolChip(
                                label:
                                    track.label ??
                                    track.language ??
                                    '内嵌 ${i + 1}',
                                selected: embeddedTrackId == track.id,
                                onTap: () => onEmbeddedTrack(track.id),
                              ),
                          ]),
                        if (embeddedTrackId == null && subCharset != null)
                          _section('编码识别', [
                            Text(subCharset!, style: YbText.caption),
                          ]),
                        if (embeddedTrackId == null)
                          _section('来源', [
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 230),
                              child: Text(
                                subLabel ??
                                    (subEnabled
                                        ? (subLoading ? '读取中…' : '未找到同名字幕')
                                        : '已关闭'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: YbText.caption.copyWith(
                                  fontSize: 11.5,
                                  color: YbColors.text.withValues(alpha: 0.5),
                                ),
                              ),
                            ),
                          ]),
                        Padding(
                          padding: const EdgeInsets.only(
                            left: 6,
                            right: 6,
                            top: 2,
                          ),
                          child: Row(
                            children: [
                              _ToolChip(
                                label: '选择字幕文件',
                                selected: false,
                                onTap: onPickSubtitle,
                              ),
                              if (hasManualSub) ...[
                                const SizedBox(width: 6),
                                _ToolChip(
                                  label: '清除',
                                  selected: false,
                                  onTap: onClearManualSub,
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                _PanelTab.audio => Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (audioTracks.length > 1)
                        _section('音轨', [
                          for (final track in audioTracks)
                            _ToolChip(
                              label: track.label,
                              selected: track.selected,
                              onTap: () => onAudioTrack(track.index),
                            ),
                        ])
                      else
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 10,
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  audioTracksLoading ? '读取中…' : audioHint,
                                  style: YbText.caption.copyWith(
                                    fontSize: 11.5,
                                    color: YbColors.text.withValues(
                                      alpha: 0.42,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      if (audioTracks.length > 1)
                        Padding(
                          padding: const EdgeInsets.only(
                            left: 6,
                            right: 6,
                            top: 2,
                          ),
                          child: Row(
                            children: [
                              Text(
                                '选中即生效，画面不中断',
                                style: YbText.caption.copyWith(
                                  fontSize: 10.5,
                                  color: YbColors.text.withValues(alpha: 0.32),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
                _PanelTab.playback => Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _section('模式', [
                        for (final m in _PlaybackMode.values)
                          _ToolChip(
                            label: m.label,
                            selected: mode == m,
                            onTap: () => onMode(m),
                          ),
                      ]),
                      _section('连播', [
                        _ToolChip(
                          label: '开',
                          selected: autoNext,
                          onTap: () => onAutoNext(true),
                        ),
                        _ToolChip(
                          label: '关',
                          selected: !autoNext,
                          onTap: () => onAutoNext(false),
                        ),
                      ]),
                    ],
                  ),
                ),
                _PanelTab.sleep => Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _section('时长', [
                        _ToolChip(
                          label: '关闭',
                          selected: sleepMinutes == 0,
                          onTap: () => onSleep(0),
                        ),
                        for (final m in const [15, 30, 60])
                          _ToolChip(
                            label: '$m 分钟',
                            selected: sleepMinutes == m,
                            onTap: () => onSleep(m),
                          ),
                        _ToolChip(
                          label: '片尾',
                          selected: sleepMinutes == -1,
                          onTap: () => onSleep(-1),
                        ),
                      ]),
                      if (sleepMinutes > 0)
                        _section('剩余', [
                          Text(
                            _clock(sleepRemaining),
                            style: YbText.timecode.copyWith(
                              fontSize: 12,
                              color: YbColors.accent.withValues(alpha: 0.9),
                            ),
                          ),
                        ]),
                    ],
                  ),
                ),
              },
            ],
          ),
        ),
      ),
    );
  }

  static String _clock(int seconds) {
    final s = seconds < 0 ? 0 : seconds;
    return '${(s ~/ 60).toString().padLeft(2, '0')}:'
        '${(s % 60).toString().padLeft(2, '0')}';
  }

  Widget _tab(_PanelTab value, String label) {
    final selected = tab == value;
    return Expanded(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onTab(value),
        child: Container(
          height: 30,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected
                ? YbColors.accent.withValues(alpha: 0.14)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(7),
          ),
          child: Text(
            label,
            style: YbText.caption.copyWith(
              fontSize: 12,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              color: selected
                  ? YbColors.accent
                  : YbColors.text.withValues(alpha: 0.6),
            ),
          ),
        ),
      ),
    );
  }

  Widget _episodeRow(int i) {
    final v = queue[i];
    final active = i == currentIndex;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => onPickEpisode(i),
      child: Container(
        height: 34,
        margin: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          color: active
              ? YbColors.accent.withValues(alpha: 0.14)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(7),
        ),
        child: Row(
          children: [
            SizedBox(
              width: 22,
              child: Text(
                '${i + 1}',
                style: YbText.timecode.copyWith(
                  fontSize: 10.5,
                  color: active
                      ? YbColors.accent
                      : YbColors.text.withValues(alpha: 0.42),
                ),
              ),
            ),
            Expanded(
              child: Text(
                v.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: YbText.caption.copyWith(
                  fontSize: 12,
                  color: active
                      ? YbColors.accent
                      : YbColors.text.withValues(alpha: 0.78),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              formatClock(v.durationMs),
              style: YbText.timecode.copyWith(
                fontSize: 10.5,
                color: YbColors.text.withValues(alpha: 0.42),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _section(String label, List<Widget> children) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 40,
            child: Text(
              label,
              style: YbText.caption.copyWith(
                fontSize: 11,
                color: YbColors.text.withValues(alpha: 0.42),
              ),
            ),
          ),
          Expanded(child: Wrap(spacing: 6, runSpacing: 6, children: children)),
        ],
      ),
    );
  }
}

/// 工具面板里的选项胶囊
class _ToolChip extends StatelessWidget {
  const _ToolChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: selected
              ? YbColors.accent.withValues(alpha: 0.16)
              : YbColors.text.withValues(alpha: 0.05),
          borderRadius: BorderRadius.circular(YbRadius.pill),
          border: Border.all(
            color: selected
                ? YbColors.accent.withValues(alpha: 0.45)
                : YbColors.text.withValues(alpha: 0.08),
            width: 0.8,
          ),
        ),
        child: Text(
          label,
          style: YbText.caption.copyWith(
            fontSize: 11.5,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            color: selected
                ? YbColors.accent
                : YbColors.text.withValues(alpha: 0.7),
          ),
        ),
      ),
    );
  }
}

/// 横滑 seek 预览：顶部显示目标时间与进度
class _SeekPreview extends StatelessWidget {
  const _SeekPreview({required this.target, required this.duration});

  final Duration target;
  final Duration duration;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.38),
          borderRadius: BorderRadius.circular(YbRadius.pill),
          border: Border.all(color: YbColors.text.withValues(alpha: 0.06)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              formatTimecode(target),
              style: YbText.timecode.copyWith(
                fontSize: 15,
                color: YbColors.accent,
              ),
            ),
            Text(
              ' / ${formatTimecode(duration)}',
              style: YbText.timecode.copyWith(
                fontSize: 12.5,
                color: YbColors.text.withValues(alpha: 0.56),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 亮度 / 音量 HUD：顶部横向胶囊（与 seek 提示同一质感）
class _LevelPill extends StatelessWidget {
  const _LevelPill({required this.brightness, required this.value});

  final bool brightness;
  final double value;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.38),
        borderRadius: BorderRadius.circular(YbRadius.pill),
        border: Border.all(color: YbColors.text.withValues(alpha: 0.06)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            brightness
                ? Icons.wb_sunny_rounded
                : (value <= 0.001
                      ? Icons.volume_off_rounded
                      : Icons.volume_up_rounded),
            size: 15,
            color: YbColors.accent,
          ),
          const SizedBox(width: 10),
          SizedBox(
            width: 104,
            height: 4,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(2),
              child: Stack(
                children: [
                  Positioned.fill(
                    child: ColoredBox(
                      color: YbColors.text.withValues(alpha: 0.18),
                    ),
                  ),
                  Positioned.fill(
                    child: FractionallySizedBox(
                      alignment: Alignment.centerLeft,
                      widthFactor: value.clamp(0.0, 1.0),
                      child: const DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            colors: [YbColors.accentDeep, YbColors.accent],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 10),
          SizedBox(
            width: 24,
            child: Text(
              '${(value * 100).round()}',
              textAlign: TextAlign.right,
              style: YbText.timecode.copyWith(
                fontSize: 12.5,
                color: YbColors.text.withValues(alpha: 0.9),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 亮度 / 音量调节 HUD：竖向进度条 + 当前值
class _LevelHud extends StatelessWidget {
  const _LevelHud({required this.brightness, required this.value});

  final bool brightness;
  final double value;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          brightness
              ? Icons.wb_sunny_rounded
              : (value <= 0.001
                    ? Icons.volume_off_rounded
                    : Icons.volume_up_rounded),
          size: 15,
          color: YbColors.accent.withValues(alpha: 0.92),
        ),
        const SizedBox(height: 10),
        Container(
          width: 3,
          height: 118,
          decoration: BoxDecoration(
            color: YbColors.text.withValues(alpha: 0.18),
            borderRadius: BorderRadius.circular(2),
          ),
          child: Align(
            alignment: Alignment.bottomCenter,
            child: FractionallySizedBox(
              heightFactor: value.clamp(0.0, 1.0),
              child: Container(
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    begin: Alignment.bottomCenter,
                    end: Alignment.topCenter,
                    colors: [YbColors.accentDeep, YbColors.accent],
                  ),
                  borderRadius: BorderRadius.circular(2),
                  boxShadow: [
                    BoxShadow(
                      color: YbColors.accent.withValues(alpha: 0.35),
                      blurRadius: 8,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        Text(
          '${(value * 100).round()}',
          style: YbText.timecode.copyWith(
            fontSize: 10,
            letterSpacing: 0.4,
            color: YbColors.text.withValues(alpha: 0.86),
          ),
        ),
      ],
    );
  }
}
