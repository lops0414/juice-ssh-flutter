import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_cell.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_engine.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_screen_view.dart';
import 'package:xterm/xterm.dart';

/// 这组测试「钉住」M2b 的接线：屏幕补丁里的每一行都是**cell 数组**，
/// 而不是纯文本。断言只看「相对关系」（与默认不同 / 同色彼此相同 /
/// 位标志置位），不硬编解析出来的魔法常量 —— 具体数值由 xterm 的
/// SGR 解析决定，将来升级 xterm 时这里的断言仍然成立。
const int kCols = 40;

const int kRows = 10;

/// @brief 测试用配色。
TerminalTheme testTheme() => const TerminalTheme(
      cursor: Color(0xFF00FF00),
      selection: Color(0xFF444444),
      foreground: Color(0xFFEEEEEE),
      background: Color(0xFF002B36),
      black: Color(0xFF000000),
      red: Color(0xFFCC0000),
      green: Color(0xFF4E9A06),
      yellow: Color(0xFFC4A000),
      blue: Color(0xFF3465A4),
      magenta: Color(0xFF75507B),
      cyan: Color(0xFF06989A),
      white: Color(0xFFD3D7CF),
      brightBlack: Color(0xFF555753),
      brightRed: Color(0xFFEF2929),
      brightGreen: Color(0xFF8AE234),
      brightYellow: Color(0xFFFCE94F),
      brightBlue: Color(0xFF729FCF),
      brightMagenta: Color(0xFFAD7FA8),
      brightCyan: Color(0xFF34E2E2),
      brightWhite: Color(0xFFFFFFFF),
      searchHitBackground: Color(0xFFFFFF00),
      searchHitBackgroundCurrent: Color(0xFF00FF00),
      searchHitForeground: Color(0xFF000000),
    );

/// @brief 本地 Terminal 作参考实现（与引擎 isolate 里跑的是同一套代码）。
Terminal makeTerminal(String script) {
  final terminal = Terminal(maxLines: 100, reflowEnabled: false);
  terminal.resize(kCols, kRows);
  terminal.write(script);
  return terminal;
}

/// @brief 取第 [lineIndex] 行的扁平 cell 缓冲。
CellRow cellRowOf(Terminal terminal, int lineIndex) {
  final row = Int32List(TerminalCell.rowLength(kCols));
  fillCellRow(
    terminal.buffer.lines[lineIndex],
    row,
    cols: kCols,
    scratch: CellData.empty(),
  );
  return row;
}

/// @brief 第 [col] 列的原始 content 字（码位 + 宽度位）。
int contentOf(CellRow row, int col) => row[col * TerminalCell.intsPerCell];

/// @brief 第 [col] 列的字符码位。
int codePointOf(CellRow row, int col) =>
    TerminalCell.codePointOf(contentOf(row, col));

/// @brief 第 [col] 列的显示宽度。
int widthOf(CellRow row, int col) =>
    TerminalCell.widthOf(contentOf(row, col));

/// @brief 第 [col] 列的前景裸值。
int foregroundOf(CellRow row, int col) =>
    row[col * TerminalCell.intsPerCell + 1];

/// @brief 第 [col] 列的背景裸值。
int backgroundOf(CellRow row, int col) =>
    row[col * TerminalCell.intsPerCell + 2];

/// @brief 第 [col] 列的属性位标志。
int flagsOf(CellRow row, int col) =>
    row[col * TerminalCell.intsPerCell + 3];

void main() {
  group('cell 数据（本地 Terminal → CellRow）', () {
    test('SGR 31：彩色文本的前景与普通文本不同，同色文本彼此相同', () {
      // 'red' 是红的，' plain' 是默认色。
      final terminal = makeTerminal('\x1b[31mred\x1b[0m plain');
      final row = cellRowOf(terminal, 0);

      expect(cellRowToText(row, kCols), 'red plain');
      final plainStart = cellRowToText(row, kCols).indexOf('plain');
      expect(plainStart, greaterThanOrEqualTo(3), reason: '"plain" 应在 "red " 之后');

      // 同色文本彼此相同：r/e/d 三格完全一致。
      expect(foregroundOf(row, 0), foregroundOf(row, 1));
      expect(foregroundOf(row, 1), foregroundOf(row, 2));

      // 与默认前景不同。
      expect(
        foregroundOf(row, 0),
        isNot(foregroundOf(row, plainStart)),
        reason: '红色单元格的前景裸值必须与普通文本不同',
      );
      expect(
        foregroundOf(row, plainStart),
        foregroundOf(row, plainStart + 1),
        reason: '普通文本之间应彼此相同',
      );

      // 另外确认它带的是"具名色"类型标记（cursor.dart:92-94 的编码），
      // 不是靠数值猜出来的。
      expect(foregroundOf(row, 0) & CellColor.typeMask, CellColor.named);
    });

    test('SGR 1;32：粗体文本的 flags 与普通文本不同（bold 位）', () {
      final terminal = makeTerminal('\x1b[1;32mbold\x1b[0m normal');
      final row = cellRowOf(terminal, 0);

      final text = cellRowToText(row, kCols);
      expect(text, 'bold normal');
      final normalStart = text.indexOf('normal');
      expect(normalStart, greaterThanOrEqualTo(4));

      expect(
        flagsOf(row, 0),
        isNot(flagsOf(row, normalStart)),
        reason: '粗体单元格的 flags 必须与普通文本不同',
      );
      expect(flagsOf(row, 0) & CellFlags.bold, isNot(0));
      expect(flagsOf(row, normalStart), 0, reason: 'SGR 0 之后不应残留任何属性位');
      // 粗体同色文本彼此相同。
      expect(flagsOf(row, 0), flagsOf(row, 1));
      // 绿色也生效（1;32 的两个参数都要落地）。
      expect(foregroundOf(row, 0), isNot(foregroundOf(row, normalStart)));
    });

    test('SGR 7：反显文本的 flags 与普通文本不同（inverse 位）', () {
      final terminal = makeTerminal('\x1b[7minverse\x1b[0m normal');
      final row = cellRowOf(terminal, 0);

      final text = cellRowToText(row, kCols);
      expect(text, 'inverse normal');
      final normalStart = text.indexOf('normal');
      expect(normalStart, greaterThanOrEqualTo(7));

      expect(flagsOf(row, 0), isNot(flagsOf(row, normalStart)));
      expect(flagsOf(row, 0) & CellFlags.inverse, isNot(0));
      expect(flagsOf(row, normalStart), 0);
      // 反显不改变前景/背景裸值本身（由 painter 在绘制时对调，见
      // xterm painter.dart:183-185 与 227-228）。
      expect(foregroundOf(row, 0), foregroundOf(row, normalStart));
    });

    test('中文字符：content 码位正确，宽字符占两格，行文本可还原', () {
      final terminal = makeTerminal('中a');
      final row = cellRowOf(terminal, 0);

      // '中' = U+4E2D；content 是 xterm 的原始 content 字（码位 | 宽度 << 22），
      // 所以要先掩码再比码位（cell.dart:62-64）。
      expect(codePointOf(row, 0), 0x4E2D);
      expect(widthOf(row, 0), 2, reason: 'CJK 是双宽字符');
      expect(
        codePointOf(row, 1),
        0,
        reason: '宽字符的第二格是占位格（buffer.dart:128-130 写入 content 0）',
      );
      expect(codePointOf(row, 2), 'a'.codeUnitAt(0));

      expect(cellRowToText(row, kCols), '中a');
      expect(cellRowToText(row, kCols), contains('中'));
      expect(terminal.buffer.lines[0].getText(), contains('中'));
    });

    test('fillCellRow 越界列一律清零（行短于 cols 时不残留脏数据）', () {
      final terminal = makeTerminal('ab');
      final row = Int32List(TerminalCell.rowLength(kCols))..fillRange(0, 160, -1);
      fillCellRow(
        terminal.buffer.lines[0],
        row,
        cols: kCols,
        scratch: CellData.empty(),
      );
      expect(row.length, kCols * TerminalCell.intsPerCell);
      for (var col = 2; col < kCols; col++) {
        expect(contentOf(row, col), 0);
        expect(foregroundOf(row, col), 0);
        expect(backgroundOf(row, col), 0);
        expect(flagsOf(row, col), 0);
      }
    });
  });

  group('ScreenPatch.dirtyCells（engine isolate）', () {
    test('dirtyCells 与 dirtyRows 行数一致，每行长度 = cols*4', () async {
      final engine = await TerminalEngine.start(cols: kCols, rows: kRows);
      final patches = <ScreenPatch>[];
      final done = Completer<void>();
      final sub = engine.patches.listen((patch) {
        patches.add(patch);
        if (!done.isCompleted && patch.dirtyRows.join('\n').contains('done')) {
          done.complete();
        }
      });

      const script = 'plain\r\n'
          '\x1b[31mred\x1b[0m and \x1b[1;32mbold\x1b[0m\r\n'
          '\x1b[7minverse\x1b[0m 中文\r\n'
          'done\r\n';
      engine.write(script);

      await done.future.timeout(const Duration(seconds: 5));
      await sub.cancel();

      expect(patches, isNotEmpty);
      for (final patch in patches) {
        final cells = patch.dirtyCells;
        expect(cells, isNotNull, reason: '引擎必须为每份补丁带上 cell 数据');
        expect(
          cells!.length,
          patch.dirtyRows.length,
          reason: 'dirtyCells 与 dirtyRows 必须一一对应',
        );
        for (final row in cells) {
          expect(row.length, patch.cols * TerminalCell.intsPerCell);
        }
        // 同一份补丁里两条通道的内容必须描述同一屏：cell 还原出的文本
        // 应当与 dirtyRows 完全一致。
        for (var i = 0; i < cells.length; i++) {
          expect(
            cellRowToText(cells[i], patch.cols),
            patch.dirtyRows[i],
            reason: '第 ${patch.firstDirtyRow + i} 行的 cell 文本与 dirtyRows 不一致',
          );
        }
      }

      engine.dispose();
    });

    test('非整屏补丁只带脏行，且光标位置随补丁更新', () async {
      final engine = await TerminalEngine.start(cols: kCols, rows: kRows);
      final patches = <ScreenPatch>[];
      final sub = engine.patches.listen(patches.add);

      engine.write('alpha\r\nbeta\r\n');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await sub.cancel();

      expect(patches, isNotEmpty);
      final last = patches.last;
      expect(last.full, isFalse);
      expect(last.dirtyCells, isNotNull);
      expect(last.dirtyCells!.length, last.dirtyRows.length);
      for (final row in last.dirtyCells!) {
        expect(row.length, kCols * TerminalCell.intsPerCell);
      }
      // 光标在第 2 行（0 基）行首：'alpha\r\nbeta\r\n' 之后。
      expect(last.cursorY, 2);
      expect(last.cursorX, 0);

      engine.dispose();
    });
  });

  group('裸值 → 颜色的解析规则（与 xterm 渲染器一致）', () {
    final colors = TerminalCellColors(testTheme());
    final theme = testTheme();

    test('默认前景/背景', () {
      expect(
        colors.foregroundOf(foreground: 0, background: 0, flags: 0),
        theme.foreground,
      );
      expect(
        colors.backgroundOf(foreground: 0, background: 0, flags: 0),
        isNull,
        reason: '背景裸值为 normal 时不铺底（painter.dart:229-230）',
      );
    });

    test('具名色落到 TerminalTheme 的对应槽位', () {
      expect(
        colors.foregroundOf(
          foreground: NamedColor.red | CellColor.named,
          background: 0,
          flags: 0,
        ),
        theme.red,
      );
      expect(
        colors.backgroundOf(
          foreground: 0,
          background: NamedColor.blue | CellColor.named,
          flags: 0,
        ),
        theme.blue,
      );
      expect(
        colors.foregroundOf(
          foreground: NamedColor.brightGreen | CellColor.named,
          background: 0,
          flags: 0,
        ),
        theme.brightGreen,
      );
    });

    test('256 色索引：前 16 个走主题槽位，16..231 是 6×6×6 色立方，232..255 是灰阶', () {
      expect(
        colors.foregroundOf(
          foreground: 1 | CellColor.palette,
          background: 0,
          flags: 0,
        ),
        theme.red,
        reason: 'index 1 与具名红应该是同一个颜色',
      );
      // 196 = 16 + 36*5 + 6*0 + 0 → 纯红；231 = 全 255。
      expect(
        colors.foregroundOf(
          foreground: 196 | CellColor.palette,
          background: 0,
          flags: 0,
        ),
        const Color(0xFFFF0000),
      );
      expect(
        colors.foregroundOf(
          foreground: 231 | CellColor.palette,
          background: 0,
          flags: 0,
        ),
        const Color(0xFFFFFFFF),
      );
      // 灰阶表逐项等于 palette_builder.dart:93-118 的 _grayscaleColors。
      expect(
        colors.foregroundOf(
          foreground: 232 | CellColor.palette,
          background: 0,
          flags: 0,
        ),
        const Color(0xFF080808),
      );
      expect(
        colors.foregroundOf(
          foreground: 240 | CellColor.palette,
          background: 0,
          flags: 0,
        ),
        const Color(0xFF585858),
      );
      expect(
        colors.foregroundOf(
          foreground: 255 | CellColor.palette,
          background: 0,
          flags: 0,
        ),
        const Color(0xFFEEEEEE),
      );
    });

    test('rgb 裸值直接用低 24 位', () {
      expect(
        colors.foregroundOf(
          foreground: 0x123456 | CellColor.rgb,
          background: 0,
          flags: 0,
        ),
        const Color(0xFF123456),
      );
    });

    test('反显：文字取背景色、底色取前景色；背景为 normal 时仍要铺底', () {
      const flags = CellFlags.inverse;
      final red = NamedColor.red | CellColor.named;
      final blue = NamedColor.blue | CellColor.named;

      expect(
        colors.foregroundOf(foreground: red, background: blue, flags: flags),
        theme.blue,
      );
      expect(
        colors.backgroundOf(foreground: red, background: blue, flags: flags),
        theme.red,
      );
      expect(
        colors.backgroundOf(foreground: 0, background: 0, flags: flags),
        theme.foreground,
        reason: '反显 + normal 背景：底色用默认前景色，不能退化成不铺底',
      );
    });

    test('faint 把前景透明度压到 0.5', () {
      final faint = colors.foregroundOf(
        foreground: 0,
        background: 0,
        flags: CellFlags.faint,
      );
      expect(faint.a, closeTo(0.5, 0.01));
    });
  });

  group('TerminalScreenView（cell 绘制）', () {
    testWidgets('同一行里的多种样式 + 宽字符都能画出来且不抛异常', (tester) async {
      // 一行里塞进粗体红、下划线绿、反显、蓝底、宽字符、普通字符，
      // 逼 painter 走「按裸值分段 → 每段一次 layout」的合并逻辑。
      final terminal = makeTerminal(
        '\x1b[1;31mB\x1b[0m'
        '\x1b[4;32mU\x1b[0m'
        '\x1b[7mI\x1b[0m'
        '\x1b[44mBg\x1b[0m'
        '中a',
      );
      final cells = <Int32List>[];
      final texts = <String>[];
      for (var i = 0; i < 3; i++) {
        cells.add(cellRowOf(terminal, i));
        texts.add(terminal.buffer.lines[i].getText());
      }

      final controller = TerminalScreenController()
        ..applyPatch(
          ScreenPatch(
            cols: kCols,
            rows: 3,
            cursorX: 4,
            cursorY: 0,
            firstDirtyRow: 0,
            dirtyRows: texts,
            dirtyCells: cells,
            full: true,
          ),
        );
      expect(controller.cellRows.whereType<CellRow>().length, 3);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 400,
              height: 200,
              child: TerminalScreenView(
                controller: controller,
                theme: testTheme(),
                fontSize: 14,
              ),
            ),
          ),
        ),
      );

      expect(tester.takeException(), isNull);
      expect(find.byType(TerminalScreenView), findsOneWidget);
      expect(find.byType(CustomPaint), findsWidgets);
    });

    testWidgets('只带 dirtyRows 的老补丁仍能渲染（文本兜底路径）', (tester) async {
      final controller = TerminalScreenController()
        ..applyPatch(
          const ScreenPatch(
            cols: 20,
            rows: 2,
            cursorX: 0,
            cursorY: 1,
            firstDirtyRow: 0,
            dirtyRows: ['legacy', r'$ ls'],
            full: true,
          ),
        );
      expect(controller.cellRows.whereType<CellRow>(), isEmpty);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 300,
              height: 120,
              child: TerminalScreenView(
                controller: controller,
                theme: testTheme(),
              ),
            ),
          ),
        ),
      );

      expect(tester.takeException(), isNull);
      expect(find.byType(TerminalScreenView), findsOneWidget);
    });
  });
}
