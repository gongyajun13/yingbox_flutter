import 'package:flutter/material.dart';

import '../../../core/theme/yb_theme.dart';

/// 品牌启动动效。
///
/// 原生启动图（墨底 + 朱砂匣金印）→ Flutter 首帧接同一位置展开：
/// 匣印轻推入场 → 金字「映匣」拉开字距浮现 → 暖金细线划过 → 整体淡出。
/// 只在本次进程首次挂载时演一次。
class YbSplashGate extends StatefulWidget {
  const YbSplashGate({super.key, this.onFinished});

  final VoidCallback? onFinished;

  @override
  State<YbSplashGate> createState() => _YbSplashGateState();
}

class _YbSplashGateState extends State<YbSplashGate>
    with SingleTickerProviderStateMixin {
  static const _duration = Duration(milliseconds: 1300);
  static bool _played = false;

  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: _duration,
  );

  bool _gone = false;

  @override
  void initState() {
    super.initState();
    if (_played) {
      _gone = true;
      return;
    }
    _c.addStatusListener((status) {
      if (status != AnimationStatus.completed || !mounted) return;
      _played = true;
      setState(() => _gone = true);
      widget.onFinished?.call();
    });
    _c.forward();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  double _seg(double t, double a, double b) =>
      ((t - a) / (b - a)).clamp(0.0, 1.0);

  @override
  Widget build(BuildContext context) {
    if (_gone) return const SizedBox.shrink();

    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) {
        final t = _c.value;

        final tileIn = YbMotion.emphasize.transform(_seg(t, 0, 0.24));
        final glow = Curves.easeOut.transform(_seg(t, 0.02, 0.32));
        final word = Curves.easeOut.transform(_seg(t, 0.12, 0.40));
        final eyebrow = Curves.easeOut.transform(_seg(t, 0.20, 0.46));
        final rule = YbMotion.curve.transform(_seg(t, 0.26, 0.52));
        final out = YbMotion.curve.transform(_seg(t, 0.72, 1));

        return IgnorePointer(
          child: Material(
            type: MaterialType.transparency,
            child: Opacity(
              opacity: 1 - out,
              child: Transform.scale(
                scale: 1 + 0.03 * out,
                child: DecoratedBox(
                  decoration: const BoxDecoration(gradient: YbGradients.page),
                  child: Stack(
                    children: [
                      // 中心极淡暖光，随匣印一起亮起
                      Positioned.fill(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: RadialGradient(
                              center: const Alignment(0, -0.08),
                              radius: 0.62,
                              colors: [
                                YbColors.accent.withValues(alpha: 0.10 * glow),
                                YbColors.accent.withValues(alpha: 0.02 * glow),
                                const Color(0x00000000),
                              ],
                              stops: const [0, 0.42, 1],
                            ),
                          ),
                        ),
                      ),
                      Center(
                        child: Transform.translate(
                          offset: const Offset(0, -18),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Opacity(
                                opacity: tileIn,
                                child: Transform.scale(
                                  scale: 0.92 + 0.08 * tileIn,
                                  child: Image.asset(
                                    'assets/brand/app_icon.png',
                                    width: 104,
                                    height: 104,
                                    filterQuality: FilterQuality.medium,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 30),
                              Opacity(
                                opacity: word,
                                child: Transform.translate(
                                  offset: Offset(0, 12 * (1 - word)),
                                  // letterSpacing 会在末字后留白，左移半格回到视觉居中
                                  child: Transform.translate(
                                    offset: Offset((18 - 8 * word) / 2, 0),
                                    child: Text(
                                      '映匣',
                                      style: YbText.brand.copyWith(
                                        fontSize: 30,
                                        letterSpacing: 18 - 8 * word,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 10),
                              Opacity(
                                opacity: eyebrow,
                                child: Text(
                                  'YINGBOX · PRIVATE CINEMA',
                                  style: YbText.eyebrow.copyWith(
                                    fontSize: 9.5,
                                    letterSpacing: 3.4,
                                    color: YbColors.textMuted.withValues(
                                      alpha: 0.85,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 22),
                              Opacity(
                                opacity: rule,
                                child: Container(
                                  width: 56 * rule,
                                  height: 1,
                                  decoration: const BoxDecoration(
                                    gradient: YbGradients.goldLine,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
