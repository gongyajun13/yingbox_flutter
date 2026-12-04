import 'dart:async';

import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../../app/router.dart';
import '../../../core/theme/yb_theme.dart';

class DownloadQueueToast extends StatefulWidget {
  const DownloadQueueToast({
    super.key,
    required this.router,
    required this.child,
  });

  final GoRouter router;
  final Widget child;

  static void show(BuildContext context) {
    context.findAncestorStateOfType<_DownloadQueueToastState>()?._show();
  }

  @override
  State<DownloadQueueToast> createState() => _DownloadQueueToastState();
}

class _DownloadQueueToastState extends State<DownloadQueueToast> {
  Timer? _dismissTimer;

  @override
  void initState() {
    super.initState();
    widget.router.routerDelegate.addListener(_dismiss);
  }

  @override
  void didUpdateWidget(DownloadQueueToast oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.router == widget.router) return;
    oldWidget.router.routerDelegate.removeListener(_dismiss);
    widget.router.routerDelegate.addListener(_dismiss);
  }

  @override
  void dispose() {
    widget.router.routerDelegate.removeListener(_dismiss);
    _dismissTimer?.cancel();
    super.dispose();
  }

  void _show() {
    _dismissTimer?.cancel();
    setState(() {
      _dismissTimer = Timer(const Duration(seconds: 3), _dismiss);
    });
  }

  void _dismiss() {
    if (_dismissTimer == null) return;
    _dismissTimer!.cancel();
    setState(() => _dismissTimer = null);
  }

  void _openDownloads() {
    _dismiss();
    widget.router.go(YbRoutes.downloads);
  }

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.child,
        if (_dismissTimer != null)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: SafeArea(
              bottom: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(
                  YbSpace.x4,
                  YbSpace.x2,
                  YbSpace.x4,
                  0,
                ),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 440),
                    child: Material(
                      color: yb.surfaceAlt,
                      surfaceTintColor: Colors.transparent,
                      elevation: 6,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(YbRadius.tile),
                        side: BorderSide(color: yb.line),
                      ),
                      child: Padding(
                        padding: const EdgeInsetsDirectional.only(
                          start: YbSpace.x3,
                          end: YbSpace.x1,
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.download_done_rounded,
                              color: yb.accent,
                              size: 20,
                            ),
                            const SizedBox(width: YbSpace.x2),
                            Expanded(
                              child: Semantics(
                                liveRegion: true,
                                child: Text('已提交到下载队列', style: yb.body),
                              ),
                            ),
                            TextButton(
                              onPressed: _openDownloads,
                              child: const Text('查看下载'),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
