import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../app/router.dart' show routeObserver;
import '../../../core/layout/yb_orientation.dart';
import '../../../core/theme/yb_theme.dart';
import '../../home/state/home_feed.dart';

/// 应用外壳：竖屏、底部四栏。播放页是全屏路由，不在此壳内。
class YbShell extends ConsumerStatefulWidget {
  const YbShell({super.key, required this.shell});

  final StatefulNavigationShell shell;

  @override
  ConsumerState<YbShell> createState() => _YbShellState();
}

class _YbShellState extends ConsumerState<YbShell> with RouteAware {
  @override
  void initState() {
    super.initState();
    YbOrientation.lockPortrait();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 播放页压在根导航上，只有壳层路由能收到它的 push/pop 回调
    routeObserver.subscribe(this, ModalRoute.of(context)!);
  }

  @override
  void didPopNext() {
    // 从播放页/在线页等全屏路由返回：静默刷新续播与最近入库
    ref.read(homeFeedProvider.notifier).reload();
  }

  @override
  void dispose() {
    routeObserver.unsubscribe(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBody: true,
      body: widget.shell,
      bottomNavigationBar: _BottomBar(
        index: widget.shell.currentIndex,
        onSelect: (i) {
          // 切回首页：静默刷新续播与最近入库（IndexedStack 下首页常驻，
          // 不刷新会拿到进入播放页之前的旧数据）
          if (i == 0 && widget.shell.currentIndex != 0) {
            ref.read(homeFeedProvider.notifier).reload();
          }
          widget.shell.goBranch(
            i,
            initialLocation: i == widget.shell.currentIndex,
          );
        },
      ),
    );
  }
}

class _BottomBar extends StatelessWidget {
  const _BottomBar({required this.index, required this.onSelect});

  final int index;
  final ValueChanged<int> onSelect;

  static const _items = [
    (Icons.home_outlined, Icons.home_rounded, '首页'),
    (Icons.video_library_outlined, Icons.video_library_rounded, '媒体库'),
    (Icons.file_download_outlined, Icons.file_download_rounded, '下载'),
    (Icons.tune_rounded, Icons.tune_rounded, '设置'),
  ];

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    final bottom = MediaQuery.paddingOf(context).bottom;
    return ClipRect(
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 22, sigmaY: 22),
        child: Container(
          padding: EdgeInsets.only(bottom: bottom > 0 ? bottom - 4 : 8),
          decoration: BoxDecoration(
            color: yb.isDark
                ? yb.ink.withValues(alpha: 0.78)
                : yb.surface.withValues(alpha: 0.88),
            border: Border(
              top: BorderSide(
                color: yb.isDark
                    ? yb.text.withValues(alpha: 0.06)
                    : yb.line.withValues(alpha: 0.9),
                width: 0.6,
              ),
            ),
          ),
          child: SizedBox(
            height: 60,
            child: Row(
              children: [
                for (var i = 0; i < _items.length; i++)
                  Expanded(
                    child: _NavItem(
                      icon: _items[i].$1,
                      activeIcon: _items[i].$2,
                      label: _items[i].$3,
                      selected: index == i,
                      onTap: () => onSelect(i),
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

class _NavItem extends StatelessWidget {
  const _NavItem({
    required this.icon,
    required this.activeIcon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final IconData activeIcon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    final color = selected ? yb.accent : yb.textMuted.withValues(alpha: 0.85);

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          // 选中时图标背后浮一团暖金光
          AnimatedContainer(
            duration: YbMotion.slow,
            curve: YbMotion.curve,
            width: 40,
            height: 26,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(YbRadius.pill),
              gradient: selected
                  ? RadialGradient(
                      colors: [
                        yb.accent.withValues(alpha: 0.22),
                        yb.accent.withValues(alpha: 0),
                      ],
                    )
                  : null,
            ),
            child: AnimatedScale(
              scale: selected ? 1.06 : 1,
              duration: YbMotion.base,
              curve: YbMotion.curve,
              child: Icon(selected ? activeIcon : icon, size: 22, color: color),
            ),
          ),
          const SizedBox(height: 1),
          AnimatedDefaultTextStyle(
            duration: YbMotion.base,
            curve: YbMotion.curve,
            style: TextStyle(
              fontSize: 10,
              height: 1.2,
              letterSpacing: 0.6,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              color: color,
            ),
            child: Text(label),
          ),
        ],
      ),
    );
  }
}
