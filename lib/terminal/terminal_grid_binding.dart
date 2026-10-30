import 'package:flutter/painting.dart';
import 'package:xterm/xterm.dart';

import 'terminal_geometry.dart';
import 'terminal_grid_resize.dart';
import 'terminal_ime_insets.dart';

/// @brief "几何输入 → 网格终值 → 一次 resize"这段逻辑（页面只负责喂输入）。
///
/// 这里是 v2 的第二条红线：**盒子跟键盘动画逐帧走，网格只认终值**。
///
/// 输入里唯一逐帧变化的量是 [sync] 的 `rawIme`（真实 `viewInsets.bottom`）：
/// 它**只**喂给 [TerminalImeInsets] 做"0 ↔ 正"跃迁判定，绝不参与行数计算；
/// 行数用的是 [TerminalImeInsets.height]（终值：上次持久化的稳定高度，冷启动
/// 时是本次动画停下那一刻的 raw —— **不是峰值**）。所以连续 6 帧插值只会得到
/// 同一份几何。
///
/// 盒子（键位条/终端区）的位置与高度由 `TerminalBodyLayout` 交给 Scaffold 决定，
/// 与本类无关：动画期间盒子可能比网格大一点或小一点，允许。
class TerminalGridBinding {
  /// @brief 构造。
  TerminalGridBinding({required this.terminal, required this.ime});

  /// @brief 被驱动尺寸的终端。
  final Terminal terminal;

  /// @brief 键盘终值模型。
  final TerminalImeInsets ime;

  /// @brief 最近一次算出的几何（页面取内边距、诊断用）。
  TerminalGeometry? geometry;

  /// @brief 真正改过几次网格（= 发了几个 `window-change`）。
  int get appliedCount => _applied;
  int _applied = 0;

  /// @brief 最近一次被忽略（退化尺寸）的几何，诊断用。
  String skipped = '';

  /// @brief 同步一帧；返回网格是否真的变了（变了页面要重绘 + 贴底）。
  ///
  /// [screen] / [topInset] 必须是**终值**（转屏完成后的窗口尺寸、状态栏高度）；
  /// [rawIme] 是这一帧实测的 insets（可以逐帧变化）；[keyBarHeight] 是 70 或 0。
  bool sync({
    required Size screen,
    required double topInset,
    required bool landscape,
    required double rawIme,
    required double keyBarHeight,
    required bool keyBarAbove,
    required Size cell,
    required double margin,
  }) {
    if (cell.width <= 0 || cell.height <= 0) return false;

    // 逐帧实测值只在"跃迁"上起作用，返回值是终值。
    final imeHeight = ime.observe(landscape: landscape, raw: rawIme);
    final computed = computeTerminalGeometry(
      screen: screen,
      topInset: topInset,
      imeHeight: imeHeight,
      keyBarHeight: keyBarHeight,
      keyBarAbove: keyBarAbove,
      cell: cell,
      margin: margin,
    );

    // 退化尺寸（转屏动画中间态）不参与任何计算，网格保持上一个完好值。
    if (computed.columns < kMinTerminalColumns ||
        computed.rows < kMinTerminalRows) {
      skipped = '${computed.columns}x${computed.rows}';
      return false;
    }

    geometry = computed;
    if (terminal.viewWidth == computed.columns &&
        terminal.viewHeight == computed.rows) {
      return false;
    }

    _applied++;
    // 一次 resize：网格 + 缓冲重建 + 一个 PTY `window-change`，三者原子。
    TerminalGridResize.apply(
      terminal,
      computed.columns,
      computed.rows,
      pixelWidth: (computed.columns * cell.width).round(),
      pixelHeight: (computed.rows * cell.height).round(),
    );
    return true;
  }
}
