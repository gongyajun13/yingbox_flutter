import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../app/providers.dart';
import '../../../app/router.dart';
import '../../../core/theme/yb_theme.dart';
import 'folder_access_sheet.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return Scaffold(
      body: DecoratedBox(
        decoration: BoxDecoration(gradient: yb.page),
        child: SafeArea(
          bottom: false,
          child: ListView(
            padding: const EdgeInsets.only(bottom: 120),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  YbSpace.x6,
                  YbSpace.x8,
                  YbSpace.x6,
                  YbSpace.x6,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('设置', style: yb.display),
                    const SizedBox(height: YbSpace.x3),
                    const _Hairline(),
                    const SizedBox(height: YbSpace.x2),
                    Text('PREFERENCES', style: yb.eyebrow),
                  ],
                ),
              ),
              _SectionLabel('外观'),
              const Padding(
                padding: EdgeInsets.fromLTRB(
                  YbSpace.x6,
                  0,
                  YbSpace.x6,
                  YbSpace.x2,
                ),
                child: _ThemeModeSwitch(),
              ),
              _SectionLabel('播放'),
              const _DisabledTile(
                icon: Icons.tune_rounded,
                title: '播放偏好',
                hint: 'M2',
              ),
              _SectionLabel('存储'),
              _Tile(
                icon: Icons.folder_outlined,
                title: '可管理文件夹',
                subtitle: '文件夹授权 · 彻底删除文件',
                onTap: () => showFolderAccessSheet(context),
              ),
              const _DisabledTile(
                icon: Icons.sd_storage_outlined,
                title: '存储占用',
                hint: 'M3',
              ),
              if (kDebugMode) ...[
                _SectionLabel('开发者'),
                _Tile(
                  icon: Icons.science_outlined,
                  title: '技术验证页',
                  subtitle: '纹理播放 / 手势 / 长按变速',
                  onTap: () => context.push(YbRoutes.spike),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 外观：跟随系统 / 深色 / 浅色。选中项浮一枚暖金胶囊，切换即时生效并落盘。
class _ThemeModeSwitch extends ConsumerWidget {
  const _ThemeModeSwitch();

  static const _options = [
    (ThemeMode.system, Icons.brightness_auto_rounded, '跟随系统'),
    (ThemeMode.dark, Icons.dark_mode_rounded, '深色'),
    (ThemeMode.light, Icons.light_mode_rounded, '浅色'),
  ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final yb = context.yb;
    final mode = ref.watch(themeModeProvider);

    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: yb.surfaceAlt.withValues(alpha: yb.isDark ? 0.72 : 0.9),
        borderRadius: BorderRadius.circular(YbRadius.pill),
        border: Border.all(
          color: yb.line.withValues(alpha: yb.isDark ? 0.9 : 1),
          width: 0.8,
        ),
      ),
      child: Row(
        children: [
          for (final (value, icon, label) in _options)
            Expanded(
              child: _Segment(
                icon: icon,
                label: label,
                selected: mode == value,
                onTap: () => ref.read(themeModeProvider.notifier).select(value),
              ),
            ),
        ],
      ),
    );
  }
}

class _Segment extends StatelessWidget {
  const _Segment({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    final color = selected ? yb.accent : yb.textMuted;

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: AnimatedContainer(
        duration: YbMotion.base,
        curve: YbMotion.curve,
        height: 40,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(YbRadius.pill),
          color: selected
              ? yb.accent.withValues(alpha: yb.isDark ? 0.16 : 0.14)
              : Colors.transparent,
          border: selected
              ? Border.all(color: yb.accent.withValues(alpha: 0.42), width: 0.8)
              : null,
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 15, color: color),
            const SizedBox(width: 6),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.2,
                letterSpacing: 0.4,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Hairline extends StatelessWidget {
  const _Hairline();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 24,
      height: 1,
      color: context.yb.accent.withValues(alpha: 0.7),
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        YbSpace.x6,
        YbSpace.x6,
        YbSpace.x6,
        YbSpace.x2,
      ),
      child: Text(text, style: context.yb.eyebrow),
    );
  }
}

class _Tile extends StatelessWidget {
  const _Tile({
    required this.icon,
    required this.title,
    required this.subtitle,
    this.trailing,
    this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: YbSpace.x6,
          vertical: YbSpace.x3,
        ),
        child: Row(
          children: [
            Icon(icon, size: 19, color: yb.text.withValues(alpha: 0.7)),
            const SizedBox(width: YbSpace.x3),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: yb.body),
                  const SizedBox(height: 2),
                  Text(subtitle, style: yb.caption),
                ],
              ),
            ),
            trailing ??
                Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: yb.text.withValues(alpha: 0.35),
                ),
          ],
        ),
      ),
    );
  }
}

class _DisabledTile extends StatelessWidget {
  const _DisabledTile({
    required this.icon,
    required this.title,
    required this.hint,
  });

  final IconData icon;
  final String title;
  final String hint;

  @override
  Widget build(BuildContext context) {
    return _Tile(
      icon: icon,
      title: title,
      subtitle: '尚未开放',
      trailing: Text(hint, style: context.yb.caption),
    );
  }
}
