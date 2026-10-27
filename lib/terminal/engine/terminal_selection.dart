import 'package:flutter/services.dart';

import 'terminal_cell.dart';

/// @brief 一行里的列区间，**两端都含**（与选区语义一致：拖到哪格就算哪格）。
class ColumnRange {
  /// @brief 构造。
  const ColumnRange(this.start, this.end);

  /// @brief 起始列（含）。
  final int start;

  /// @brief 结束列（含）。
  final int end;

  /// @brief 列数。
  int get length => end - start + 1;
}

/// @brief 终端选区：坐标是**缓冲区绝对行号** + 列号。
///
/// 为什么不用显示行号：滚动回看会让同一个字符在不同补丁里换显示行，
/// 选区一旦用显示行号就会"跟着画面跑"。引擎在每份 [ScreenPatch] 里带了
/// `firstLine`（窗口首行的绝对行号），两边就能对上。
///
/// [anchorLine]/[anchorColumn] 是按下点（长按起点），[extentLine]/[extentColumn]
/// 是当前拖动点；两者顺序自由（往左上拖也要能选）。
class TerminalSelection {
  /// @brief 构造（不做归一化，归一化在读取时做）。
  const TerminalSelection({
    required this.anchorLine,
    required this.anchorColumn,
    required this.extentLine,
    required this.extentColumn,
  });

  /// @brief 单格选区（长按刚按下时）。
  const TerminalSelection.cell(int line, int column)
    : anchorLine = line,
      anchorColumn = column,
      extentLine = line,
      extentColumn = column;

  /// @brief 按下点所在绝对行号。
  final int anchorLine;

  /// @brief 按下点所在列。
  final int anchorColumn;

  /// @brief 拖动点所在绝对行号。
  final int extentLine;

  /// @brief 拖动点所在列。
  final int extentColumn;

  /// @brief 归一化后的起始行（按下点可能在下边）。
  int get startLine => anchorLine <= extentLine ? anchorLine : extentLine;

  /// @brief 归一化后的结束行。
  int get endLine => anchorLine <= extentLine ? extentLine : anchorLine;

  /// @brief 锚点与拖动点是否同一格（长按之后还没拖动）。
  ///
  /// 注意这**不是**"没有内容"：塌缩的选区仍然包含按键下那一格，
  /// 取文本时会把这一格（宽字符则整字）还原出来。
  bool get isCollapsed =>
      anchorLine == extentLine && anchorColumn == extentColumn;

  /// @brief 拖动到新的格子上，锚点保持不变。
  TerminalSelection extendTo(int line, int column) => TerminalSelection(
    anchorLine: anchorLine,
    anchorColumn: anchorColumn,
    extentLine: line,
    extentColumn: column,
  );

  /// @brief 第 [line] 行落在选区里的列区间；该行不在选区里返回 null。
  ///
  /// 跨行时首行从按下点列开始、末行到拖动点列结束、中间整行。
  /// 注意"哪一端是首行"要看锚点在哪边，所以不能简单取两列的最小值 ——
  /// 往左上拖的时候按下点是**末**行。
  ColumnRange? rangeForLine(int line, int cols) {
    if (cols <= 0) return null;
    final first = startLine;
    final last = endLine;
    if (line < first || line > last) return null;
    final maxCol = cols - 1;
    if (first == last) {
      final a = anchorColumn <= extentColumn ? anchorColumn : extentColumn;
      final b = anchorColumn <= extentColumn ? extentColumn : anchorColumn;
      return ColumnRange(a.clamp(0, maxCol), b.clamp(0, maxCol));
    }
    // 锚点在首行时：首行列 = anchorColumn，末行列 = extentColumn。
    final anchorFirst = anchorLine == first;
    final firstCol = anchorFirst ? anchorColumn : extentColumn;
    final lastCol = anchorFirst ? extentColumn : anchorColumn;
    if (line == first) return ColumnRange(firstCol.clamp(0, maxCol), maxCol);
    if (line == last) return ColumnRange(0, lastCol.clamp(0, maxCol));
    return ColumnRange(0, maxCol);
  }

  @override
  bool operator ==(Object other) =>
      other is TerminalSelection &&
      other.anchorLine == anchorLine &&
      other.anchorColumn == anchorColumn &&
      other.extentLine == extentLine &&
      other.extentColumn == extentColumn;

  @override
  int get hashCode =>
      Object.hash(anchorLine, anchorColumn, extentLine, extentColumn);

  @override
  String toString() =>
      'TerminalSelection($anchorLine:$anchorColumn -> $extentLine:$extentColumn)';
}

/// @brief 选区 → 文本（复制用），数据源是 [CellRow] 而不是字符串。
///
/// 三条硬规则，都来自 xterm 的 cell 编码（见 `terminal_cell.dart` 的文档）：
/// 1. `content` 不是裸码位（高 10 位是显示宽度），必须 `codepointMask` 掩掉；
/// 2. 码位 0 的格子跳过 —— 宽字符的第二格就是 `content == 0`，
///    照着画会把 `中` 拆成半个字符（这也是"宽字符不产生半字符"的保证）；
/// 3. 每行尾部空白裁掉（终端行是按列补齐的，不裁复制出来就是一串空格）。
///
/// [cellRows] 是当前**可见窗口**的 cell 行，[firstLine] 是窗口首行的绝对行号。
/// 选区里落在窗口之外的行拿不到 cell 数据，会被跳过（demo 的选区只在可见窗口内）。
String selectionToText({
  required List<CellRow?> cellRows,
  required int firstLine,
  required int cols,
  required TerminalSelection selection,
}) {
  if (cols <= 0) return '';

  final buffer = StringBuffer();
  var first = true;
  for (var line = selection.startLine; line <= selection.endLine; line++) {
    final rowIndex = line - firstLine;
    if (rowIndex < 0 || rowIndex >= cellRows.length) continue;
    final row = cellRows[rowIndex];
    if (row == null || row.length < cols * TerminalCell.intsPerCell) continue;
    final range = selection.rangeForLine(line, cols);
    if (range == null) continue;

    // 宽字符边界对齐：选到宽字符的第二格时把整个字符带上，
    // 否则拖到半个中文时会漏字（复制出来比看到的少一个）。
    final start = _alignStart(row, range.start, cols);
    final end = _alignEnd(row, range.end, cols);

    if (!first) buffer.write('\n');
    first = false;
    buffer.write(_rowText(row, start, end));
  }
  return buffer.toString();
}

/// @brief 起始列落到宽字符第二格时，回退到该宽字符的首格。
///
/// 判据只能是"上一格宽度为 2"：占位格与空白的 `content` 都是 0，
/// 单看自己分不出来（见 painter 里的同一处理）。
int _alignStart(CellRow row, int start, int cols) {
  var col = start.clamp(0, cols - 1);
  if (col > 0 &&
      TerminalCell.widthOf(row[(col - 1) * TerminalCell.intsPerCell]) == 2) {
    col -= 1;
  }
  return col;
}

/// @brief 结束列落到宽字符首格时，把它的第二格也纳入（文本侧同为跳过 0 码位）。
int _alignEnd(CellRow row, int end, int cols) {
  var col = end.clamp(0, cols - 1);
  if (TerminalCell.widthOf(row[col * TerminalCell.intsPerCell]) == 2 &&
      col + 1 < cols) {
    col += 1;
  }
  return col;
}

/// @brief 把一行 `[start, end]` 列还原成文本，并裁掉尾部空白。
String _rowText(CellRow row, int start, int end) {
  final buffer = StringBuffer();
  for (var i = start; i <= end; i++) {
    final code = TerminalCell.codePointOf(row[i * TerminalCell.intsPerCell]);
    if (code == 0) continue; // 空白 / 宽字符第二格
    buffer.writeCharCode(code);
  }
  var text = buffer.toString();
  var end2 = text.length;
  while (end2 > 0 && text.codeUnitAt(end2 - 1) == 0x20) {
    end2--;
  }
  if (end2 != text.length) text = text.substring(0, end2);
  return text;
}

/// @brief 复制动作的出口签名（默认写系统剪贴板，测试里可替换）。
typedef ClipboardWriter = Future<void> Function(String text);

/// @brief 默认复制器：把文本写进系统剪贴板。
///
/// 空文本不写 —— 否则会把用户剪贴板里原来的内容清空。
Future<void> writeClipboard(String text) async {
  if (text.isEmpty) return;
  await Clipboard.setData(ClipboardData(text: text));
}
