import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:yingbox_core/yingbox_core.dart';

/// 技术验证页：确认纹理播放 + 手势 overlay + 长按变速的可行性。
/// 仅 debug 构建从「设置 → 开发者」进入，不参与正式信息架构。
class SpikeProbePage extends StatefulWidget {
  const SpikeProbePage({super.key});

  @override
  State<SpikeProbePage> createState() => _ProbeHomePageState();
}

class _ProbeHomePageState extends State<SpikeProbePage> {
  static const bool _autoPlaySample = false;

  static const _sampleUrl =
      'https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_4x3/bipbop_4x3_variant.m3u8';

  YbPlayer? _player;
  StreamSubscription<YbPlayerEvent>? _subscription;

  int _positionMs = 0;
  int _durationMs = 0;
  int _videoWidth = 0;
  int _videoHeight = 0;
  int _videoRotation = 0;
  bool _playing = false;
  bool _prepared = false;
  String? _error;
  String? _currentUri;
  List<YbLocalVideo> _locals = const [];
  bool _loadingLocals = true;

  @override
  void initState() {
    super.initState();
    _boot();
  }

  Future<void> _boot() async {
    try {
      await _ensurePlayer(YbEngine.exo);
      if (mounted) setState(() {});
      // 调试开关：装机后自动播放示例地址，避免自动化点击坐标误差
      if (_autoPlaySample) {
        await Future<void>.delayed(const Duration(seconds: 1));
        await _openUri(_sampleUrl);
      }
      await _loadLocals();
    } on PlatformException catch (e) {
      if (mounted) setState(() => _error = e.message ?? e.code);
    }
  }

  /// 播放内核按容器切换：主流程 ExoPlayer，WMV/ASF/RM/RMVB 换 ijkplayer。
  Future<void> _ensurePlayer(YbEngine engine) async {
    if (_player?.engine == engine) return;
    await _subscription?.cancel();
    _subscription = null;
    await _player?.dispose();
    _player = null;
    final player = await YbPlayer.create(engine: engine);
    _player = player;
    _subscription = player.events.listen(_onEvent);
    if (mounted) setState(() {});
  }

  Future<void> _loadLocals() async {
    setState(() => _loadingLocals = true);
    try {
      final videos = await YbPlayer.listVideos();
      if (mounted) {
        setState(() {
          _locals = videos;
          _loadingLocals = false;
        });
      }
    } on PlatformException catch (e) {
      if (mounted) {
        setState(() {
          _loadingLocals = false;
          _error = '读取本地视频失败：${e.message ?? e.code}';
        });
      }
    }
  }

  void _onEvent(YbPlayerEvent event) {
    if (!mounted) return;
    setState(() {
      switch (event.type) {
        case 'progress':
          _positionMs = event.positionMs;
          _durationMs = event.durationMs;
        case 'playing':
          _playing = event.isPlaying;
        case 'state':
          if (event.state == 'ready') _prepared = true;
          if (event.state == 'ended') _prepared = false;
        case 'videoSize':
          _videoWidth = event.videoWidth;
          _videoHeight = event.videoHeight;
          _videoRotation = event.rotation;
        case 'error':
          _error = event.message;
      }
    });
  }

  Future<void> _openUri(String uri) async {
    await _ensurePlayer(ybNeedsIjk(uri) ? YbEngine.ijk : YbEngine.exo);
    final player = _player;
    if (player == null) return;
    setState(() {
      _error = null;
      _prepared = false;
      _positionMs = 0;
      _durationMs = 0;
      _currentUri = uri;
    });
    await player.open(uri);
  }

  Future<void> _pickVideo() async {
    final uri = await YbPlayer.pickVideo();
    if (uri != null) await _openUri(uri);
  }

  Future<void> _askUrl() async {
    final controller = TextEditingController();
    final url = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('播放链接'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'https://…'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('播放'),
          ),
        ],
      ),
    );
    if (url != null && url.isNotEmpty) await _openUri(url);
  }

  @override
  void dispose() {
    _subscription?.cancel();
    _player?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final player = _player;
    final hasVideo = _videoWidth > 0 && _videoHeight > 0;
    final rotated = _videoRotation == 90 || _videoRotation == 270;
    final aspect = hasVideo
        ? (rotated ? _videoHeight / _videoWidth : _videoWidth / _videoHeight)
        : 16 / 9;

    return Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(
            color: Colors.black,
            child: Center(
              child: player == null
                  ? const CircularProgressIndicator()
                  : AspectRatio(
                      aspectRatio: aspect,
                      child: RotatedBox(
                        quarterTurns: _videoRotation ~/ 90,
                        child: Texture(textureId: player.textureId),
                      ),
                    ),
            ),
          ),
          if (player != null && _currentUri == null) _buildPicker(),
          if (player != null && _currentUri != null)
            _ProbePlayerLayer(
              player: player,
              positionMs: _positionMs,
              durationMs: _durationMs,
              playing: _playing,
              prepared: _prepared,
              engine: player.engine.name,
              videoWidth: _videoWidth,
              videoHeight: _videoHeight,
              error: _error,
            ),
          if (_error != null)
            Align(
              alignment: Alignment.bottomCenter,
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  _error!,
                  style: const TextStyle(color: Color(0xFFFF6B6B)),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildPicker() {
    return SafeArea(
      child: Column(
        children: [
          const SizedBox(height: 36),
          const Text(
            '映匣 · 技术验证',
            style: TextStyle(
              fontSize: 28,
              letterSpacing: 6,
              fontWeight: FontWeight.w300,
            ),
          ),
          const SizedBox(height: 8),
          const Text(
            '纹理播放 / 手势 / 长按变速',
            style: TextStyle(fontSize: 12, color: Colors.white54),
          ),
          const SizedBox(height: 20),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Row(
              children: [
                Expanded(
                  child: FilledButton(
                    onPressed: _pickVideo,
                    child: const Text('选择文件'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => _openUri(_sampleUrl),
                    child: const Text('示例链接'),
                  ),
                ),
                const SizedBox(width: 10),
                IconButton(
                  onPressed: _askUrl,
                  icon: const Icon(Icons.link),
                  tooltip: '输入播放链接',
                ),
                IconButton(
                  onPressed: _loadLocals,
                  icon: const Icon(Icons.refresh),
                  tooltip: '刷新本地视频',
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 20),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '本地视频',
                style: TextStyle(fontSize: 13, color: Colors.white70),
              ),
            ),
          ),
          Expanded(
            child: _loadingLocals
                ? const Center(child: CircularProgressIndicator())
                : _locals.isEmpty
                ? const Center(
                    child: Text(
                      '没有读到本地视频（检查媒体权限）',
                      style: TextStyle(color: Colors.white54, fontSize: 13),
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 8,
                    ),
                    itemCount: _locals.length,
                    separatorBuilder: (_, _) =>
                        const Divider(height: 1, color: Colors.white12),
                    itemBuilder: (context, index) {
                      final video = _locals[index];
                      return ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          video.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 14),
                        ),
                        subtitle: Text(
                          '${_formatMs(video.durationMs)} · '
                          '${(video.sizeBytes / 1024 / 1024).toStringAsFixed(1)} MB',
                          style: const TextStyle(fontSize: 12),
                        ),
                        trailing: const Icon(Icons.play_arrow, size: 20),
                        onTap: () => _openUri(video.uri),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  static String _formatMs(int ms) {
    final seconds = ms ~/ 1000;
    final m = (seconds ~/ 60).toString().padLeft(2, '0');
    final s = (seconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }
}

/// 播放层：自绘控件 + 原始指针手势（长按变速 / 横滑 seek / 单击切控制栏）。
class _ProbePlayerLayer extends StatefulWidget {
  const _ProbePlayerLayer({
    required this.player,
    required this.positionMs,
    required this.durationMs,
    required this.playing,
    required this.prepared,
    required this.engine,
    required this.videoWidth,
    required this.videoHeight,
    required this.error,
  });

  final YbPlayer player;
  final int positionMs;
  final int durationMs;
  final bool playing;
  final bool prepared;
  final String engine;
  final int videoWidth;
  final int videoHeight;
  final String? error;

  @override
  State<_ProbePlayerLayer> createState() => _ProbePlayerLayerState();
}

class _ProbePlayerLayerState extends State<_ProbePlayerLayer> {
  static const _rateLevels = [2.0, 3.0, 4.0, 5.0, 6.0];
  static const _longPressDelay = Duration(milliseconds: 380);
  static const _seekMsPerScreen = 90000.0;

  bool _controlsVisible = true;
  bool _longPressActive = false;
  bool _seeking = false;

  Timer? _longPressTimer;
  Offset _downPosition = Offset.zero;
  double _gestureWidth = 1;

  double _rateValue = 1;
  int _rateIdx = 0;
  double _rateAnchorX = 0;
  double _rateBaseIdx = 0;

  int _seekStartMs = 0;
  int _seekPreviewMs = 0;

  void _onPointerDown(PointerDownEvent event) {
    _downPosition = event.localPosition;
    _gestureWidth = context.size?.width ?? 1;
    _longPressTimer?.cancel();
    _longPressTimer = Timer(_longPressDelay, () {
      if (!mounted || !widget.playing) return;
      setState(() {
        _longPressActive = true;
        _rateBaseIdx = 0;
        _rateIdx = 0;
        _rateAnchorX = _downPosition.dx;
        _rateValue = _rateLevels[0];
      });
      widget.player.setSpeed(_rateLevels[0]);
    });
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (_longPressActive) {
      _updateRate(event.localPosition.dx);
      return;
    }
    final dx = event.localPosition.dx - _downPosition.dx;
    if (_seeking || dx.abs() > 12) {
      if (!_seeking) {
        _seekStartMs = widget.positionMs;
        setState(() => _seeking = true);
      }
      final target =
          _seekStartMs + (dx / _gestureWidth * _seekMsPerScreen).round();
      setState(() {
        _seekPreviewMs = target.clamp(
          0,
          widget.durationMs > 0 ? widget.durationMs : target,
        );
      });
    }
  }

  void _updateRate(double x) {
    final last = _rateLevels.length - 1;
    final dx = x - _rateAnchorX;
    double offset;
    if (dx >= 0) {
      final span = last - _rateBaseIdx;
      final room = math.max(_gestureWidth - _rateAnchorX, 1.0);
      offset = span == 0 ? 0 : (dx / room).clamp(0.0, 1.0) * span;
    } else {
      final span = _rateBaseIdx;
      final room = math.max(_rateAnchorX, 1.0);
      offset = span == 0 ? 0 : (dx / room).clamp(-1.0, 0.0) * span;
    }
    final pos = (_rateBaseIdx + offset).clamp(0.0, last.toDouble());
    final lo = pos.floor();
    final hi = pos.ceil();
    final t = pos - lo;
    final rate = _rateLevels[lo] + (_rateLevels[hi] - _rateLevels[lo]) * t;
    setState(() {
      _rateValue = rate;
      _rateIdx = pos.round();
    });
    widget.player.setSpeed(rate);
  }

  void _onPointerUp(PointerUpEvent event) {
    _longPressTimer?.cancel();
    if (_longPressActive) {
      setState(() {
        _longPressActive = false;
        _rateValue = 1;
      });
      widget.player.setSpeed(1);
      return;
    }
    if (_seeking) {
      setState(() => _seeking = false);
      widget.player.seekTo(Duration(milliseconds: _seekPreviewMs));
      return;
    }
    setState(() => _controlsVisible = !_controlsVisible);
  }

  void _onPointerCancel(PointerCancelEvent event) {
    _longPressTimer?.cancel();
    if (_longPressActive) {
      setState(() {
        _longPressActive = false;
        _rateValue = 1;
      });
      widget.player.setSpeed(1);
    }
    if (_seeking) setState(() => _seeking = false);
  }

  String _format(int ms) {
    final seconds = ms ~/ 1000;
    final h = seconds ~/ 3600;
    final m = (seconds % 3600) ~/ 60;
    final s = seconds % 60;
    final mm = m.toString().padLeft(2, '0');
    final ss = s.toString().padLeft(2, '0');
    return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
  }

  String _rateText(double value) {
    final tenths = (value * 10).round();
    return tenths % 10 == 0
        ? '${tenths ~/ 10}x'
        : '${tenths ~/ 10}.${tenths % 10}x';
  }

  @override
  void dispose() {
    _longPressTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final duration = widget.durationMs;
    final shownPosition = _seeking ? _seekPreviewMs : widget.positionMs;

    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _onPointerDown,
      onPointerMove: _onPointerMove,
      onPointerUp: _onPointerUp,
      onPointerCancel: _onPointerCancel,
      child: Stack(
        children: [
          if (_longPressActive)
            Align(
              alignment: const Alignment(0, -0.55),
              child: _RateBubble(
                value: _rateValue,
                levels: _rateLevels,
                index: _rateIdx,
                format: _rateText,
              ),
            ),
          if (_seeking)
            Align(
              alignment: const Alignment(0, -0.55),
              child: _Pill(
                child: Text(
                  '${_format(_seekPreviewMs)} / ${_format(duration)}',
                  style: const TextStyle(fontSize: 15),
                ),
              ),
            ),
          if (_controlsVisible) ...[
            Align(
              alignment: Alignment.topCenter,
              child: _TopBar(
                title:
                    '技术验证 · ${widget.engine} · ${widget.videoWidth}x${widget.videoHeight}',
              ),
            ),
            Align(
              alignment: Alignment.bottomCenter,
              child: _BottomBar(
                playing: widget.playing,
                positionText:
                    '${_format(shownPosition)} / ${_format(duration)}',
                progress: duration > 0 ? shownPosition / duration : 0,
                onTogglePlay: () {
                  widget.playing ? widget.player.pause() : widget.player.play();
                },
                onSeek: (fraction) {
                  if (duration <= 0) return;
                  widget.player.seekTo(
                    Duration(milliseconds: (duration * fraction).round()),
                  );
                },
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.only(
        top: MediaQuery.paddingOf(context).top + 8,
        left: 16,
        right: 16,
        bottom: 12,
      ),
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xCC000000), Color(0x00000000)],
        ),
      ),
      child: Row(
        children: [
          const Icon(Icons.arrow_back_ios_new, size: 18),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }
}

class _BottomBar extends StatelessWidget {
  const _BottomBar({
    required this.playing,
    required this.positionText,
    required this.progress,
    required this.onTogglePlay,
    required this.onSeek,
  });

  final bool playing;
  final String positionText;
  final double progress;
  final VoidCallback onTogglePlay;
  final ValueChanged<double> onSeek;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.only(
        left: 12,
        right: 12,
        top: 28,
        bottom: MediaQuery.paddingOf(context).bottom + 10,
      ),
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0x00000000), Color(0xB3000000)],
        ),
      ),
      child: Row(
        children: [
          IconButton(
            onPressed: onTogglePlay,
            icon: Icon(playing ? Icons.pause : Icons.play_arrow),
          ),
          Expanded(
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
                overlayShape: SliderComponentShape.noOverlay,
              ),
              child: Slider(value: progress.clamp(0.0, 1.0), onChanged: onSeek),
            ),
          ),
          const SizedBox(width: 4),
          Text(
            positionText,
            style: const TextStyle(
              fontSize: 11,
              color: Colors.white,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

class _RateBubble extends StatelessWidget {
  const _RateBubble({
    required this.value,
    required this.levels,
    required this.index,
    required this.format,
  });

  final double value;
  final List<double> levels;
  final int index;
  final String Function(double) format;

  @override
  Widget build(BuildContext context) {
    return _Pill(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            format(value),
            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
          ),
          const SizedBox(width: 14),
          for (var i = 0; i < levels.length; i++)
            Padding(
              padding: const EdgeInsets.only(right: 10),
              child: Text(
                '${levels[i].toInt()}x',
                style: TextStyle(
                  fontSize: i == index ? 15 : 14,
                  fontWeight: i == index ? FontWeight.bold : FontWeight.normal,
                  color: i == index ? Colors.white : Colors.white54,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  const _Pill({
    required this.child,
    this.padding = const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
  });

  final Widget child;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: const Color(0x99000000),
        borderRadius: BorderRadius.circular(24),
      ),
      child: child,
    );
  }
}
