import 'dart:async';
import 'dart:io';
import 'dart:math' show cos, pi, sin;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:yingbox_core/yingbox_core.dart';

import '../../../app/providers.dart';
import '../../../core/layout/yb_orientation.dart';
import '../../../core/system/yb_device_control.dart';
import '../../../core/theme/yb_theme.dart';
import '../../../data/repo/progress_repository.dart';
import '../../home/data/demo_feed.dart';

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
    with TickerProviderStateMixin {
  /// 没有 uri 的演示条目走模拟进度，保持首页概念稿能动；媒体库的真实文件一律走内核。
  bool get _demo => widget.uri == null || widget.uri!.isEmpty;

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

  double get _effectiveSpeed => _speedHud ? 3 : _speed;

  double get _bufferedRatio => _duration.inMilliseconds == 0
      ? 0
      : (_buffered.inMilliseconds / _duration.inMilliseconds).clamp(0.0, 1.0);

  @override
  void initState() {
    super.initState();
    YbOrientation.lockPortrait();
    if (_demo) {
      _duration = _demoDuration;
      _position = _duration * widget.progress.clamp(0.0, 1.0);
      _playing = true;
      _stageSettled = true;
      _startDemoTicker();
    } else {
      _buffering = true;
      _repo = ref.read(progressRepositoryProvider);
      _bindPlayer();
      _saveTimer = Timer.periodic(
        const Duration(seconds: 5),
        (_) => _saveProgress(),
      );
    }
    _scheduleHide();
    _loadDeviceLevels();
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
    _hudTimer?.cancel();
    _speedEntry?.remove();
    _speedEntry = null;
    _ticker?.cancel();
    _saveTimer?.cancel();
    _hideTimer?.cancel();
    if (!_demo) {
      _saveProgress();
      _events?.cancel();
      _player?.dispose();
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

  Future<void> _bindPlayer() async {
    final uri = widget.uri!;
    final repo = _repo;
    var resume = 0;
    if (repo != null) {
      try {
        final saved = await repo.of(uri);
        if (saved != null && saved.positionMs > 5000 && saved.ratio < 0.95) {
          resume = saved.positionMs;
        }
      } catch (_) {
        // 续播读不到就从头发车
      }
    }

    try {
      final engine =
          ybNeedsIjk(uri, displayName: widget.title) ? YbEngine.ijk : YbEngine.exo;
      _engine = engine;
      // 档位随内核变化：超出当前内核上限的倍速回落到就近档
      if (!_speeds.contains(_speed)) {
        _speed = _speeds.where((s) => s <= _speed).lastOrNull ?? 1;
      }
      final player = await YbPlayer.create(engine: engine);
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
      await player.open(uri);
    } catch (e) {
      if (!mounted) return;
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
        if (state == 'ready') {
          _kb.stop();
          // 开播 / 切集就绪后沿用页面倍速，保证底栏显示与实际一致
          if (_speed != 1) _player?.setSpeed(_speed);
          // 画面还没揭幕：先压住声音，等 settled 再起播
          if (!_stageSettled) {
            _pendingPlay = true;
            _player?.pause();
          }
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
      case 'error':
        setState(() {
          _error = event.message ?? '播放失败';
          _playing = false;
          _buffering = false;
        });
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

  /// 倍速：在按钮上方弹出与按钮同宽的气泡，点档即选并收起
  void _toggleSpeedPop() {
    if (_speedEntry != null) {
      _closeSpeedPop();
      return;
    }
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
                  if (v != _speed) {
                    setState(() => _speed = v);
                    _player?.setSpeed(v);
                  }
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
    final uri = widget.uri;
    if (repo == null || uri == null || uri.isEmpty) return;
    if (_ended) {
      repo.remove(uri);
      return;
    }
    if (_duration.inMilliseconds <= 0 || _position.inMilliseconds < 3000) {
      return;
    }
    repo.save(
      uri: uri,
      title: widget.title ?? '',
      positionMs: _position.inMilliseconds,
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
    if (!_playing || _dragging) return;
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
      _player?.play();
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
    final size = WidgetsBinding.instance.platformDispatcher.views.first.physicalSize;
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
      await SystemChrome.setPreferredOrientations(
        const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ],
      );
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      await SystemChrome.setPreferredOrientations(
        const [DeviceOrientation.portraitUp],
      );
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

    return PopScope(
      // 横屏时先回竖屏，不直接退出播放页
      canPop: !_wantFullscreen,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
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
                cover: widget.cover,
                videoId: widget.videoId,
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
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _toggleControls,
                  onLongPressStart: (_) {
                    if (_locked) return;
                    HapticFeedback.mediumImpact();
                    _pulse.repeat();
                    _hideTimer?.cancel();
                    _player?.setSpeed(3);
                    // 长按即进入纯净画面：只留顶部一枚倍速胶囊
                    setState(() {
                      _speedHud = true;
                      _controlsVisible = false;
                    });
                  },
                  onVerticalDragStart: _onVerticalStart,
                  onVerticalDragUpdate: _onVerticalUpdate,
                  onVerticalDragEnd: (_) => _onVerticalEnd(),
                  onVerticalDragCancel: _onVerticalEnd,
                  onLongPressEnd: (_) {
                    if (!_speedHud) return;
                    _pulse.stop();
                    _pulse.reset();
                    _player?.setSpeed(_speed);
                    setState(() => _speedHud = false);
                  },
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
                    final target = _position +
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
                            top: MediaQuery.orientationOf(context) ==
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
                                        widget.title ?? '未命名',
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
                                      widget.title ?? '未命名',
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
                                color:
                                    YbColors.accent.withValues(alpha: 0.95),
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
                                          color: YbColors.accent
                                              .withValues(alpha: 0.9),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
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

              // 横滑 seek：顶部显示目标进度，不压画面中心
              if (_seeking && _seekArmed)
                Align(
                  alignment: Alignment.topCenter,
                  child: SafeArea(
                    bottom: false,
                    child: Padding(
                      padding: EdgeInsets.only(
                        top: MediaQuery.orientationOf(context) ==
                                Orientation.landscape
                            ? 10
                            : 96,
                      ),
                      child: _SeekPreview(
                        target: Duration(
                          milliseconds:
                              (_position.inMilliseconds +
                                      _seekPreview * 1000)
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
          // 首帧前与中途 seek/缓冲都显示，淡入避免闪一下
          if (error == null)
            Center(
              child: AnimatedOpacity(
                opacity: buffering || !settled ? 1 : 0,
                duration: const Duration(milliseconds: 140),
                curve: YbMotion.curve,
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
}

class _Glyph extends StatelessWidget {
  const _Glyph(
    this.kind, {
    this.size = 22,
    this.color,
    this.weight = 1.65,
  });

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
  const _GlassCircle({required this.glyph, required this.onTap, this.size = 44});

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
    final i = widget.speeds.indexWhere((v) => (v - widget.current).abs() < 0.001);
    if (i < 0) return 0;
    final target = i * _rowStep - (widget.height - _rowStep) / 2;
    final max = (widget.speeds.length * _rowStep - widget.height).clamp(0.0, 9999.0);
    return target.clamp(0.0, max);
  }

  String _label(double v) =>
      v == v.roundToDouble() ? '${v.toStringAsFixed(1)}×' : '${v.toStringAsFixed(2)}×';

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
