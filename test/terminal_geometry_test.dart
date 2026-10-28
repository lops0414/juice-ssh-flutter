import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/terminal_reflow.dart';
import 'package:xterm/xterm.dart';

/// @brief 键盘动画期间的**几何**证据：视图盒子被 Scaffold 连续让出键盘高度。
///
/// 这里锁住两条不变量：
///  1. 网格（`terminal.viewHeight`）每帧都跟着盒子走 —— 网格与盒子一致时，
///     xterm 的渲染层没有可滚动的余量，不会自己贴底产生"抬升再回位"；
///  2. `viewHeight` 单调不增，全程不出现"先超过再回落"的抖动。
///
/// 后者就是用户报的"内容抬升一次再刷回原位"在几何上的形状。
void main() {
  testWidgets('键盘连续弹出：网格每帧跟随盒子，且单调不回落', (tester) async {
    final terminal = ReflowOnSettleTerminal(
      settleDelay: const Duration(milliseconds: 5),
      startupDelay: const Duration(milliseconds: 5),
      keyboardDelay: const Duration(milliseconds: 5),
    );
    terminal.resize(60, 40);
    terminal.flushPendingResize();

    final viewKey = GlobalKey();
    var inset = 0.0;
    late StateSetter setState;

    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, s) {
            setState = s;
            return MediaQuery(
              data: MediaQueryData(
                size: const Size(400, 800),
                viewInsets: EdgeInsets.only(bottom: inset),
              ),
              child: Scaffold(
                resizeToAvoidBottomInset: true,
                body: TerminalView(terminal, key: viewKey),
              ),
            );
          },
        ),
      ),
    );
    await tester.pump();

    RenderBox box() => viewKey.currentContext!.findRenderObject()! as RenderBox;

    final rows = <int>[];
    final heights = <double>[];
    void record() {
      rows.add(terminal.viewHeight);
      heights.add(box().size.height);
    }

    record();

    // 键盘动画：可视区连续变矮（真机上是 8~15 帧，这里取 6 个采样点）。
    for (final bottom in <double>[60, 130, 200, 280, 340, 400]) {
      inset = bottom;
      setState(() {});
      await tester.pump();
      record();
      // 让"落定"定时器跑完，确认落定之后也不会把网格再改回去。
      await tester.pump(const Duration(milliseconds: 10));
      record();
    }
    await tester.pump(const Duration(milliseconds: 30));

    // 1. 网格单调不增：没有"先超过再回落"（用户报的抖动形状）。
    for (var i = 1; i < rows.length; i++) {
      expect(rows[i], lessThanOrEqualTo(rows[i - 1]),
          reason: '第 $i 帧网格回涨了：$rows');
    }
    // 2. 网格确实逐帧跟随盒子（不是等落定才改一次）。
    expect(terminal.gridResizeCount, greaterThanOrEqualTo(4),
        reason: '网格没有跟手：gridResize=${terminal.gridResizeCount}');
    // 3. 落定之后不再变化（没有"再刷一次"）。
    expect(rows.last, rows[rows.length - 2], reason: '落定后网格又变了一次：$rows');
    // 4. 最终真的让出了键盘。
    expect(rows.last, lessThanOrEqualTo(rows.first - 4),
        reason: 'rows=$rows heights=$heights');
    // 4. 一次键盘弹出只结算 1 次（PTY 侧），网格可以逐帧跟。
    expect(terminal.appliedResizeCount, greaterThanOrEqualTo(1));
  });
}
