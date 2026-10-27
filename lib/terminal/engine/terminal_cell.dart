import 'dart:typed_data';

/// @brief 一个终端 cell 的**可跨 isolate 传输**的扁平表示。
///
/// 为什么不用对象：一行 200 列 × 40 行 = 8000 个对象，每帧都新建会让 GC 抖动，
/// 也抵消了"把解析搬走"的收益。这里一行就是一个 `Int32List`，
/// 每 cell 固定 4 个 int：`[content, foreground, background, flags]`。
///
/// 字段语义与 xterm 4.0.0 的 `CellData` 完全一致（见
/// `docs/isolate-terminal-design.md` 4.5 节）：
/// * `content`   —— 字符码位；宽字符占两格，第二格 content 通常为 0；
/// * `foreground` / `background` —— **裸值**（调色板索引或打包颜色），
///   由 UI 侧按 `TerminalTheme` 解析成实际颜色，引擎侧不解析；
/// * `flags`     —— 粗体/下划线/反斜杠/反显等位标志，原样透传。
class TerminalCell {
  /// @brief 构造。
  const TerminalCell({
    required this.content,
    required this.foreground,
    required this.background,
    required this.flags,
  });

  /// @brief 字符码位。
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
}

/// @brief 一行 cell 的扁平缓冲（长度 = `cols * 4`）。
typedef CellRow = Int32List;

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

/// @brief 把一行的 cell 还原成纯文本（测试与选择/复制使用）。
String cellRowToText(CellRow row, int cols) {
  final buffer = StringBuffer();
  for (var i = 0; i < cols; i++) {
    final code = row[i * TerminalCell.intsPerCell];
    if (code == 0) continue;
    buffer.writeCharCode(code);
  }
  return buffer.toString();
}
