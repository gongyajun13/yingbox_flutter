import 'package:flutter/services.dart';

/// 屏幕亮度与媒体音量：走原生通道（MainActivity: yingbox/device）
abstract final class YbDeviceControl {
  static const _ch = MethodChannel('yingbox/device');

  /// 当前是否横向握持（读重力方向，不受系统方向锁影响）
  static Future<bool> isLandscape() async {
    try {
      final v = await _ch
          .invokeMethod<bool>('isLandscape')
          .timeout(const Duration(milliseconds: 600));
      return v ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<double> brightness() async {
    try {
      final v = await _ch.invokeMethod<num>('brightness');
      return (v ?? 0.5).toDouble().clamp(0.0, 1.0);
    } catch (_) {
      return 0.5;
    }
  }

  static Future<void> setBrightness(double value) async {
    try {
      await _ch.invokeMethod('setBrightness', value.clamp(0.02, 1.0));
    } catch (_) {}
  }

  /// 撤销播放页对窗口亮度的覆盖，恢复系统亮度（离开播放页时调用）
  static Future<void> resetBrightness() async {
    try {
      await _ch.invokeMethod('resetBrightness');
    } catch (_) {}
  }

  /// 播放页常亮：只作用于当前 Activity 窗口，退出播放页或退后台不额外耗电
  static Future<void> keepScreenOn(bool on) async {
    try {
      await _ch.invokeMethod('keepScreenOn', on);
    } catch (_) {}
  }

  /// 当前屏幕旋转：0/1/2/3 → 0°/90°/180°/270°
  static Future<int> rotation() async {
    try {
      final v = await _ch.invokeMethod<num>('rotation');
      return v?.toInt() ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// 系统「自动旋转」开关
  static Future<bool> autoRotate() async {
    try {
      final v = await _ch.invokeMethod<bool>('autoRotate');
      return v ?? true;
    } catch (_) {
      return true;
    }
  }

  static Future<double> volume() async {
    try {
      final v = await _ch.invokeMethod<num>('volume');
      return (v ?? 0.5).toDouble().clamp(0.0, 1.0);
    } catch (_) {
      return 0.5;
    }
  }

  static Future<void> setVolume(double value) async {
    try {
      await _ch.invokeMethod('setVolume', value.clamp(0.0, 1.0));
    } catch (_) {}
  }
}
