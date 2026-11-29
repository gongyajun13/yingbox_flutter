import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// 固定的深色 token（方案 A「暗匣 · 暖金」原始值）。
///
/// 只给「永远深色」的场景用：播放页、启动动效、压在封面图上的文字。
/// 会随明暗主题切换的界面，一律用 `context.yb`（[YbPalette]）。
abstract final class YbColors {
  /// 页面底色（自下而上的暖灰渐变两端）
  static const bgTop = Color(0xFF141112);
  static const bgBottom = Color(0xFF0A0A0B);

  static const ink = Color(0xFF0A0A0B);
  static const surface = Color(0xFF161415);
  static const surfaceAlt = Color(0xFF1E1B1B);
  static const line = Color(0xFF2C2825);

  static const text = Color(0xFFF4F1EC);
  static const textMuted = Color(0xFF9C968E);

  /// 低饱和暖金：只用于强调，不做大面积填充
  static const accent = Color(0xFFE8B768);
  static const accentDeep = Color(0xFFC08F45);
  static const danger = Color(0xFFE0605C);

  static const onAccent = Color(0xFF1D1508);
}

/// 一套完整的主题色板：墨匣（深）与素匣（浅）。
///
/// 作为 [ThemeExtension] 挂在 [ThemeData.extensions] 上，页面通过 `context.yb` 取。
@immutable
class YbPalette extends ThemeExtension<YbPalette> {
  const YbPalette({
    required this.brightness,
    required this.bgTop,
    required this.bgBottom,
    required this.ink,
    required this.surface,
    required this.surfaceAlt,
    required this.line,
    required this.text,
    required this.textMuted,
    required this.accent,
    required this.accentDeep,
    required this.onAccent,
    required this.danger,
  });

  /// 深色：暖墨底 + 低饱和暖金
  static const dark = YbPalette(
    brightness: Brightness.dark,
    bgTop: YbColors.bgTop,
    bgBottom: YbColors.bgBottom,
    ink: YbColors.ink,
    surface: YbColors.surface,
    surfaceAlt: YbColors.surfaceAlt,
    line: YbColors.line,
    text: YbColors.text,
    textMuted: YbColors.textMuted,
    accent: YbColors.accent,
    accentDeep: YbColors.accentDeep,
    onAccent: YbColors.onAccent,
    danger: YbColors.danger,
  );

  /// 浅色：纸白微暖底 + 压深一档的鎏金（保证白底上可读）
  static const light = YbPalette(
    brightness: Brightness.light,
    bgTop: Color(0xFFFBFAF7),
    bgBottom: Color(0xFFEFEDE7),
    ink: Color(0xFFF7F6F4),
    surface: Color(0xFFFFFFFF),
    surfaceAlt: Color(0xFFF1EFE9),
    line: Color(0xFFE4E0D9),
    text: Color(0xFF16161A),
    textMuted: Color(0xFF6E6E75),
    accent: Color(0xFFB37C1E),
    accentDeep: Color(0xFF8F6113),
    onAccent: Color(0xFFFFFFFF),
    danger: Color(0xFFC43C3C),
  );

  final Brightness brightness;
  final Color bgTop;
  final Color bgBottom;
  final Color ink;
  final Color surface;
  final Color surfaceAlt;
  final Color line;
  final Color text;
  final Color textMuted;
  final Color accent;
  final Color accentDeep;
  final Color onAccent;
  final Color danger;

  bool get isDark => brightness == Brightness.dark;

  /// 页面底：自上而下的暖色渐变
  LinearGradient get page => LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [bgTop, bgBottom],
  );

  /// 暖金细线：进度、分割
  LinearGradient get goldLine =>
      LinearGradient(colors: [accentDeep, Color.lerp(accent, bgTop, 0.25)!]);

  /// 封面底部压向页面底，让图片与背景自然衔接
  LinearGradient get coverFade => LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    stops: const [0.55, 1],
    colors: [
      Colors.transparent,
      ink.withValues(alpha: isDark ? 0.55 : 0.72),
    ],
  );

  /// 状态栏图标明暗（透明背景）
  SystemUiOverlayStyle get overlayStyle => isDark
      ? const SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          statusBarIconBrightness: Brightness.light,
          statusBarBrightness: Brightness.dark,
          systemNavigationBarColor: Colors.transparent,
          systemNavigationBarIconBrightness: Brightness.light,
        )
      : const SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          statusBarIconBrightness: Brightness.dark,
          statusBarBrightness: Brightness.light,
          systemNavigationBarColor: Colors.transparent,
          systemNavigationBarIconBrightness: Brightness.dark,
        );

  // ---- 文字样式：尺寸字重沿用 YbText，颜色跟随色板 ----

  TextStyle get brand => YbText.brand.copyWith(color: text);
  TextStyle get display => YbText.display.copyWith(color: text);
  TextStyle get title => YbText.title.copyWith(color: text);
  TextStyle get section => YbText.section.copyWith(color: text);
  TextStyle get body => YbText.body.copyWith(color: text);
  TextStyle get bodyMuted => YbText.bodyMuted.copyWith(color: textMuted);
  TextStyle get caption => YbText.caption.copyWith(color: textMuted);
  TextStyle get eyebrow => YbText.eyebrow.copyWith(color: textMuted);
  TextStyle get timecode => YbText.timecode.copyWith(color: text);

  @override
  YbPalette copyWith({
    Brightness? brightness,
    Color? bgTop,
    Color? bgBottom,
    Color? ink,
    Color? surface,
    Color? surfaceAlt,
    Color? line,
    Color? text,
    Color? textMuted,
    Color? accent,
    Color? accentDeep,
    Color? onAccent,
    Color? danger,
  }) {
    return YbPalette(
      brightness: brightness ?? this.brightness,
      bgTop: bgTop ?? this.bgTop,
      bgBottom: bgBottom ?? this.bgBottom,
      ink: ink ?? this.ink,
      surface: surface ?? this.surface,
      surfaceAlt: surfaceAlt ?? this.surfaceAlt,
      line: line ?? this.line,
      text: text ?? this.text,
      textMuted: textMuted ?? this.textMuted,
      accent: accent ?? this.accent,
      accentDeep: accentDeep ?? this.accentDeep,
      onAccent: onAccent ?? this.onAccent,
      danger: danger ?? this.danger,
    );
  }

  @override
  YbPalette lerp(covariant YbPalette? other, double t) {
    if (other == null) return this;
    Color mix(Color a, Color b) => Color.lerp(a, b, t)!;
    return YbPalette(
      brightness: t < 0.5 ? brightness : other.brightness,
      bgTop: mix(bgTop, other.bgTop),
      bgBottom: mix(bgBottom, other.bgBottom),
      ink: mix(ink, other.ink),
      surface: mix(surface, other.surface),
      surfaceAlt: mix(surfaceAlt, other.surfaceAlt),
      line: mix(line, other.line),
      text: mix(text, other.text),
      textMuted: mix(textMuted, other.textMuted),
      accent: mix(accent, other.accent),
      accentDeep: mix(accentDeep, other.accentDeep),
      onAccent: mix(onAccent, other.onAccent),
      danger: mix(danger, other.danger),
    );
  }
}

extension YbThemeContext on BuildContext {
  /// 当前主题色板。深色/浅色/跟随系统都由 `MaterialApp.themeMode` 决定。
  YbPalette get yb => Theme.of(this).extension<YbPalette>() ?? YbPalette.dark;
}

abstract final class YbGradients {
  /// 固定的深色页面底（播放页等永远深色的场景）
  static const page = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [YbColors.bgTop, YbColors.bgBottom],
  );

  /// 封面底部压暗，保证压在画面上的浅色文字可读
  static const coverScrim = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    stops: [0.35, 0.72, 1],
    colors: [Color(0x00000000), Color(0xB3000000), Color(0xE6000000)],
  );

  /// 暖金细线（固定深色版）
  static const goldLine = LinearGradient(
    colors: [Color(0xFFC08F45), Color(0xFFF3D19B)],
  );
}

abstract final class YbSpace {
  static const x1 = 4.0;
  static const x2 = 8.0;
  static const x3 = 12.0;
  static const x4 = 16.0;
  static const x5 = 20.0;
  static const x6 = 24.0;
  static const x8 = 32.0;
}

abstract final class YbRadius {
  static const field = 12.0;
  static const tile = 16.0;
  static const card = 22.0;
  static const sheet = 28.0;
  static const pill = 999.0;
}

/// 动效节奏：短交互 120、常规 200、位移 320、转场 420。
abstract final class YbMotion {
  static const fast = Duration(milliseconds: 120);
  static const base = Duration(milliseconds: 200);
  static const slow = Duration(milliseconds: 320);
  static const hero = Duration(milliseconds: 420);

  /// 主曲线：快出慢收，收尾极稳
  static const curve = Cubic(0.2, 0, 0, 1);
  static const emphasize = Curves.easeOutCubic;
}

/// 字号字重字距的度量（颜色由 [YbPalette] 注入）。
abstract final class YbText {
  /// 品牌字：字重轻、字距大
  static const brand = TextStyle(
    fontSize: 34,
    height: 1.1,
    fontWeight: FontWeight.w300,
    letterSpacing: 10,
    color: YbColors.text,
  );
  static const display = TextStyle(
    fontSize: 28,
    height: 1.2,
    fontWeight: FontWeight.w500,
    letterSpacing: 0.2,
    color: YbColors.text,
  );
  static const title = TextStyle(
    fontSize: 24,
    height: 1.25,
    fontWeight: FontWeight.w600,
    color: YbColors.text,
  );
  static const section = TextStyle(
    fontSize: 17,
    height: 1.3,
    fontWeight: FontWeight.w600,
    color: YbColors.text,
  );
  static const body = TextStyle(
    fontSize: 15,
    height: 1.45,
    color: YbColors.text,
  );
  static const bodyMuted = TextStyle(
    fontSize: 13,
    height: 1.45,
    color: YbColors.textMuted,
  );
  static const caption = TextStyle(
    fontSize: 11,
    height: 1.4,
    color: YbColors.textMuted,
  );

  /// 小标题：全大写英文 / 字距打开
  static const eyebrow = TextStyle(
    fontSize: 10,
    height: 1.4,
    fontWeight: FontWeight.w500,
    letterSpacing: 2.2,
    color: YbColors.textMuted,
  );

  /// 时间码：等宽数字，不跳动
  static const timecode = TextStyle(
    fontSize: 12,
    height: 1.2,
    fontWeight: FontWeight.w500,
    letterSpacing: 0.4,
    color: YbColors.text,
    fontFeatures: [FontFeature.tabularFigures()],
  );
}

abstract final class YbTheme {
  static ThemeData dark() => _build(YbPalette.dark);

  static ThemeData light() => _build(YbPalette.light);

  static ThemeData _build(YbPalette p) {
    final scheme = ColorScheme(
      brightness: p.brightness,
      primary: p.accent,
      onPrimary: p.onAccent,
      secondary: p.accentDeep,
      onSecondary: p.onAccent,
      error: p.danger,
      onError: Colors.white,
      surface: p.surface,
      onSurface: p.text,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: p.brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: p.ink,
      canvasColor: p.ink,
      dividerColor: p.line,
      splashFactory: InkSparkle.splashFactory,
      extensions: [p],
      textTheme: TextTheme(
        headlineSmall: p.title,
        titleMedium: p.section,
        bodyMedium: p.body,
        bodySmall: p.bodyMuted,
        labelSmall: p.caption,
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: p.ink,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        titleTextStyle: p.section,
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: p.surfaceAlt,
        contentTextStyle: p.body,
        behavior: SnackBarBehavior.floating,
      ),
    );
  }
}
