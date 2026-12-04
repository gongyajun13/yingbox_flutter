
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../app/providers.dart';
import '../../../app/router.dart';
import '../../../core/theme/yb_theme.dart';
import '../../update/yb_update.dart';
import 'folder_access_sheet.dart';
import 'playback_sheet.dart';
import 'storage_sheet.dart';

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
              _Tile(
                icon: Icons.tune_rounded,
                title: '播放偏好',
                subtitle: '解码引擎 · 自动续播 · 长按倍速',
                onTap: () => showPlaybackSheet(context),
              ),
              _SectionLabel('存储'),
              _Tile(
                icon: Icons.folder_outlined,
                title: '可管理文件夹',
                subtitle: '文件夹授权 · 彻底删除文件',
                onTap: () => showFolderAccessSheet(context),
              ),
              _Tile(
                icon: Icons.sd_storage_outlined,
                title: '存储占用',
                subtitle: '下载视频 · 缓存明细 · 一键清理',
                onTap: () => showStorageSheet(context),
              ),
              _SectionLabel('关于与更新'),
              const _AboutUpdateCard(),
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
    this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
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

/// 「关于与更新」：展示版本号 + 确认后跳转蒲公英发布页获取新版本。
///
/// 不做应用内检查与下载，由用户在浏览器完成下载安装。
class _AboutUpdateCard extends StatefulWidget {
  const _AboutUpdateCard();

  @override
  State<_AboutUpdateCard> createState() => _AboutUpdateCardState();
}

class _AboutUpdateCardState extends State<_AboutUpdateCard> {
  final YbUpdate _update = YbUpdate();
  YbUpdateConfig? _config;
  bool _opening = false;
  String? _status;

  @override
  void initState() {
    super.initState();
    _loadVersion();
  }

  Future<void> _loadVersion() async {
    try {
      final config = await _update.config();
      if (!mounted) return;
      setState(() => _config = config);
    } catch (_) {
      // 版本号拿不到就保持占位，不影响其它功能
    }
  }

  /// 确认后跳转蒲公英发布页，由用户在浏览器完成下载安装。
  Future<void> _openDownloadPage() async {
    if (_opening) return;
    try {
      final config = _config ?? await _update.config();
      _config = config;
      final page = config.safeDownloadPage;
      if (!mounted) return;
      final go = await showDialog<bool>(
        context: context,
        builder: (dialogContext) {
          final yb = dialogContext.yb;
          return AlertDialog(
            backgroundColor: yb.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(YbRadius.card),
              side: BorderSide(color: yb.line.withValues(alpha: 0.9)),
            ),
            title: Text(
              '获取新版本',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: yb.text,
              ),
            ),
            content: Text(
              '将前往蒲公英发布页下载最新版本，继续吗？',
              style: TextStyle(fontSize: 13, height: 1.6, color: yb.textMuted),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: const Text('前往'),
              ),
            ],
          );
        },
      );
      if (go != true || !mounted) return;
      setState(() => _opening = true);
      final opened = page != null && await _update.openInBrowser(page);
      if (!mounted) return;
      setState(() {
        _opening = false;
        _status = opened ? null : '无法打开浏览器，可在蒲公英官网手动下载映匣';
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _opening = false;
          _status = '打开发布页失败，请稍后重试';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    final config = _config;
    return Padding(
      padding: const EdgeInsets.fromLTRB(YbSpace.x6, 0, YbSpace.x6, YbSpace.x2),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: YbSpace.x4, vertical: YbSpace.x3),
        decoration: BoxDecoration(
          color: yb.surfaceAlt.withValues(alpha: yb.isDark ? 0.65 : 0.85),
          borderRadius: BorderRadius.circular(YbRadius.tile),
          border: Border.all(color: yb.line.withValues(alpha: 0.7), width: 0.7),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.info_outline_rounded,
                  size: 19,
                  color: yb.text.withValues(alpha: 0.7),
                ),
                const SizedBox(width: YbSpace.x3),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('映匣', style: yb.body),
                      const SizedBox(height: 2),
                      Text(
                        config == null
                            ? '正在读取版本…'
                            : '${config.versionName} · 版本代码 ${config.versionCode}',
                        style: yb.caption,
                      ),
                    ],
                  ),
                ),
                TextButton(
                  onPressed: _opening ? null : _openDownloadPage,
                  style: TextButton.styleFrom(
                    foregroundColor: yb.accent,
                    padding: const EdgeInsets.symmetric(horizontal: YbSpace.x2),
                    minimumSize: const Size(64, 36),
                    textStyle: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.3,
                    ),
                  ),
                  child: _opening
                      ? SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.8,
                            valueColor: AlwaysStoppedAnimation(yb.accent),
                          ),
                        )
                      : const Text('获取新版本'),
                ),
              ],
            ),
            if (_status != null) ...[
              const SizedBox(height: 4),
              Padding(
                padding: const EdgeInsets.only(left: YbSpace.x2),
                child: Text(
                  _status!,
                  style: yb.caption.copyWith(
                    color: yb.danger.withValues(alpha: 0.9),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

