import 'package:flutter/material.dart';

import '../layout/yb_layout.dart';
import '../theme/yb_theme.dart';

/// 骨架期占位页：与首页同一套排版语言，避免切换 tab 时风格断裂。
class YbPlaceholderPage extends StatelessWidget {
  const YbPlaceholderPage({
    super.key,
    required this.title,
    required this.description,
    this.eyebrow = 'COMING SOON',
    this.actions = const [],
  });

  final String title;
  final String description;
  final String eyebrow;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final yb = context.yb;
    return Scaffold(
      body: DecoratedBox(
        decoration: BoxDecoration(gradient: yb.page),
        child: SafeArea(
          bottom: false,
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: context.layout.contentMaxWidth,
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(
                  YbSpace.x6,
                  YbSpace.x8,
                  YbSpace.x6,
                  YbSpace.x8,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: yb.display),
                    const SizedBox(height: YbSpace.x3),
                    Row(
                      children: [
                        Container(
                          width: 24,
                          height: 1,
                          color: yb.accent.withValues(alpha: 0.7),
                        ),
                        const SizedBox(width: YbSpace.x2),
                        Text(eyebrow, style: yb.eyebrow),
                      ],
                    ),
                    const Spacer(),
                    Text(
                      description,
                      style: yb.bodyMuted.copyWith(height: 1.75),
                    ),
                    for (final action in actions) ...[
                      const SizedBox(height: YbSpace.x3),
                      action,
                    ],
                    const Spacer(flex: 2),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
