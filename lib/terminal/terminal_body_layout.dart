import 'package:flutter/material.dart';

/// @brief 终端页的**盒子**：位置和高度全部交给 Flutter 的 `Scaffold` + `Column`。
///
/// ## 为什么不再自己摆盒子
///
/// v2 第一阶段用 `Stack` + `Positioned.fromRect`，按"预测的键盘终值"手工摆键位条，
/// 结果一旦预测与真实 insets 不一致（键位条模式下输入法其实没弹、或输入法高度和
/// 缓存不同），键位条下面就留出一条和键盘等高的空白。用户实测两种状态都出现过。
///
/// 盒子必须跟着**逐帧实测的 insets** 走 —— 这件事 Flutter 的
/// `Scaffold(resizeToAvoidBottomInset: true)` 已经做对了，而且动画平滑（用户明确
/// 要求保留动画）。所以这里回到最朴素的 `Column`：
///
/// * 键位条（70dp 固定高）是 body 的**最后一行**（下置）或**第一行**（上置）；
/// * 终端区 `Expanded`，键盘动画期间整列逐帧上移；
/// * 键位条永远贴着 body 底边 → `bottom == 屏幕高 − 真实 ime`，任何情况下都不留空。
///
/// 网格/PTY **不跟着盒子走**（见 `TerminalGridBinding`：只用键盘终值算行列数），
/// 所以动画期间盒子比网格大一点或小一点都允许，终端内容锚在顶部、不跟着滚动。
class TerminalBodyLayout extends StatelessWidget {
  /// @brief 构造。
  const TerminalBodyLayout({
    super.key,
    required this.topInset,
    required this.terminal,
    required this.keyBar,
    required this.keyBarAbove,
    this.terminalHeight,
    this.overlay,
  });

  /// @brief 真正的状态栏高度（必须从 Scaffold **外面**取：body 内的
  /// `MediaQuery.padding.top` 已被叠加上了 AppBar 高度，实测 104.8dp）。
  final double topInset;

  /// @brief 终端区（`Expanded`）。
  final Widget terminal;

  /// @brief 键位条；null = 当前不显示（收起 / 连接中 / 设置里关掉）。
  final Widget? keyBar;

  /// @brief 键位条是否放在终端上方（`terminal:keyboard_position == 0`）。
  final bool keyBarAbove;

  /// @brief 贴在 body 底边的东西（选择提示条）。
  final Widget? overlay;

  /// @brief 终端内容的**固定**高度（= 终值几何里终端区的高度）。
  ///
  /// 盒子跟着键盘动画逐帧变高变矮，但终端内容不许跟着变 —— 一个高度会变的
  /// 视口会让 xterm 自己贴底滚动（内容"抬升再回落"，正是 AGENTS 第 2 条禁止的）。
  /// 所以内容按终值高度摆好、顶部对齐，动画期间超出的部分被 `ClipRect` 裁掉：
  /// 键盘上来的那 200ms 里，被裁掉的那几行本来就被键盘盖着，视觉上完全一致，
  /// 而滚动位置一格都不会动（单测断言 `scrollOffset` 不变）。
  final double? terminalHeight;

  @override
  Widget build(BuildContext context) {
    final bar = keyBar;
    final barAbove = bar != null && keyBarAbove;
    return Column(
      children: [
        // 键位条在上方：由它自己让出状态栏，终端区就不用再让一次
        // （否则键位条底端会多出一条和状态栏等高、位置不对的空隙）。
        if (barAbove)
          Padding(padding: EdgeInsets.only(top: topInset), child: bar),
        Expanded(
          child: Padding(
            padding: EdgeInsets.only(top: barAbove ? 0 : topInset),
            child: _pin(terminal),
          ),
        ),
        // 键位条下置：紧贴 body 底边 = 键盘顶端。
        if (bar != null && !keyBarAbove) bar,
        ?overlay,
      ],
    );
  }

  /// @brief 把终端内容钉在 [terminalHeight] 上、顶部对齐，超出的部分裁掉。
  Widget _pin(Widget child) {
    final height = terminalHeight;
    if (height == null || height <= 0) return child;
    return ClipRect(
      child: OverflowBox(
        alignment: Alignment.topLeft,
        minHeight: 0,
        maxHeight: double.infinity,
        child: SizedBox(height: height, child: child),
      ),
    );
  }
}
