import 'dart:io' show File;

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

/// 「关于与更新」：展示版本号 + 检查更新。
///
/// 检查与下载走蒲公英代理（与原生版同源配置），安装校验交给原生侧完成。
class _AboutUpdateCard extends StatefulWidget {
  const _AboutUpdateCard();

  @override
  State<_AboutUpdateCard> createState() => _AboutUpdateCardState();
}

class _AboutUpdateCardState extends State<_AboutUpdateCard> {
  final YbUpdate _update = YbUpdate();
  YbUpdateConfig? _config;
  bool _checking = false;
  String? _status;
  bool _statusIsError = false;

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

  Future<void> _check() async {
    if (_checking) return;
    setState(() {
      _checking = true;
      _status = null;
      _statusIsError = false;
    });
    try {
      final config = _config ?? await _update.config();
      _config = config;
      if (!config.isConfigured) {
        final page = config.safeDownloadPage;
        final opened = page != null && await _update.openInBrowser(page);
        if (!mounted) return;
        setState(() {
          _status = opened
              ? '更新服务未配置，已打开蒲公英发布页'
              : '更新服务未配置，可在浏览器访问发布页下载';
        });
        return;
      }
      final result = await _update.check(config);
      if (!mounted) return;
      switch (result) {
        case YbUpdateAvailable(:final info):
          setState(() => _checking = false);
          await showModalBottomSheet<void>(
            context: context,
            useRootNavigator: true,
            isScrollControlled: true,
            useSafeArea: true,
            backgroundColor: Colors.transparent,
            builder: (_) => _UpdateSheet(info: info, update: _update),
          );
          return;
        case YbUpdateUpToDate(:final latestVersionName):
          setState(() => _status = '已是最新版本 $latestVersionName');
        case YbUpdateFailed(:final message, :final fallbackToDownloadPage):
          if (fallbackToDownloadPage) {
            // 超时/断网这类可恢复故障：先给确认弹窗，用户同意再跳发布页
            if (!mounted) return;
            final go = await _confirmOpenDownloadPage(context, message);
            if (!mounted) return;
            if (!go) {
              setState(() {
                _status = message;
                _statusIsError = true;
              });
              return;
            }
            final page = config.safeDownloadPage;
            final opened = page != null && await _update.openInBrowser(page);
            if (!mounted) return;
            setState(() {
              _status = opened ? '$message，已打开蒲公英发布页' : message;
              _statusIsError = !opened;
            });
          } else {
            setState(() {
              _status = message;
              _statusIsError = true;
            });
          }
        case YbUpdateNotConfigured():
          setState(() => _status = '更新服务未配置');
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _status = '检查更新失败，请稍后重试';
          _statusIsError = true;
        });
      }
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  /// 检查失败时的兜底确认：是否改用浏览器到蒲公英发布页下载
  Future<bool> _confirmOpenDownloadPage(
    BuildContext context,
    String message,
  ) async {
    final yb = context.yb;
    final go = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          backgroundColor: yb.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(YbRadius.card),
            side: BorderSide(color: yb.line.withValues(alpha: 0.9)),
          ),
          title: Text(
            '检查更新失败',
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: yb.text,
            ),
          ),
          content: Text(
            '$message\n是否打开蒲公英发布页继续下载？',
            style: TextStyle(fontSize: 13, height: 1.6, color: yb.textMuted),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('打开发布页'),
            ),
          ],
        );
      },
    );
    return go ?? false;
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
                  onPressed: _checking ? null : _check,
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
                  child: _checking
                      ? SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.8,
                            valueColor: AlwaysStoppedAnimation(yb.accent),
                          ),
                        )
                      : const Text('检查更新'),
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
                    color: _statusIsError
                        ? yb.danger.withValues(alpha: 0.9)
                        : null,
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

/// 发现新版本后的更新弹层。
///
/// 按钮状态机对齐原生版：立即更新 / 正在下载 / 立即安装 / 去授权安装 /
/// 重试下载 / 打开发布页；强制更新时禁用「稍后」与点空白关闭。
class _UpdateSheet extends StatefulWidget {
  const _UpdateSheet({required this.info, required this.update});

  final YbUpdateInfo info;
  final YbUpdate update;

  @override
  State<_UpdateSheet> createState() => _UpdateSheetState();
}

class _UpdateSheetState extends State<_UpdateSheet>
    with WidgetsBindingObserver {
  static const int _phaseIdle = 0;
  static const int _phaseDownloading = 1;
  static const int _phaseDownloaded = 2;
  static const int _phaseFailed = 3;

  int _phase = _phaseIdle;
  bool _canInstall = false;
  bool _installing = false;
  int _downloaded = 0;
  int _total = 0;
  String? _downloadedPath;
  String? _error;

  YbUpdateInfo get _info => widget.info;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refreshInstallState();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 未知来源授权页回来后刷新可安装状态
    if (state == AppLifecycleState.resumed) _refreshInstallState();
  }

  Future<void> _refreshInstallState() async {
    try {
      final can = await widget.update.canInstall();
      if (!mounted) return;
      setState(() => _canInstall = can);
    } catch (_) {}
  }

  Future<void> _download() async {
    if (_phase == _phaseDownloading) return;
    setState(() {
      _phase = _phaseDownloading;
      _error = null;
      _downloaded = 0;
      _total = _info.fileSize ?? 0;
    });
    try {
      final config = await widget.update.config();
      final file = await widget.update.downloadApk(
        _info,
        (downloaded, total) {
          if (!mounted) return;
          setState(() {
            _downloaded = downloaded;
            _total = total;
          });
        },
        userAgent: config.versionName,
      );
      if (!mounted) return;
      setState(() {
        _phase = _phaseDownloaded;
        _downloadedPath = file.path;
      });
    } on YbUpdateException catch (e) {
      if (!mounted) return;
      setState(() {
        _phase = _phaseFailed;
        _error = e.message;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _phase = _phaseFailed;
        _error = '更新包下载失败，请检查网络后重试';
      });
    }
  }

  void _cancelDownload() {
    widget.update.cancelDownload();
    if (!mounted) return;
    setState(() {
      _phase = _phaseIdle;
      _error = '已取消下载';
    });
  }

  Future<void> _install() async {
    final path = _downloadedPath;
    if (path == null || _installing) return;
    setState(() => _installing = true);
    try {
      await widget.update.installApk(path, _info.versionCode);
      if (mounted) Navigator.of(context, rootNavigator: true).maybePop();
    } on YbUpdateException catch (e) {
      if (!mounted) return;
      // 校验失败说明包不可用，删掉残包回到可重下状态
      final file = File(path);
      if (file.existsSync()) {
        try {
          file.deleteSync();
        } catch (_) {}
      }
      setState(() {
        _downloadedPath = null;
        _phase = _phaseIdle;
        _error = e.message;
      });
    } catch (_) {
      if (mounted) {
        setState(() => _error = '无法拉起系统安装器');
      }
    } finally {
      if (mounted) setState(() => _installing = false);
    }
  }

  Future<void> _openUnknownSources() async {
    try {
      await widget.update.openUnknownSourcesSettings();
    } catch (_) {
      if (mounted) setState(() => _error = '系统没有可用的未知来源设置页面');
    }
  }

  Future<void> _openInstallPage() async {
    if (_info.installUrl.isEmpty) return;
    await widget.update.openInBrowser(_info.installUrl);
  }

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    final info = _info;
    final force = info.forceUpdate;
    return PopScope(
      canPop: !force,
      child: Container(
        margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
        padding: const EdgeInsets.fromLTRB(20, 18, 20, 14),
        decoration: BoxDecoration(
          color: yb.surface,
          borderRadius: BorderRadius.circular(YbRadius.sheet),
          border: Border.all(color: yb.line.withValues(alpha: 0.9), width: 0.8),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '发现新版本 ${info.versionName}',
                    style: TextStyle(
                      fontSize: 16.5,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.4,
                      color: yb.text,
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: YbSpace.x2,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: yb.accent.withValues(alpha: yb.isDark ? 0.16 : 0.12),
                    borderRadius: BorderRadius.circular(YbRadius.pill),
                    border: Border.all(
                      color: yb.accent.withValues(alpha: 0.42),
                      width: 0.8,
                    ),
                  ),
                  child: Text(
                    'V${info.versionCode ?? '-'}',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: yb.accent,
                    ),
                  ),
                ),
              ],
            ),
            if (force) ...[
              const SizedBox(height: 6),
              Text(
                '此版本为强制更新，需要安装后才能继续使用',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.5,
                  color: yb.danger.withValues(alpha: 0.9),
                ),
              ),
            ],
            if (info.description.isNotEmpty) ...[
              const SizedBox(height: 12),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 160),
                child: SingleChildScrollView(
                  child: Text(
                    info.description,
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.6,
                      color: yb.textMuted,
                    ),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 14),
            ...?_buildBody(yb),
            const SizedBox(height: 12),
            Row(
              children: [
                ..._buildPrimary(yb),
                const SizedBox(width: 10),
                ...?_buildSecondary(yb),
              ],
            ),
          ],
        ),
      ),
    );
  }

  List<Widget>? _buildBody(YbPalette yb) {
    switch (_phase) {
      case _phaseDownloading:
        final progress = _total > 0 ? (_downloaded / _total).clamp(0.0, 1.0) : null;
        return [
          ClipRRect(
            borderRadius: BorderRadius.circular(YbRadius.pill),
            child: LinearProgressIndicator(
              value: progress,
              minHeight: 3,
              backgroundColor: yb.line.withValues(alpha: 0.6),
              valueColor: AlwaysStoppedAnimation(yb.accent),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            _total > 0
                ? '正在下载 ${_formatBytes(_downloaded)} / ${_formatBytes(_total)}'
                : '正在下载 ${_formatBytes(_downloaded)}',
            style: TextStyle(fontSize: 12, color: yb.textMuted),
          ),
        ];
      case _phaseDownloaded:
        return [
          Row(
            children: [
              Icon(Icons.check_circle_outline_rounded,
                  size: 15, color: yb.accent),
              const SizedBox(width: 6),
              Text(
                _canInstall ? '已下载并通过校验，可以安装' : '已下载并通过校验，需要先授权安装',
                style: TextStyle(fontSize: 12, color: yb.textMuted),
              ),
            ],
          ),
        ];
      default:
        return _error == null
            ? null
            : [
                Text(
                  _error!,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.5,
                    color: yb.danger.withValues(alpha: 0.9),
                  ),
                ),
              ];
    }
  }

  List<Widget> _buildPrimary(YbPalette yb) {
    final (label, icon, onTap, enabled) = switch (_phase) {
      _phaseDownloading => (
          '正在下载 ${_total > 0 ? '${((_downloaded / _total).clamp(0.0, 1.0) * 100).toStringAsFixed(0)}%' : ''}',
          null,
          null,
          false,
        ),
      _phaseDownloaded when !_canInstall => (
          '去授权安装',
          Icons.shield_outlined,
          _openUnknownSources,
          true,
        ),
      _phaseDownloaded => (
          _installing ? '正在启动安装…' : '立即安装',
          Icons.system_update_alt_rounded,
          _installing ? null : _install,
          true,
        ),
      _phaseFailed => (
          '重试下载',
          Icons.refresh_rounded,
          _download,
          true,
        ),
      _ => (
          '立即更新',
          Icons.download_rounded,
          _download,
          true,
        ),
    };

    Widget button;
    if (enabled) {
      button = FilledButton.icon(
        onPressed: onTap,
        icon: icon == null ? null : Icon(icon, size: 16),
        label: Text(label),
      );
    } else {
      button = FilledButton.icon(
        onPressed: null,
        icon: icon == null
            ? const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 1.8),
              )
            : Icon(icon, size: 16),
        label: Text(label),
      );
    }
    return [
      Expanded(
        child: button,
      ),
    ];
  }

  List<Widget>? _buildSecondary(YbPalette yb) {
    final info = _info;
    final buttons = <Widget>[];
    if (_phase == _phaseDownloading) {
      buttons.add(
        TextButton(
          onPressed: _cancelDownload,
          child: const Text('取消下载'),
        ),
      );
    } else if (_phase == _phaseFailed && info.installUrl.isNotEmpty) {
      buttons.add(
        TextButton(
          onPressed: _openInstallPage,
          child: const Text('打开发布页'),
        ),
      );
    }
    if (info.forceUpdate) return buttons.isEmpty ? null : buttons;
    buttons.add(
      TextButton(
        onPressed: () => Navigator.of(context, rootNavigator: true).maybePop(),
        child: const Text('稍后'),
      ),
    );
    return buttons;
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 MB';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(0)} KB';
    }
    final mb = bytes / (1024 * 1024);
    return mb >= 100 ? '${mb.toStringAsFixed(0)} MB' : '${mb.toStringAsFixed(1)} MB';
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}
