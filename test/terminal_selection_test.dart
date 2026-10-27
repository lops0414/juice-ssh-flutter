import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_cell.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_selection.dart';
import 'package:xterm/xterm.dart';

/// @brief 按 xterm 的 cell 编码造一行：宽字符占两格，第二格 `content = 0`。
///
/// `content = 码位 | (显示宽度 << CellContent.widthShift)`（`cell.dart:59-64`），
/// 用宽字符 > U+2000 这条粗略判据就够测试用了。
CellRow rowOf(String text, int cols) {
  final writer = CellRowWriter(cols);
  var i = 0;
  for (final rune in text.runes) {
    final wide = rune > 0x2000;
    writer.set(
      i,
      content: rune | ((wide ? 2 : 1) << CellContent.widthShift),
      foreground: 0,
      background: 0,
      flags: 0,
    );
    i++;
    if (wide && i < cols) {
      // 宽字符的第二格：content = 0（painter 与取文本都靠这条跳过它）。
      writer.set(i, content: 0, foreground: 0, background: 0, flags: 0);
      i++;
    }
    if (i >= cols) break;
  }
  return writer.row;
}

/// @brief 文本里是否含落单的代理项（宽字符被切成半个就会露出来）。
bool hasLoneSurrogate(String text) =>
    text.codeUnits.any((int unit) => unit >= 0xD800 && unit <= 0xDFFF);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const cols = 16;

  test('宽字符选择不产生半字符：选中第二格也还原成整个字', () {
    // 'a中b' 占 4 格：a(1) 中(2) + 占位(0) b(1)。
    final row = rowOf('a中b', cols);
    final cells = <CellRow?>[row];

    // 只选到"中"的第二格（列 2）：必须扩到整字。
    final second = selectionToText(
      cellRows: cells,
      firstLine: 0,
      cols: cols,
      selection: const TerminalSelection.cell(0, 2),
    );
    expect(second, '中');
    expect(hasLoneSurrogate(second), isFalse);

    // 只选到"中"的第一格（列 1）：同样是整字。
    final first = selectionToText(
      cellRows: cells,
      firstLine: 0,
      cols: cols,
      selection: const TerminalSelection.cell(0, 1),
    );
    expect(first, '中');

    // 整行：宽字符只出现一次，不会重复也不会漏。
    final whole = selectionToText(
      cellRows: cells,
      firstLine: 0,
      cols: cols,
      selection: const TerminalSelection(
        anchorLine: 0,
        anchorColumn: 0,
        extentLine: 0,
        extentColumn: cols - 1,
      ),
    );
    expect(whole, 'a中b');
    expect(hasLoneSurrogate(whole), isFalse);
  });

  test('复制文本与源一致：多行、含宽字符、行尾空白裁掉', () {
    final cells = <CellRow?>[
      rowOf('hello world', cols),
      rowOf('中文测试 end', cols),
      rowOf('  padded  ', cols),
    ];
    final text = selectionToText(
      cellRows: cells,
      firstLine: 0,
      cols: cols,
      selection: const TerminalSelection(
        anchorLine: 0,
        anchorColumn: 0,
        extentLine: 2,
        extentColumn: cols - 1,
      ),
    );
    expect(text, 'hello world\n中文测试 end\n  padded');
    expect(hasLoneSurrogate(text), isFalse);
  });

  test('选区用绝对行号：窗口从 100 行开始也能取到正确的行', () {
    final cells = <CellRow?>[rowOf('first', cols), rowOf('second', cols)];
    final text = selectionToText(
      cellRows: cells,
      firstLine: 100,
      cols: cols,
      selection: const TerminalSelection(
        anchorLine: 101,
        anchorColumn: 0,
        extentLine: 101,
        extentColumn: 5,
      ),
    );
    expect(text, 'second', reason: '绝对行号 101 = 窗口第 2 行');
  });

  test('选区归一化：往左上拖，锚点在下边/右边也要选对', () {
    // 锚点在第 3 行第 5 列，拖到第 1 行第 7 列（往左上）。
    const selection = TerminalSelection(
      anchorLine: 3,
      anchorColumn: 5,
      extentLine: 1,
      extentColumn: 7,
    );
    expect(selection.startLine, 1);
    expect(selection.endLine, 3);

    // 首行从拖动点（第 7 列）开始，到行尾。
    final first = selection.rangeForLine(1, 10)!;
    expect(first.start, 7);
    expect(first.end, 9);
    // 末行从行首到锚点列。
    final last = selection.rangeForLine(3, 10)!;
    expect(last.start, 0);
    expect(last.end, 5);
    // 中间整行。
    final middle = selection.rangeForLine(2, 10)!;
    expect(middle.start, 0);
    expect(middle.end, 9);

    expect(selection.rangeForLine(0, 10), isNull);
    expect(selection.rangeForLine(4, 10), isNull);
    expect(selection.isCollapsed, isFalse);
    expect(const TerminalSelection.cell(2, 3).isCollapsed, isTrue);
  });

  test('复制真的走 Clipboard.setData，内容与还原出来的文本一致', () async {
    final calls = <MethodCall>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (
      MethodCall call,
    ) async {
      calls.add(call);
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    });

    final source = 'hello world\n中文测试 end';
    await writeClipboard(source);

    final setData = calls.firstWhere(
      (MethodCall call) => call.method == 'Clipboard.setData',
      orElse: () => fail('必须调用 Clipboard.setData'),
    );
    expect((setData.arguments as Map<Object?, Object?>)['text'], source);

    // 空文本不写剪贴板（否则会清掉用户的剪贴板）。
    calls.clear();
    await writeClipboard('');
    expect(calls, isEmpty);
  });
}
