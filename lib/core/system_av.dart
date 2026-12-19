import 'package:flutter/services.dart';

/// 系统亮度与系统媒体音量桥接（Android / iOS 原生通道 `sourin/system_av`）。
///
/// 非移动平台或未注册原生实现时静默回退，不向外抛异常。
class SystemAv {
  SystemAv._();

  static const MethodChannel channel = MethodChannel('sourin/system_av');

  /// 读取当前系统/窗口亮度（0.0 ~ 1.0）；不可用时返回 null。
  static Future<double?> getBrightness() async {
    try {
      final raw = await channel.invokeMethod<num>('getBrightness');
      if (raw == null) return null;
      return raw.toDouble().clamp(0.0, 1.0);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// 设置当前播放窗口/屏幕亮度（0.0 ~ 1.0）；返回原生通道是否已接管。
  static Future<bool> setBrightness(double value) async {
    final clamped = value.clamp(0.0, 1.0);
    try {
      final ok = await channel.invokeMethod<bool>(
        'setBrightness',
        <String, Object>{'value': clamped},
      );
      return ok ?? true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 退出播放页时恢复系统默认亮度。
  static Future<void> resetBrightness() async {
    try {
      await channel.invokeMethod<void>('resetBrightness');
    } on MissingPluginException {
      // 非移动平台静默忽略
    } on PlatformException {
      // 原生异常静默忽略
    }
  }

  /// 读取当前系统媒体音量（0.0 ~ 1.0）；不可用时返回 null。
  static Future<double?> getVolume() async {
    try {
      final raw = await channel.invokeMethod<num>('getVolume');
      if (raw == null) return null;
      return raw.toDouble().clamp(0.0, 1.0);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// 设置当前系统媒体音量（0.0 ~ 1.0）；返回原生通道是否已接管。
  static Future<bool> setVolume(double value) async {
    final clamped = value.clamp(0.0, 1.0);
    try {
      final ok = await channel.invokeMethod<bool>(
        'setVolume',
        <String, Object>{'value': clamped},
      );
      return ok ?? true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}
