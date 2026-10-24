import 'dart:async';

import 'package:flutter/services.dart';

/// @brief 会话保活：把「有活跃会话」这件事交给 Android 前台服务。
///
/// 背景（真机实测，OnePlus 12 / ColorOS 16）：连上 192.168.3.3 后按 HOME，
/// 系统把进程压成 cached 并直接杀掉 ——
/// `OomAdjuster: App adj change ... to cached state`、
/// `ActivityManager: Killing ... (adj 910): stop ... due to o-stop(40)`、
/// `ApplicationExitInfo reason=13 (OTHER KILLS BY SYSTEM)`。
/// 所以后台掉线不是 socket 断了，而是进程没了。
///
/// 有会话时拉起前台服务（带常驻通知），系统就不再把它当可回收缓存；
/// 会话全部结束后撤掉服务与通知。原版 JuiceSSH 的「保持后台」是同一思路。
class TerminalKeepAlive {
  /// @brief 私有构造：全部是静态方法。
  TerminalKeepAlive._();

  /// @brief 与 MainActivity 约定的通道名。
  static const MethodChannel _channel = MethodChannel('juicessh/keepalive');

  /// @brief 上一次同步时的活跃会话数。
  static int _active = 0;

  /// @brief 当前活跃会话数（调试用）。
  static int get activeSessions => _active;

  /// @brief 按活跃会话数启动/停止前台服务。
  ///
  /// 平台通道不可用时（单元测试、桌面端）静默忽略 —— 保活是增强项，
  /// 不能因为它让连接流程抛异常。
  static Future<void> sync(int activeSessions) async {
    if (activeSessions == _active) return;
    _active = activeSessions;
    try {
      if (activeSessions > 0) {
        await _channel.invokeMethod<void>('start', <String, Object?>{
          'title': 'JuiceSSH',
          'text': activeSessions == 1
              ? '1 个会话正在运行'
              : '$activeSessions 个会话正在运行',
        });
      } else {
        await _channel.invokeMethod<void>('stop');
      }
    } on MissingPluginException {
      // 没有原生实现（测试/桌面），忽略。
    } on PlatformException {
      // 系统拒绝了前台服务（例如被用户禁用），忽略，不影响会话本身。
    }
  }

  /// @brief 本应用是否已被排除出电池优化（ColorOS 的「完全允许后台行为」）。
  static Future<bool> isIgnoringBatteryOptimizations() async {
    try {
      final result =
          await _channel.invokeMethod<bool>('ignoringBatteryOptimizations');
      return result ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// @brief 弹系统的「允许应用在后台运行？」授权框。
  ///
  /// 返回 false 表示系统没有这道授权入口（部分 ROM），调用方应退回到
  /// [openBatterySettings]。
  static Future<bool> requestIgnoreBatteryOptimizations() async {
    try {
      final result = await _channel
          .invokeMethod<bool>('requestIgnoreBatteryOptimizations');
      return result ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// @brief 打开系统里本应用的详情页（电池/自启动开关在它的下一级）。
  static Future<bool> openBatterySettings() async {
    try {
      final result = await _channel.invokeMethod<bool>('openBatterySettings');
      return result ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}
