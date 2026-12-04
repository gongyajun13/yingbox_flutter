import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/db/yb_database.dart';
import '../data/repo/progress_repository.dart';

/// 由 bootstrap 打开后按值注入，页面不直接碰 sqflite。
final databaseProvider = Provider<YbDatabase>(
  (ref) => throw StateError('YbDatabase 未注入：请在 main() 里 override'),
);

final progressRepositoryProvider = Provider<ProgressRepository>(
  (ref) => ProgressRepository(ref.watch(databaseProvider)),
);

/// 由 bootstrap 打开后按值注入，页面不直接碰 SharedPreferences。
final preferencesProvider = Provider<SharedPreferences>(
  (ref) => throw StateError('SharedPreferences 未注入：请在 main() 里 override'),
);

/// 明暗主题：跟随系统 / 深色 / 浅色，写回本地偏好。
class ThemeModeController extends Notifier<ThemeMode> {
  static const _key = 'yb.themeMode';

  @override
  ThemeMode build() {
    final raw = ref.watch(preferencesProvider).getString(_key);
    return switch (raw) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
  }

  Future<void> select(ThemeMode mode) async {
    if (state == mode) return;
    state = mode;
    await ref.read(preferencesProvider).setString(_key, mode.name);
  }
}

final themeModeProvider = NotifierProvider<ThemeModeController, ThemeMode>(
  ThemeModeController.new,
);

/// 播放偏好：解码引擎、自动续播、长按倍速默认档。
enum YbEngineMode {
  /// 跟随内容：wmv/rm 等老容器走 ijk 软解，其余 exo 硬解
  auto,
  exo,
  ijk,
}

class YbPlaybackPrefs {
  const YbPlaybackPrefs({
    this.engineMode = YbEngineMode.auto,
    this.autoResume = true,
    this.holdSpeed = 2,
  });

  final YbEngineMode engineMode;
  final bool autoResume;
  final double holdSpeed;
}

class PlaybackPrefsController extends Notifier<YbPlaybackPrefs> {
  static const _engineKey = 'yb.engineMode';
  static const _autoResumeKey = 'yb.autoResume';
  static const _holdSpeedKey = 'yb.holdSpeedDefault';

  @override
  YbPlaybackPrefs build() {
    final prefs = ref.watch(preferencesProvider);
    return YbPlaybackPrefs(
      engineMode: switch (prefs.getString(_engineKey)) {
        'exo' => YbEngineMode.exo,
        'ijk' => YbEngineMode.ijk,
        _ => YbEngineMode.auto,
      },
      autoResume: prefs.getBool(_autoResumeKey) ?? true,
      holdSpeed: prefs.getDouble(_holdSpeedKey) ?? 2,
    );
  }

  Future<void> setEngineMode(YbEngineMode mode) async {
    if (state.engineMode == mode) return;
    state = YbPlaybackPrefs(
      engineMode: mode,
      autoResume: state.autoResume,
      holdSpeed: state.holdSpeed,
    );
    await ref.read(preferencesProvider).setString(_engineKey, mode.name);
  }

  Future<void> setAutoResume(bool value) async {
    if (state.autoResume == value) return;
    state = YbPlaybackPrefs(
      engineMode: state.engineMode,
      autoResume: value,
      holdSpeed: state.holdSpeed,
    );
    await ref.read(preferencesProvider).setBool(_autoResumeKey, value);
  }

  Future<void> setHoldSpeed(double value) async {
    if (state.holdSpeed == value) return;
    state = YbPlaybackPrefs(
      engineMode: state.engineMode,
      autoResume: state.autoResume,
      holdSpeed: value,
    );
    await ref.read(preferencesProvider).setDouble(_holdSpeedKey, value);
  }
}

final playbackPrefsProvider =
    NotifierProvider<PlaybackPrefsController, YbPlaybackPrefs>(
      PlaybackPrefsController.new,
    );
