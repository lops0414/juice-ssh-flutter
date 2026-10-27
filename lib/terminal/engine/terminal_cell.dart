import 'dart:typed_data';

import 'package:xterm/xterm.dart';

/// @brief 一个终端 cell 的**可跨 isolate 传输**的扁平表示。
///
/// 为什么不用对象：一行 200 列 × 40 行 = 8000 个对象，每帧都新建会让 GC 抖动，
/// 也抵消了"把解析搬走"的收益。这里一行就是一个 `Int32List`，
/// 每 cell 固定 4 个 int：`[content, foreground, background, flags]`。
///
/// 字段语义与 xterm 4.0.0 的 `CellData` **逐字段一致，不做任何再编码**
/// （见 `docs/isolate-terminal-design.md` 4.5 节，以及
/// `xterm-4.0.0/lib/src/core/cell.dart:3-66`、`.../buffer/line.dart:64-70`）：
/// * `content`   —— xterm 的原始 content 字：`码位 | (显示宽度 << 22)`。
///   取码位要 `content & CellContent.codepointMask`（`cell.dart:62`），
///   取宽度要 `content >> CellContent.widthShift`（`cell.dart:64`）。
///   宽字符占两格，第二格 content 为 0；
/// * `foreground` / `background` —— **裸值**：低 24 位是颜色值，高 2 位是类型
///   （`CellColor.typeMask`，见 `cell.dart:49-59`），由 UI 侧按 `TerminalTheme`
///   解析成实际颜色（规则照抄 `xterm-4.0.0/lib/src/ui/painter.dart:244-278`），
///   引擎侧不解析；
/// * `flags`     —— `CellFlags` 位标志（`buffer/cell_flags.dart:1-9`）：
///   第 0 位 bold、第 3 位 underline、第 5 位 inverse ……原样透传。
class TerminalCell {
  /// @brief 构造。
  const TerminalCell({
    required this.content,
    required this.foreground,
    required this.background,
    required this.flags,
  });

  /// @brief xterm 原始 content 字（码位 + 宽度位）。
  final int content;

  /// @brief 前景裸值。
  final int foreground;

  /// @brief 背景裸值。
  final int background;

  /// @brief 属性位标志。
  final int flags;

  /// @brief 每个 cell 占用的 int 数。
  static const int intsPerCell = 4;

  /// @brief 一行 [cols] 列的扁平缓冲长度。
  static int rowLength(int cols) => cols * intsPerCell;

  /// @brief [content] 里的字符码位。
  static int codePointOf(int content) =>
      content & CellContent.codepointMask;

  /// @brief [content] 里的显示宽度（0 = 空白/被宽字符占用的第二格，2 = 宽字符）。
  static int widthOf(int content) => content >> CellContent.widthShift;
}

/// @brief 一行 cell 的扁平缓冲（长度 = `cols * 4`）。
typedef CellRow = Int32List;

/// @brief `BufferLine` → [CellRow] 的适配层（引擎侧与测试共用）。
///
/// 为什么需要这一层：xterm 4.0.0 的 `BufferLine` 不暴露 `BufferCell` 对象，
/// 只提供填充式接口
/// `void getCellData(int index, CellData cellData)`（`line.dart:64`），
/// 且 `CellData` 是**可复用实例**（`cell.dart:3-26`，字段全可变）——
/// 每列 new 一个对象就白白增加 rows×cols 次分配。
/// 所以这里由调用方持有唯一一个 [scratch] 反复填充，直接平铺进 [row]。
///
/// [line] 是 `package:xterm/xterm.dart` 已导出的类型
/// （`xterm.dart:1` → `core.dart:4` 导出 `src/core/buffer/line.dart`，
/// `core.dart:9` 导出 `src/core/cell.dart`），不需要 `src/` 私有导入。
void fillCellRow(
  BufferLine line,
  CellRow row, {
  required int cols,
  required CellData scratch,
}) {
  // line.length 可能短于 cols（刚建的行、或宽字符留下的尾巴），
  // 也可能长于 cols（历史行在被 resize 之前）；两种都要裁剪，
  // 否则会读到 `_data` 里越界的陈旧值。
  final limit = cols < line.length ? cols : line.length;
  var i = 0;
  for (; i < limit; i++) {
    line.getCellData(i, scratch);
    final base = i * TerminalCell.intsPerCell;
    row[base] = scratch.content;
    row[base + 1] = scratch.foreground;
    row[base + 2] = scratch.background;
    row[base + 3] = scratch.flags;
  }
  // 剩余列一律清零（= 空白 cell，前景/背景都是 normal）。
  for (var j = i * TerminalCell.intsPerCell; j < row.length; j++) {
    row[j] = 0;
  }
}

/// @brief 把一行 cell 还原成纯文本（测试与选择/复制使用）。
///
/// 注意 `content` 不是裸码位（高 10 位是显示宽度），必须用
/// `CellContent.codepointMask` 掩掉，否则宽字符会被还原成乱码。
/// 逻辑与 `BufferLine.getText()`（`line.dart:325-344`）对齐：
/// 码位 0 的格子跳过。
String cellRowToText(CellRow row, int cols) {
  final buffer = StringBuffer();
  for (var i = 0; i < cols; i++) {
    final code = TerminalCell.codePointOf(
      row[i * TerminalCell.intsPerCell],
    );
    if (code == 0) continue;
    buffer.writeCharCode(code);
  }
  return buffer.toString();
}

/// @brief 把一行写成扁平缓冲的辅助函数（引擎侧使用）。
class CellRowWriter {
  /// @brief 为一整行分配缓冲。
  CellRowWriter(this.cols) : row = Int32List(cols * TerminalCell.intsPerCell);

  /// @brief 列数。
  final int cols;

  /// @brief 目标缓冲。
  final CellRow row;

  /// @brief 写入第 [index] 列的 cell。
  void set(
    int index, {
    required int content,
    required int foreground,
    required int background,
    required int flags,
  }) {
    if (index < 0 || index >= cols) return;
    final base = index * TerminalCell.intsPerCell;
    row[base] = content;
    row[base + 1] = foreground;
    row[base + 2] = background;
    row[base + 3] = flags;
  }

  /// @brief 读取第 [index] 列的 cell。
  TerminalCell get(int index) {
    final base = index * TerminalCell.intsPerCell;
    return TerminalCell(
      content: row[base],
      foreground: row[base + 1],
      background: row[base + 2],
      flags: row[base + 3],
    );
  }

  /// @brief 把某列之后的内容整体右移一格（用于宽字符占位）。
  void shiftRight(int fromIndex, int count) {
    if (fromIndex < 0 || fromIndex + count > cols) return;
    final src = fromIndex * TerminalCell.intsPerCell;
    final end = (fromIndex + count) * TerminalCell.intsPerCell;
    for (var i = cols * TerminalCell.intsPerCell - 1; i >= end; i--) {
      row[i] = row[i - TerminalCell.intsPerCell];
    }
    for (var i = src; i < end; i++) {
      row[i] = 0;
    }
  }
}
