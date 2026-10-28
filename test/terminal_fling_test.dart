import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_engine.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_screen_view.dart';
import 'package:xterm/xterm.dart';

/// 与 `terminal_screen_view_test.dart` 同口径的主题（painter 要真实配色）。
TerminalTheme _theme() => TerminalTheme(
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

/// 累计发出的滚动行数（回调是增量的，正 = 向底部）。
int _sum(List<int> lines) => lines.fold<int>(0, (sum, n) => sum + n);

void main() {
  // ---------------------------------------------------------------------------
  // 换算规则：这次缺陷的核心是"像素 → 行"的惯性换算，所以先在纯函数层面锁住。
  // ---------------------------------------------------------------------------

  test('甩得越快滚得越远（同一格高）', () {
    int total(double velocity) =>
        TerminalFlingPhysics(velocity: velocity).totalLines(cellHeight: 17);

    expect(total(0), 0, reason: '没有初速度就没有惯性');
    expect(total(300), greaterThanOrEqualTo(0));
    expect(total(1000), greaterThan(0));
    expect(total(2500), greaterThan(total(1000)));
    expect(total(5000), greaterThan(total(2500)));
  });

  test('方向与拖动一致：上甩向底部（正），下甩向历史（负）', () {
    final up = TerminalFlingPhysics(velocity: 3000);
    final down = TerminalFlingPhysics(velocity: -3000);

    expect(up.totalLines(cellHeight: 17), greaterThan(0));
    expect(down.totalLines(cellHeight: 17), lessThan(0));
    expect(
      up.lineSteps(cellHeight: 17).every((lines) => lines > 0),
      isTrue,
      reason: '上甩的每一帧都只能往底部走，不能来回抖',
    );
    expect(
      down.lineSteps(cellHeight: 17).every((lines) => lines < 0),
      isTrue,
    );
  });

  test('衰减：前段滚得快、后段慢，最终停住', () {
    final steps = TerminalFlingPhysics(velocity: 4000).lineSteps(cellHeight: 17);
    expect(steps.length, greaterThanOrEqualTo(6),
        reason: '惯性要持续多帧，不能抬手就停');

    final half = steps.length ~/ 2;
    expect(
      _sum(steps.sublist(0, half)),
      greaterThan(_sum(steps.sublist(half))),
      reason: '必须是衰减（先快后慢），而不是匀速或加速',
    );
  });

  test('格子越高，同样的初速度滚的行数越少（按格高换算）', () {
    final physics = TerminalFlingPhysics(velocity: 4000);
    final small = physics.totalLines(cellHeight: 17);
    final large = physics.totalLines(cellHeight: 34);

    expect(large, greaterThan(0));
    expect(small, greaterThan(large));
    // 像素总量一样，行数大约差一倍（截断零头最多差一行）。
    expect((small / 2 - large).abs(), lessThanOrEqualTo(2));
  });

  test('惯性会停：总行数与曲线走过的像素一致，不会无限滚', () {
    final physics = TerminalFlingPhysics(velocity: 8000);
    expect(physics.isDoneAt(const Duration(milliseconds: 50)), isFalse);
    expect(physics.isDoneAt(const Duration(seconds: 3)), isTrue,
        reason: '衰减必须在有限时间内停住');

    final watch = Stopwatch()..start();
    final steps = physics.lineSteps(cellHeight: 17);
    final pixels = physics.pixelsAt(const Duration(seconds: 3));

    // 行数 × 格高 必须贴近曲线位移（零头不足一格）。
    expect(
      (_sum(steps) * 17 - pixels).abs(),
      lessThan(17),
      reason: '换算不能丢格也不能多算',
    );
    expect(steps.length, lessThan(240), reason: '有帧数上限，不会失控');
    expect(watch.elapsedMilliseconds, lessThan(2000),
        reason: '纯计算必须够快（UI 线程每帧都要跑）');
  });

  // ---------------------------------------------------------------------------
  // 手势层：抬手后必须继续滚；慢拖抬手则当场停住。
  // ---------------------------------------------------------------------------

  testWidgets('甩动后松手仍继续滚，慢速拖动抬手就停', (tester) async {
    final controller = TerminalScreenController();
    controller.applyPatch(
      const ScreenPatch(
        cols: 80,
        rows: 3,
        cursorX: 0,
        cursorY: 0,
        firstDirtyRow: 0,
        dirtyRows: ['history 1', 'history 2', 'history 3'],
        full: true,
      ),
    );

    final lines = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalScreenView(
            controller: controller,
            theme: _theme(),
            fontSize: 14,
            onScrollLines: lines.add,
          ),
        ),
      ),
    );

    // 慢拖 200px / 1s ≈ 200px/s，低于甩动阈值：抬手不该再滚。
    await tester.timedDrag(
      find.byType(TerminalScreenView),
      const Offset(0, -200),
      const Duration(seconds: 1),
    );
    final slowAtRelease = _sum(lines);
    await tester.pumpAndSettle();
    expect(slowAtRelease, greaterThan(0), reason: '慢拖本身要能滚');
    expect(_sum(lines), slowAtRelease,
        reason: '慢速拖动抬手后画面必须停住（这是"能定位"的前提）');

    // 快甩同样 200px、2000px/s：抬手后靠惯性继续滚。
    lines.clear();
    await tester.fling(
      find.byType(TerminalScreenView),
      const Offset(0, -200),
      2000,
    );
    final fastAtRelease = _sum(lines);
    await tester.pumpAndSettle();
    final fastAfter = _sum(lines);

    expect(fastAtRelease, greaterThan(0), reason: '甩动过程中本身要滚');
    expect(fastAfter, greaterThan(fastAtRelease + 2),
        reason: '松手后必须继续滚若干行（惯性），而不是当场停住');
    expect(fastAfter, greaterThan(slowAtRelease),
        reason: '同样的位移，快甩必须比慢拖滚得远');
  });

  testWidgets('再次按屏立刻停掉惯性（点一下不会失控）', (tester) async {
    final controller = TerminalScreenController();
    controller.applyPatch(
      const ScreenPatch(
        cols: 80,
        rows: 3,
        cursorX: 0,
        cursorY: 0,
        firstDirtyRow: 0,
        dirtyRows: ['a', 'b', 'c'],
        full: true,
      ),
    );
    final lines = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalScreenView(
            controller: controller,
            theme: _theme(),
            fontSize: 14,
            onScrollLines: lines.add,
          ),
        ),
      ),
    );

    await tester.fling(
      find.byType(TerminalScreenView),
      const Offset(0, -200),
      3000,
    );
    // 惯性跑到一半时按下屏幕。
    await tester.pump(const Duration(milliseconds: 80));
    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(TerminalScreenView)),
    );
    await tester.pump(const Duration(milliseconds: 16));
    final frozen = _sum(lines);
    await tester.pump(const Duration(milliseconds: 400));
    expect(_sum(lines), frozen, reason: '手指一沾屏幕惯性就必须停');
    await gesture.up();
    await tester.pumpAndSettle();
  });
}
