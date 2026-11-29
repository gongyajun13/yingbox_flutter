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
