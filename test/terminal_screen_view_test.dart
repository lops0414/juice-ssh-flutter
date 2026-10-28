import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_engine.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_screen_view.dart';
import 'package:xterm/xterm.dart';

TerminalTheme theme() => TerminalTheme(
      cursor: const Color(0xFF00FF00),
      selection: const Color(0xFF444444),
      foreground: const Color(0xFFEEEEEE),
      background: const Color(0xFF002B36),
      black: const Color(0xFF000000),
      red: const Color(0xFFCC0000),
      green: const Color(0xFF4E9A06),
      yellow: const Color(0xFFC4A000),
      blue: const Color(0xFF3465A4),
      magenta: const Color(0xFF75507B),
      cyan: const Color(0xFF06989A),
      white: const Color(0xFFD3D7CF),
      brightBlack: const Color(0xFF555753),
      brightRed: const Color(0xFFEF2929),
      brightGreen: const Color(0xFF8AE234),
      brightYellow: const Color(0xFFFCE94F),
      brightBlue: const Color(0xFF729FCF),
      brightMagenta: const Color(0xFFAD7FA8),
      brightCyan: const Color(0xFF34E2E2),
      brightWhite: const Color(0xFFFFFFFF),
      searchHitBackground: const Color(0xFFFFFF00),
      searchHitBackgroundCurrent: const Color(0xFF00FF00),
      searchHitForeground: const Color(0xFF000000),
    );

void main() {
  testWidgets('TerminalScreenView 按补丁渲染并且只重画变化的部分', (tester) async {
    final controller = TerminalScreenController();
    controller.applyPatch(
      const ScreenPatch(
        cols: 20,
        rows: 3,
        cursorX: 2,
        cursorY: 1,
        firstDirtyRow: 0,
        dirtyRows: ['hello', r'$ ls', ''],
        full: true,
      ),
    );
    expect(controller.rows, ['hello', r'$ ls', '']);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 300,
            height: 200,
            child: TerminalScreenView(
              controller: controller,
              theme: theme(),
              fontSize: 14,
            ),
          ),
        ),
      ),
    );

    expect(find.byType(TerminalScreenView), findsOneWidget);
    expect(find.byType(CustomPaint), findsWidgets);

    // 增量补丁：只更新第 2 行
    controller.applyPatch(
      const ScreenPatch(
        cols: 20,
        rows: 3,
        cursorX: 4,
        cursorY: 1,
        firstDirtyRow: 1,
        dirtyRows: [r'$ pwd'],
        full: false,
      ),
    );
    await tester.pump();
    expect(controller.rows, ['hello', r'$ pwd', '']);
    expect(controller.cursorX, 4);
  });

  testWidgets('整屏补丁会重置行数', (tester) async {
    final controller = TerminalScreenController();
    controller.applyPatch(
      const ScreenPatch(
        cols: 20,
        rows: 4,
        cursorX: 0,
        cursorY: 0,
        firstDirtyRow: 0,
        dirtyRows: ['a', 'b', 'c', 'd'],
        full: true,
      ),
    );
    expect(controller.rows.length, 4);
    controller.applyPatch(
      const ScreenPatch(
        cols: 40,
        rows: 2,
        cursorX: 0,
        cursorY: 0,
        firstDirtyRow: 0,
        dirtyRows: ['x', 'y'],
        full: true,
      ),
    );
    expect(controller.rows, ['x', 'y']);
    expect(controller.cols, 40);
  });

  testWidgets('绘制计数器把 paint 与补丁 seq 对上，同一 seq 重绘标 dup', (tester) async {
    final controller = TerminalScreenController();
    controller.applyPatch(
      const ScreenPatch(
        cols: 20,
        rows: 3,
        cursorX: 1,
        cursorY: 0,
        firstDirtyRow: 0,
        dirtyRows: ['hello', r'$ ls', ''],
        full: true,
        seq: 7,
      ),
    );
    expect(controller.seq, 7);
    expect(controller.dirtyRows, 3);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 300,
            height: 200,
            child: TerminalScreenView(controller: controller, theme: theme()),
          ),
        ),
      ),
    );

    final counters = controller.paintCounters;
    expect(counters.lastSeq, 7, reason: 'paint 必须带上这一帧的补丁 seq');
    expect(counters.paints, greaterThanOrEqualTo(1));
    expect(counters.logged, 1, reason: '一帧最多一条 paint 日志');

    // 没有新补丁，只因为光标可见性变化重绘：同一个 seq 第二次被画 → dup。
    controller.cursorVisible = false;
    await tester.pump(const Duration(milliseconds: 16));
    expect(counters.lastSeq, 7);
    expect(counters.duplicates, 1);
    expect(counters.lastDup, isTrue);

    // 新补丁：seq 前进、脏行数跟着换。
    controller.applyPatch(
      const ScreenPatch(
        cols: 20,
        rows: 3,
        cursorX: 2,
        cursorY: 1,
        firstDirtyRow: 1,
        dirtyRows: [r'$ pwd'],
        full: false,
        seq: 8,
      ),
    );
    await tester.pump(const Duration(milliseconds: 16));
    expect(counters.lastSeq, 8);
    expect(counters.lastDirtyRows, 1);
    expect(counters.lastDup, isFalse);
  });
}
