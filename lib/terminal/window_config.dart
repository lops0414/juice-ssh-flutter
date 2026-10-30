import 'package:flutter/services.dart';

import 'terminal_grid_resize.dart';

/// @brief 屏幕配置（转屏）"调整完成"信号 —— **只给信号，不给尺寸**。
///
/// 转屏时 Flutter 的 `MediaQuery.size` 会**逐帧**变化（实测一次转屏十几个中间
/// 尺寸，甚至出现过 `106x1` 这种退化值）。终端网格只要跟着中间帧变一次，远端
/// 就会多收一个 `window-change`、多画一遍提示符 —— 也就是用户看到的"重复提示符"。
///
/// 但**信号**和**尺寸**必须分开（第 361 轮修掉的 bug）：
///
/// Android 只在配置真正切换时回调一次 `Activity.onConfigurationChanged`，那个时刻
/// 就是 AGENTS.md 第 2 条要求的"尺寸调整完成" —— 所以它适合当**触发点**。
/// 它**不适合**当尺寸来源：`resources.displayMetrics` / `screenWidthDp/screenHeightDp`
/// 是"扣掉系统装饰之后的内容区"，实测 `411.4x841.5`，而 Flutter 窗口（几何函数的
/// 输入）是 `411.4x890.3`（含状态栏）。两套口径混用会同时踩两个坑：
///
/// * 几何函数自己还会再让出一次状态栏高度 → **状态栏被扣两次**；
/// * 用配置尺寸算 `imeTop` 得到的 `842 − 312.4 = 529.6` 与真实键盘顶端
///   `890.3 − 312.4 = 577.9` 差 48.3dp → `keybarReal` 自报 `above=false`（假的，
///   实际键位条就贴在键盘上沿）；
/// * 启动首帧用 `MediaQuery.size`（`grid=87x77`）、配置通道一到又用配置尺寸
///   （`grid=87x72`）→ 白白多一次 resize（`applied=2`，重复提示符指纹）。
///
/// 所以：**几何只有 `MediaQuery.size` 一个来源**（[WindowConfigWatcher.onChanged]
/// 的文档里写清了这一点），本类只负责在"配置完成"时敲一下钟。
class WindowConfigWatcher {
  /// @brief 原生通道名（与 `MainActivity.kt` 里的一致）。
  static const MethodChannel channel =
      MethodChannel('juicessh/window_config');

  /// @brief 收到"配置调整完成"信号时回调（**不含任何尺寸**）。
  VoidCallback? onChanged;

  /// @brief 收到过几次信号（诊断：证明信号到了、但没有改几何）。
  int signals = 0;

  bool _listening = false;

  /// @brief 开始监听；顺带确认通道可用（**不取尺寸**）。
  Future<void> start() async {
    if (_listening) return;
    _listening = true;
    channel.setMethodCallHandler((call) async {
      if (call.method != 'config') return null;
      signals++;
      // 载荷里只剩 orientation/densityDpi/fontScale（原生已不再提供 w/h）：
      // 一律只当日志与信号，几何一个数字都不取。
      final ori = call.arguments is Map
          ? (call.arguments as Map)['orientation']
          : null;
      reflowLog('config signal #$signals ori=$ori（仅"调整完成"信号，几何尺寸取自窗口）');
      onChanged?.call();
      return null;
    });
    try {
      final current = await channel.invokeMapMethod<String, dynamic>('current');
      if (current == null) return;
      reflowLog('config channel ok ori=${current['orientation']} '
          '（不采用原生尺寸）');
    } catch (_) {
      // 通道不可用（测试环境/宿主不同）：只是少一个触发点，
      // `MediaQuery` 自己也会在配置切换后重建页面。
    }
  }

  /// @brief 停止监听。
  void stop() {
    if (!_listening) return;
    _listening = false;
    channel.setMethodCallHandler(null);
    onChanged = null;
  }
}
