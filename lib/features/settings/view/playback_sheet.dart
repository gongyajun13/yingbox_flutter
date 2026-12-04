import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/providers.dart';
import '../../../core/theme/yb_theme.dart';

/// 「播放偏好」：解码引擎 / 自动续播 / 长按倍速默认档。
///
/// 偏好写 SharedPreferences（providers 全局），播放页在开播、换集、
/// 长按倍速时读取。
Future<void> showPlaybackSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (_) => const PlaybackSheet(),
  );
}

class PlaybackSheet extends ConsumerWidget {
  const PlaybackSheet({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final yb = context.yb;
    final prefs = ref.watch(playbackPrefsProvider);
    final controller = ref.read(playbackPrefsProvider.notifier);
    return Container(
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
          Text(
            '播放偏好',
            style: TextStyle(
              fontSize: 16.5,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.4,
              color: yb.text,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '立即生效，下次播放时按新偏好起播。',
            style: TextStyle(fontSize: 12, height: 1.55, color: yb.textMuted),
          ),
          const SizedBox(height: 14),
          _groupLabel(yb, '解码引擎'),
          const SizedBox(height: 8),
          _ChoiceBar(
            options: const [
              (YbEngineMode.auto, '智能'),
              (YbEngineMode.exo, '硬解优先'),
              (YbEngineMode.ijk, '软解优先'),
            ],
            selected: prefs.engineMode,
            onSelect: controller.setEngineMode,
          ),
          const SizedBox(height: 6),
          Text(
            switch (prefs.engineMode) {
              YbEngineMode.auto => '按内容自动选择：老容器软解，其余硬解',
              YbEngineMode.exo => '强制硬解：wmv/rmvb 等老格式将无法播放',
              YbEngineMode.ijk => '强制软解：兼容性最好，功耗略高',
            },
            style: TextStyle(fontSize: 12, height: 1.5, color: yb.textMuted),
          ),
          const SizedBox(height: 14),
          _SwitchRow(
            label: '自动续播',
            subtitle: '打开视频时跳到上次观看位置',
            value: prefs.autoResume,
            onChanged: controller.setAutoResume,
          ),
          const SizedBox(height: 14),
          _groupLabel(yb, '长按倍速默认档'),
          const SizedBox(height: 8),
          _ChoiceBar(
            options: const [(2.0, '2×'), (3.0, '3×')],
            selected: prefs.holdSpeed,
            onSelect: controller.setHoldSpeed,
          ),
          const SizedBox(height: 6),
          Text(
            '长按画面加速时的起始倍率，长按中仍可左右滑动调节',
            style: TextStyle(fontSize: 12, height: 1.5, color: yb.textMuted),
          ),
        ],
      ),
    );
  }

  Widget _groupLabel(YbPalette yb, String text) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.6,
        color: yb.textMuted,
      ),
    );
  }
}

/// 胶囊选择条：选中项浮暖金胶囊，与外观区的主题切换同款观感。
class _ChoiceBar<T> extends StatelessWidget {
  const _ChoiceBar({
    required this.options,
    required this.selected,
    required this.onSelect,
  });

  final List<(T, String)> options;
  final T selected;
  final Future<void> Function(T value) onSelect;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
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
          for (final (value, label) in options)
            Expanded(
              child: _Segment(
                label: label,
                selected: selected == value,
                onTap: () => onSelect(value),
              ),
            ),
        ],
      ),
    );
  }
}

class _Segment extends StatelessWidget {
  const _Segment({
    required this.label,
    required this.selected,
    required this.onTap,
  });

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
        height: 38,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(YbRadius.pill),
          color: selected
              ? yb.accent.withValues(alpha: yb.isDark ? 0.16 : 0.14)
              : Colors.transparent,
          border: selected
              ? Border.all(color: yb.accent.withValues(alpha: 0.42), width: 0.8)
              : null,
        ),
        alignment: Alignment.center,
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12.5,
            letterSpacing: 0.4,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            color: color,
          ),
        ),
      ),
    );
  }
}

class _SwitchRow extends StatelessWidget {
  const _SwitchRow({
    required this.label,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final String label;
  final String subtitle;
  final bool value;
  final Future<void> Function(bool value) onChanged;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
      decoration: BoxDecoration(
        color: yb.surfaceAlt.withValues(alpha: yb.isDark ? 0.65 : 0.85),
        borderRadius: BorderRadius.circular(YbRadius.tile),
        border: Border.all(color: yb.line.withValues(alpha: 0.7), width: 0.7),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: yb.body),
                const SizedBox(height: 2),
                Text(subtitle, style: yb.caption),
              ],
            ),
          ),
          Switch(
            value: value,
            activeThumbColor: yb.accent,
            onChanged: (v) => onChanged(v),
          ),
        ],
      ),
    );
  }
}
