import 'package:flutter/widgets.dart';

/// 按「可用宽度」分档，不看设备类型：分屏、折叠、平板都能正确落到同一套规则。
enum YbWindowSize { compact, medium, expanded }

class YbLayout {
  const YbLayout._(this.sizeClass, this.size);

  factory YbLayout.fromSize(Size size) {
    final width = size.width;
    final sizeClass = width < 600
        ? YbWindowSize.compact
        : width < 840
        ? YbWindowSize.medium
        : YbWindowSize.expanded;
    return YbLayout._(sizeClass, size);
  }

  final YbWindowSize sizeClass;
  final Size size;

  bool get isCompact => sizeClass == YbWindowSize.compact;
  bool get isExpanded => sizeClass == YbWindowSize.expanded;

  /// 播放页控件布局看可用区域的长宽关系，而不是设备方向。
  bool get isLandscapeStage => size.width > size.height;

  /// 内容最大宽度：大屏上避免文案拉成一整行。
  double get contentMaxWidth => switch (sizeClass) {
    YbWindowSize.compact => double.infinity,
    YbWindowSize.medium => 720,
    YbWindowSize.expanded => 960,
  };
}

extension YbLayoutX on BuildContext {
  YbLayout get layout => YbLayout.fromSize(MediaQuery.sizeOf(this));

  YbWindowSize get windowSize => layout.sizeClass;
}
