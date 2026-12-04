import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:yingbox_core/yingbox_core.dart';

import '../core/theme/yb_theme.dart';
import '../features/downloads/state/download_providers.dart';
import '../features/downloads/view/download_queue_toast.dart';
import '../features/library/state/library_providers.dart';
import '../features/splash/view/yb_splash_gate.dart';
import 'providers.dart';
import 'router.dart';

class YbApp extends ConsumerStatefulWidget {
  const YbApp({super.key});

  @override
  ConsumerState<YbApp> createState() => _YbAppState();
}

class _YbAppState extends ConsumerState<YbApp> {
  AppLifecycleListener? _lifecycle;

  bool get _hasDownloads =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    if (_hasDownloads) {
      _lifecycle = AppLifecycleListener(onResume: _startQueue);
      WidgetsBinding.instance.addPostFrameCallback((_) => _startQueue());
    }
  }

  void _startQueue() {
    if (mounted) unawaited(_resumeDownloads());
  }

  Future<void> _resumeDownloads() async {
    try {
      await YbDownloads.startQueue();
    } catch (error) {
      debugPrint('下载队列恢复失败：$error');
    }
  }

  @override
  void dispose() {
    _lifecycle?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_hasDownloads) {
      ref.listen(downloadsProvider, (previous, next) {
        final before = previous?.value;
        final after = next.value;
        if (before == null || after == null) return;
        Set<String> completed(YbDownloadSnapshot snapshot) => {
          for (final task in snapshot.tasks)
            if (task.finished) task.uri,
        };
        if (!setEquals(completed(before), completed(after))) {
          ref.invalidate(libraryControllerProvider);
        }
      });
    }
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
            children: [
              DownloadQueueToast(
                router: router,
                child: child ?? const SizedBox.shrink(),
              ),
              const YbSplashGate(),
            ],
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
