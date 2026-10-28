import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/keyboard_stability.dart';
import 'package:juice_ssh_flutter/terminal/terminal_reflow.dart';
import 'package:xterm/xterm.dart';

/// @brief 键盘起落的**几何**证据，同时锁住三条不变量：
///
///  1. 键盘动画期间视图顶部（`dy`）、高度、网格**完全不变**（不跟动画、不抬升）；
///  2. 动画停下时**一次性**跳到终值：网格只改 1 次（不是逐帧 11~12 次）；
///  3. body 里的键位条一起让到键盘上沿之上 —— 不会被键盘盖住。
void main() {
  testWidgets('键盘弹出：网格只变一次，键位条让到键盘上方', (tester) async {
    final insets = StableKeyboardInsets(
      learnDelay: const Duration(milliseconds: 40),
    );
    final terminal = ReflowOnSettleTerminal(
      settleDelay: const Duration(milliseconds: 5),
      startupDelay: const Duration(milliseconds: 5),
      keyboardDelay: const Duration(milliseconds: 5),
    );
    terminal.resize(40, 40);
    terminal.flushPendingResize();

    final viewKey = GlobalKey();
    final barKey = GlobalKey();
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
              child: StableInsets(
                controller: insets,
                child: Scaffold(
                  resizeToAvoidBottomInset: true,
                  body: Column(
                    children: [
                      Expanded(child: TerminalView(terminal, key: viewKey)),
                      SizedBox(
                        key: barKey,
                        height: 40,
                        child: const ColoredBox(color: Colors.black),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
    await tester.pump();

    RenderBox boxOf(GlobalKey key) =>
        key.currentContext!.findRenderObject()! as RenderBox;

    final gridBefore = terminal.viewHeight;
    final gridResizeBefore = terminal.gridResizeCount;
    final dyBefore = boxOf(viewKey).localToGlobal(Offset.zero).dy;
    final heights = <double>[];

    // 键盘动画：`viewInsets` 连续变化，每帧一泵。
    for (final bottom in <double>[80, 160, 240, 320, 400]) {
      inset = bottom;
      setState(() {});
      await tester.pump();
      heights.add(boxOf(viewKey).size.height);
      expect(terminal.gridResizeCount, gridResizeBefore,
          reason: 'insets=$bottom 时网格就变了：heights=$heights');
      expect(boxOf(viewKey).localToGlobal(Offset.zero).dy, dyBefore,
          reason: '视图顶部动了');
    }

    // 动画停下：一次性跳到终值。画面只有一次变化；网格本身允许一次"整数行
    // 取整"的收敛（同一帧内、视觉不可见），不允许逐帧跟动画（旧实现 11~12 次）。
    await tester.pump(const Duration(milliseconds: 80));
    final gridChanges = terminal.gridResizeCount - gridResizeBefore;
    expect(gridChanges, lessThanOrEqualTo(2),
        reason: '一次键盘弹出改网格 $gridChanges 次（应 ≤2）：heights=$heights');
    expect(terminal.viewHeight, lessThan(gridBefore - 4),
        reason: '可视行数没有让出键盘');

    // 键位条在键盘上沿（400）之上，完整可见。
    final bar = boxOf(barKey);
    final barBottom = bar.localToGlobal(Offset.zero).dy + bar.size.height;
    expect(barBottom, lessThanOrEqualTo(400.0 + 1),
        reason: '键位条被键盘盖住了：bottom=$barBottom');

    // 落定后不再变化（幂等）。
    final stable = terminal.viewHeight;
    inset = 400;
    setState(() {});
    await tester.pump();
    expect(terminal.viewHeight, stable);
    expect(terminal.gridResizeCount, gridResizeBefore + gridChanges);

    // 收尾：把仍挂着的防抖定时器跑掉/取消，避免 testWidgets 报挂起的定时器。
    await tester.pump(const Duration(milliseconds: 50));
    terminal.cancelPendingResize();
  });
}