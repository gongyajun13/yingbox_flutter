import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../core/theme/yb_theme.dart';
import '../dev/spike_probe_page.dart';
import '../features/downloads/view/downloads_page.dart';
import '../features/home/view/home_page.dart';
import '../features/library/view/library_page.dart';
import '../features/online/view/online_page.dart';
import '../features/player/view/player_page.dart';
import '../features/settings/view/settings_page.dart';
import '../features/shell/view/yb_shell.dart';

abstract final class YbRoutes {
  static const home = '/';
  static const library = '/library';
  static const downloads = '/downloads';
  static const settings = '/settings';
  static const online = '/online';
  static const player = '/player';
  static const spike = '/dev/spike';
}

final _rootKey = GlobalKey<NavigatorState>(debugLabel: 'root');

/// 全局路由观察者：首页用它感知播放页/在线页返回等可见性变化。
final routeObserver = RouteObserver<ModalRoute<void>>();

final routerProvider = Provider<GoRouter>((ref) {
  return GoRouter(
    navigatorKey: _rootKey,
    initialLocation: YbRoutes.home,
    observers: [routeObserver],
    routes: [
      StatefulShellRoute.indexedStack(
        builder: (context, state, shell) => YbShell(shell: shell),
        branches: [
          StatefulShellBranch(
            routes: [
              GoRoute(path: YbRoutes.home, builder: (_, _) => const HomePage()),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: YbRoutes.library,
                builder: (_, _) => const LibraryPage(),
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: YbRoutes.downloads,
                builder: (_, _) => const DownloadsPage(),
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: YbRoutes.settings,
                builder: (_, _) => const SettingsPage(),
              ),
            ],
          ),
        ],
      ),
      GoRoute(
        path: YbRoutes.online,
        parentNavigatorKey: _rootKey,
        builder: (_, _) => const OnlinePage(),
      ),
      GoRoute(
        path: YbRoutes.player,
        parentNavigatorKey: _rootKey,
        pageBuilder: (_, state) {
          final q = state.uri.queryParameters;
          return CustomTransitionPage<void>(
            key: state.pageKey,
            transitionDuration: YbMotion.fast,
            reverseTransitionDuration: const Duration(milliseconds: 320),
            child: PlayerPage(
              uri: q['uri'],
              title: q['title'],
              cover: q['cover'],
              videoId: q['id'],
              progress: double.tryParse(q['progress'] ?? '') ?? 0,
              durationText: q['duration'],
            ),
            transitionsBuilder: (context, animation, secondary, child) {
              final curved = CurvedAnimation(
                parent: animation,
                curve: YbMotion.curve,
              );
              return AnimatedBuilder(
                animation: animation,
                builder: (context, _) {
                  // 进入：页面立即满不透明，用一层墨黑幕快速揭开，
                  // 避免下层媒体库透过淡入叠影；返回：正常淡出。
                  final entering = animation.status != AnimationStatus.reverse;
                  return Stack(
                    children: [
                      FadeTransition(
                        opacity: entering ? kAlwaysCompleteAnimation : curved,
                        child: child,
                      ),
                      // 黑幕只在揭幕过程中存在，且永不拦截手势
                      if (entering && animation.value < 1)
                        Positioned.fill(
                          child: IgnorePointer(
                            child: FadeTransition(
                              opacity: ReverseAnimation(curved),
                              child: const ColoredBox(color: YbColors.bgBottom),
                            ),
                          ),
                        ),
                    ],
                  );
                },
              );
            },
          );
        },
      ),
      if (kDebugMode)
        GoRoute(
          path: YbRoutes.spike,
          parentNavigatorKey: _rootKey,
          builder: (_, _) => const SpikeProbePage(),
        ),
    ],
  );
});
