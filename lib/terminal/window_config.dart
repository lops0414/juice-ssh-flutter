import 'package:flutter/services.dart';

import 'terminal_grid_resize.dart';

/// @brief 屏幕配置（转屏）"调整完成"信号。
///
/// 转屏时 Flutter 的 `MediaQuery.size` 会**逐帧**变化（实测一次转屏十几个中间
/// 尺寸，甚至出现过 `106x1` 这种退化值）。终端网格只要跟着中间帧变一次，远端
/// 就会多收一个 `window-change`、多画一遍提示符 —— 也就是用户看到的"重复提示符"。
///
/// Android 只在配置真正切换时回调一次 `Activity.onConfigurationChanged`，那里
/// 的 `screenWidthDp/screenHeightDp` 就是**新方向的全屏尺寸**，正好对应 AGENTS.md
/// 第 2 条要求的"尺寸调整完成"。所以几何的窗口尺寸用这个值，不用 `MediaQuery.size`。
///
/// 通道不可用时（例如单元测试/桌面）[size] 保持 null，页面退回 `MediaQuery.size`。
class WindowConfigWatcher {
  /// @brief 原生通道名（与 `MainActivity.kt` 里的一致）。
  static const MethodChannel channel =
      MethodChannel('juicessh/window_config');

  /// @brief 最近一次配置给出的窗口尺寸（逻辑像素）；未知时为 null。
  Size? size;

  /// @brief 收到新的配置尺寸时回调（转屏完成）。
  void Function(Size size)? onChanged;

  bool _listening = false;

  /// @brief 开始监听；先取一次初值（此时不会触发 [onChanged]）。
  Future<void> start() async {
    if (_listening) return;
    _listening = true;
    channel.setMethodCallHandler((call) async {
      if (call.method != 'config') return null;
      final parsed = _parse(call.arguments);
      if (parsed == null) return null;
      size = parsed;
      reflowLog('config size=${parsed.width.toStringAsFixed(1)}x'
          '${parsed.height.toStringAsFixed(1)}');
      onChanged?.call(parsed);
      return null;
    });
    try {
      final current = await channel.invokeMapMethod<String, dynamic>('current');
      final parsed = _parse(current);
      if (parsed != null) {
        size = parsed;
        reflowLog('config initial size=${parsed.width.toStringAsFixed(1)}x'
            '${parsed.height.toStringAsFixed(1)}');
      }
    } catch (_) {
      // 通道不可用（测试环境/宿主不同）：由页面退回 MediaQuery.size。
    }
  }

  /// @brief 停止监听。
  void stop() {
    if (!_listening) return;
    _listening = false;
    channel.setMethodCallHandler(null);
    onChanged = null;
  }

  static Size? _parse(Object? arguments) {
    if (arguments is! Map) return null;
    final w = arguments['w'];
    final h = arguments['h'];
    if (w is! num || h is! num) return null;
    if (w <= 0 || h <= 0) return null;
    return Size(w.toDouble(), h.toDouble());
  }
}