import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../core/theme/yb_theme.dart';
import '../features/splash/view/yb_splash_gate.dart';
import 'providers.dart';
import 'router.dart';

class YbApp extends ConsumerWidget {
  const YbApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final router = ref.watch(routerProvider);
    final themeMode = ref.watch(themeModeProvider);
    return MaterialApp.router(
      title: '映匣',
      debugShowCheckedModeBanner: false,
      theme: YbTheme.light(),
      darkTheme: YbTheme.dark(),
      themeMode: themeMode,
      routerConfig: router,
      // 系统字号限幅：0.85–1.3，避免极端字体把播放控件挤出屏幕
      builder: (context, child) {
        final data = MediaQuery.of(context);
        return MediaQuery(
          data: data.copyWith(
            textScaler: data.textScaler.clamp(
              minScaleFactor: 0.85,
              maxScaleFactor: 1.3,
            ),
          ),
          child: Stack(
            children: [child ?? const SizedBox.shrink(), const YbSplashGate()],
          ),
        );
      },
    );
  }
}

/// 供外部深链接调用（后续接 ACTION_VIEW 入口）。
Future<void> openPlayer(GoRouter router, {required String uri, String? title}) {
  return router.push(
    Uri(
      path: YbRoutes.player,
      queryParameters: {'uri': uri, 'title': ?title},
    ).toString(),
  );
}
