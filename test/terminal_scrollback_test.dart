import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_engine.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_screen_view.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_selection.dart';
import 'package:juice_ssh_flutter/terminal/terminal_themes.dart';
import 'package:xterm/xterm.dart';

/// @brief 参照实现：同样的脚本直接喂给本地 Terminal，读出整个缓冲区。
///
/// 引擎 isolate 里跑的就是同一个 `Terminal`，所以缓冲区应当逐行一致 ——
/// 这正是"历史行还原"可以被断言的前提。
List<String> referenceBuffer(String script, int cols, int rows) {
  final terminal = Terminal(maxLines: 5000, reflowEnabled: false);
  terminal.resize(cols, rows);
  terminal.write(script);
  // 注意 `buffer.lines` 是 `IndexAwareCircularBuffer`（可下标、有 length，
  // 但**不是** Iterable），所以只能按下标取，不能 `for-in`。
  final lines = terminal.buffer.lines;
  final out = <String>[];
  for (var i = 0; i < lines.length; i++) {
    out.add(lines[i].getText());
  }
  return out;
}

/// @brief 等一份满足 [match] 的补丁。
///
/// 补丁流是**单订阅**的（`StreamController` 不是 broadcast），所以不能再开
/// 第二个监听器做 `firstWhere`，只能轮询自己攒下来的列表。
Future<ScreenPatch> waitFor(
  List<ScreenPatch> patches,
  bool Function(ScreenPatch patch) match, {
  int from = 0,
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 8));
  while (DateTime.now().isBefore(deadline)) {
    for (var i = from; i < patches.length; i++) {
      if (match(patches[i])) return patches[i];
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('8s 内没等到符合条件的补丁（共收到 ${patches.length} 份）');
}

/// @brief 造 [count] 行 `H00`、`H01`… 的脚本（行数足够撑出滚动历史）。
String numberedScript(int count) =>
    '${List.generate(count, (int i) => 'H${i.toString().padLeft(2, '0')}').join('\r\n')}\r\n';

void main() {
  const cols = 24;
  const rows = 6;

  test('滚动回看：请求的历史窗口与本地 Terminal 缓冲区逐行一致', () async {
    final engine = await TerminalEngine.start(
      cols: cols,
      rows: rows,
      maxLines: 500,
    );
    final patches = <ScreenPatch>[];
    final sub = engine.patches.listen(patches.add);

    final script = numberedScript(30);
    engine.write(script);

    // 先等到底部首帧：实时跟随、且看到最后一行。
    final live = await waitFor(
      patches,
      (ScreenPatch p) => p.scrollOffset == 0 && p.dirtyRows.contains('H29'),
    );
    final expected = referenceBuffer(script, cols, rows);
    expect(
      expected.length,
      live.firstLine + rows,
      reason: '引擎缓冲区行数应等于 firstLine + 窗口行数',
    );
    expect(live.firstLine, expected.length - rows);

    // 上翻 10 行：窗口首行的绝对行号 = 实时起始行 - 10。
    final target = live.firstLine - 10;
    var mark = patches.length;
    engine.scrollTo(fromLine: target, count: rows);
    final scrolled = await waitFor(
      patches,
      (ScreenPatch p) => p.firstLine == target,
      from: mark,
    );

    expect(scrolled.full, isTrue, reason: '换窗口必须整屏替换');
    expect(scrolled.scrollOffset, 10);
    expect(scrolled.historyLines, live.firstLine);
    expect(
      scrolled.dirtyRows,
      expected.sublist(target, target + rows),
      reason: '历史行必须与缓冲区里那几行完全相同',
    );
    expect(scrolled.cursorY, -1, reason: '回看历史时不画光标');
    expect(scrolled.dirtyCells, isNotNull);
    expect(scrolled.dirtyCells!.length, rows, reason: '历史窗口也要带 cell');

    // 回到实时：窗口推回底部、光标恢复。
    mark = patches.length;
    engine.scrollToBottom();
    final back = await waitFor(
      patches,
      (ScreenPatch p) => p.scrollOffset == 0 && p.firstLine == live.firstLine,
      from: mark,
    );
    expect(back.dirtyRows, expected.sublist(live.firstLine));
    expect(back.cursorY, greaterThanOrEqualTo(0));

    await sub.cancel();
    engine.dispose();
  });

  test('滚动回看：越界请求被夹紧，翻过头自动回到底部', () async {
    final engine = await TerminalEngine.start(cols: cols, rows: rows);
    final patches = <ScreenPatch>[];
    final sub = engine.patches.listen(patches.add);

    engine.write(numberedScript(20));
    final live = await waitFor(
      patches,
      (ScreenPatch p) => p.scrollOffset == 0 && p.dirtyRows.contains('H19'),
    );
    expect(live.firstLine, greaterThan(0), reason: '必须有可回看的历史');

    // 负数 → 夹到缓冲区首行。
    var mark = patches.length;
    engine.scrollTo(fromLine: -50, count: rows);
    final top = await waitFor(
      patches,
      (ScreenPatch p) => p.firstLine == 0,
      from: mark,
    );
    expect(top.scrollOffset, live.firstLine, reason: '夹紧后距底部正好是历史长度');

    // 超过实时起始行 → 视为"回到底部"。
    mark = patches.length;
    engine.scrollTo(fromLine: 100000, count: rows);
    final bottom = await waitFor(
      patches,
      (ScreenPatch p) => p.scrollOffset == 0 && p.firstLine == live.firstLine,
      from: mark,
    );
    expect(bottom.firstLine, live.firstLine);

    await sub.cancel();
    engine.dispose();
  });

  test('滚动中不阻塞输入：回看状态下写入的字符照常被解析', () async {
    final engine = await TerminalEngine.start(cols: cols, rows: rows);
    final patches = <ScreenPatch>[];
    final sub = engine.patches.listen(patches.add);

    engine.write(numberedScript(20));
    final live = await waitFor(
      patches,
      (ScreenPatch p) => p.scrollOffset == 0 && p.dirtyRows.contains('H19'),
    );
    expect(live.firstLine, greaterThan(0));

    // 停在历史里。
    var mark = patches.length;
    engine.scrollTo(fromLine: 0, count: rows);
    await waitFor(patches, (ScreenPatch p) => p.firstLine == 0, from: mark);

    // 回看状态下输入：不能卡住、不能丢。
    mark = patches.length;
    engine.write('x');
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(patches.length, mark, reason: '回看期间画面不动，不应有脏行补丁');

    engine.scrollToBottom();
    final tail = await waitFor(
      patches,
      (ScreenPatch p) =>
          p.scrollOffset == 0 && p.dirtyRows.any((String r) => r.endsWith('x')),
      from: mark,
    );
    expect(tail.dirtyRows.last, 'x', reason: '回看期间的输入必须已经生效');
    expect(tail.firstLine, live.firstLine);

    await sub.cancel();
    engine.dispose();
  });

  testWidgets('竖直拖动映射成滚动行数，方向与滚动语义一致', (WidgetTester tester) async {
    final controller = TerminalScreenController()
      ..applyPatch(
        const ScreenPatch(
          cols: 40,
          rows: 6,
          cursorX: 0,
          cursorY: 0,
          firstDirtyRow: 0,
          dirtyRows: <String>['abcdefghij', 'klmnopqrst', '', '', '', ''],
          full: true,
          firstLine: 100,
          historyLines: 50,
        ),
      );
    final scrolls = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 200,
              height: 120,
              child: TerminalScreenView(
                controller: controller,
                theme: JuiceTerminalThemes.build(
                  2,
                  surfaceOverlay: JuiceTerminalThemes.surfaceOverlay,
                ),
                onScrollLines: scrolls.add,
              ),
            ),
          ),
        ),
      ),
    );

    // 手指上滑（dy < 0）→ 往"更新的一端"走 → 正数（向底部）。
    await tester.drag(find.byType(TerminalScreenView), const Offset(0, -80));
    await tester.pump();
    expect(scrolls, isNotEmpty, reason: '竖直拖动必须产生滚动请求');
    expect(scrolls.every((int v) => v > 0), isTrue);

    // 手指下滑（dy > 0）→ 往历史走 → 负数。
    scrolls.clear();
    await tester.drag(find.byType(TerminalScreenView), const Offset(0, 80));
    await tester.pump();
    expect(scrolls, isNotEmpty);
    expect(scrolls.every((int v) => v < 0), isTrue);
  });

  testWidgets('长按拖动产生选区，行号是缓冲区绝对行号', (WidgetTester tester) async {
    final controller = TerminalScreenController()
      ..applyPatch(
        const ScreenPatch(
          cols: 40,
          rows: 6,
          cursorX: 0,
          cursorY: 0,
          firstDirtyRow: 0,
          dirtyRows: <String>['abcdefghij', 'klmnopqrst', '', '', '', ''],
          full: true,
          firstLine: 100,
          historyLines: 50,
        ),
      );
    TerminalSelection? selection;
    var ended = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 200,
              height: 120,
              child: TerminalScreenView(
                controller: controller,
                theme: JuiceTerminalThemes.build(
                  2,
                  surfaceOverlay: JuiceTerminalThemes.surfaceOverlay,
                ),
                onSelectionChanged: (TerminalSelection s) => selection = s,
                onSelectionEnd: () => ended++,
              ),
            ),
          ),
        ),
      ),
    );

    final center = tester.getCenter(find.byType(TerminalScreenView));
    final gesture = await tester.startGesture(center);
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    expect(selection, isNotNull, reason: '长按必须落下选区锚点');
    expect(
      selection!.anchorLine,
      greaterThanOrEqualTo(100),
      reason: '选区行号是绝对行号（firstLine + 显示行）',
    );

    final anchorColumn = selection!.anchorColumn;
    await gesture.moveBy(const Offset(60, 0));
    await tester.pump();
    expect(
      selection!.extentColumn,
      greaterThan(anchorColumn),
      reason: '往右拖，终点列必须大于起点列',
    );

    await gesture.up();
    await tester.pump();
    expect(ended, 1, reason: '松手要通知页面去复制');
  });
}
