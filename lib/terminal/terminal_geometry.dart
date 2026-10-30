import 'package:flutter/painting.dart';

import 'terminal_metrics.dart';

/// @brief 终端页的**唯一几何来源**。
///
/// 这一版（v2）把"终端长什么样"从"布局约束 + 媒体查询"里彻底摘出来，改成
/// **一个纯函数**：
///
/// ```
/// 行数/列数 = f(窗口尺寸, 状态栏高度, 键位条高度, 键盘终值高度)
/// ```
///
/// 为什么必须这样：Android 把输入法 inset 做成**逐帧插值**地喂给 Flutter
/// （真机日志实测 `viewInsets.bottom = 5.3 → 336`），原版 JuiceSSH 走 legacy
/// insets 只收到一次终值。于是"跟着 viewInsets 布局"必然在动画期间每帧变一次
/// 尺寸 —— 每变一次就是一次 `Terminal.resize` → 一个 `window-change` →
/// 远端 shell 重画一次提示符（用户看到的"重复提示符 / 多出换行"）。
///
/// 这里改成：只要 [imeHeight] 是**终值**，整个键盘动画期间四个输入都不变，
/// 网格自然恒定，PTY 一个 `window-change` 都不会多发。
///
/// 坐标全部是逻辑像素，原点 = 窗口左上角（本页 `extendBodyBehindAppBar`，
/// 内容从 y=0 开始，状态栏由 [topInset] 让位）。
class TerminalGeometry {
  /// @brief 构造一份几何快照。
  const TerminalGeometry({
    required this.screen,
    required this.topInset,
    required this.imeHeight,
    required this.keyBarHeight,
    required this.keyBarAbove,
    required this.keyBarRect,
    required this.terminalArea,
    required this.viewPadding,
    required this.columns,
    required this.rows,
  });

  /// @brief 全窗口尺寸（逻辑像素）。
  final Size screen;

  /// @brief 状态栏高度。
  final double topInset;

  /// @brief 键盘**终值**高度；0 表示键盘收起。
  final double imeHeight;

  /// @brief 键位条高度；0 表示当前不显示（收起 / 连接中 / 设置为关闭）。
  final double keyBarHeight;

  /// @brief 键位条是否在终端上方（`terminal:keyboard_position == 0`）。
  final bool keyBarAbove;

  /// @brief 键位条矩形。
  final Rect keyBarRect;

  /// @brief 交给 `TerminalView` 的矩形（整块可用区，含不足一格的余量）。
  final Rect terminalArea;

  /// @brief 交给 `TerminalView` 的内边距：把余量吃掉，视口正好 [columns]×[rows]。
  final EdgeInsets viewPadding;

  /// @brief 网格列数（= 要发给 PTY 的列数）。
  final int columns;

  /// @brief 网格行数（= 要发给 PTY 的行数）。
  final int rows;

  /// @brief 键盘顶端 y。
  double get imeTop => screen.height - imeHeight;

  /// @brief 键位条底端是否在键盘顶端之上（验收项：`above=true`）。
  bool get keyBarAboveKeyboard =>
      keyBarHeight <= 0 || keyBarRect.bottom <= imeTop + 0.5;

  /// @brief 键位条诊断行（`REFLOW keybar ...`）。
  String describeKeyBar() {
    final bottom = keyBarRect.bottom;
    return 'keybar dy=${keyBarRect.top.toStringAsFixed(1)} '
        'h=${keyBarHeight.toStringAsFixed(1)} '
        'bottom=${bottom.toStringAsFixed(1)} '
        'screenH=${screen.height.toStringAsFixed(1)} '
        'imeTop=${imeTop.toStringAsFixed(1)} '
        'above=$keyBarAboveKeyboard';
  }

  /// @brief 一行式摘要，供诊断日志使用。
  @override
  String toString() =>
      'grid=${columns}x$rows ime=${imeHeight.toStringAsFixed(1)} '
      'kbd=${keyBarHeight.toStringAsFixed(1)} '
      'area=${terminalArea.top.toStringAsFixed(1)}+'
      '${terminalArea.height.toStringAsFixed(1)}';
}

/// @brief 退化尺寸的下限：低于它一律当"旋转动画中间态"忽略（AGENTS.md 第 3 条）。
const int kMinTerminalColumns = 20;

/// @brief 退化行数下限。
const int kMinTerminalRows = 5;

/// @brief 由四个输入算出整份几何。
///
/// [screen] 必须是**终值**窗口尺寸（见 `TerminalPage._screenSize`）：
/// 转屏动画期间 Flutter 会连续吐出十几个中间尺寸，用中间值算网格就会连续
/// resize —— 那正是"一次转屏多个 `window-change`"的来源。
TerminalGeometry computeTerminalGeometry({
  required Size screen,
  required double topInset,
  required double imeHeight,
  required double keyBarHeight,
  required bool keyBarAbove,
  required Size cell,
  required double margin,
}) {
  final keyBar = keyBarHeight > 0 ? keyBarHeight : 0.0;
  final above = keyBar > 0 && keyBarAbove;
  final below = keyBar > 0 && !keyBarAbove;

  // 终端可用区：状态栏（+ 上方键位条）让出顶部，键盘终值（+ 下方键位条）让出底部。
  final areaTop = topInset + (above ? keyBar : 0);
  final areaBottom =
      screen.height - (imeHeight > 0 ? imeHeight : 0) - (below ? keyBar : 0);
  final areaHeight = (areaBottom - areaTop).clamp(0.0, double.infinity);

  final area = Rect.fromLTWH(0, areaTop, screen.width, areaHeight);

  final fit = fitTerminalGrid(
    available: Size(area.width, area.height),
    cell: cell,
    margin: margin,
  );
  final extraX = area.width - fit.width;
  final extraY = area.height - fit.height;

  return TerminalGeometry(
    screen: screen,
    topInset: topInset,
    imeHeight: imeHeight > 0 ? imeHeight : 0,
    keyBarHeight: keyBar,
    keyBarAbove: above,
    keyBarRect: keyBar > 0
        ? (above
            ? Rect.fromLTWH(0, topInset, screen.width, keyBar)
            : Rect.fromLTWH(
                0,
                areaBottom,
                screen.width,
                keyBar,
              ))
        : Rect.zero,
    terminalArea: area,
    // 余量落到右下角（与 xterm 的视口口径一致）：视口高度/宽度恰好是单元格的
    // 整数倍，滚到底时首行不会被切成半行。
    viewPadding: EdgeInsets.fromLTRB(
      margin,
      margin,
      margin + (extraX > 0 ? extraX : 0),
      margin + (extraY > 0 ? extraY : 0),
    ),
    columns: fit.columns,
    rows: fit.rows,
  );
}