import 'package:flutter/services.dart';

/// 屏幕方向策略：主页/媒体库固定竖屏，播放页跟随传感器。
abstract final class YbOrientation {
  static const _portrait = [DeviceOrientation.portraitUp];

  /// 应用外壳（首页/媒体库/下载/设置）统一竖向。
  static Future<void> lockPortrait() =>
      SystemChrome.setPreferredOrientations(_portrait);

  /// 播放页放开四个方向，横过来即全屏。
  static Future<void> followSensor() =>
      SystemChrome.setPreferredOrientations(DeviceOrientation.values);
}
