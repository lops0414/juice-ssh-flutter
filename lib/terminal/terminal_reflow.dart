import 'dart:math' as math;

import 'package:xterm/xterm.dart';

import 'pty_trace.dart';
import 'reflow_diag.dart';

/// @brief 是否需要做"逐字符不变"的度量。
///
/// 两个诊断开关任一开启都算：`REFLOW_DIAG` 打转屏验收用的那一套，
/// `PTY_TRACE` 打 zsh 补全丢内容用的那一套，后者同样需要 chars/hash
/// 才能判断"是内容真丢还是只是没画出来"。
const bool _measure = ReflowDiag.enabled || PtyTrace.enabled;

/// @brief 重排前的缓冲快照（**只存引用，不复制 cell 数据**）。
///
/// 关键事实（决定了这份实现的内存开销）：
/// xterm 的 `BufferLine.resize(int)` 只改 `_length`，底层 `Uint32List` 的
/// 内容既不清零也不缩容；`Buffer.resize` 的宽度分支对每行调的就是它。
/// 所以"先持有一份旧行的引用，等 xterm 把尺寸改完，再按新宽度重新读这些
/// 旧行的 cell"是安全的 —— 数据一直都在，不需要另存一份（万行 × 184 列
/// 若真的复制，是几十 MB 级别的开销）。
///
/// 需要自己记的是**每行重排前的有效长度**：`BufferLine.resize` 会把
/// `length` 改成新宽度，之后就分不清哪些 cell 是真实内容、哪些是补齐的空白。
class TerminalReflowSnapshot {
  /// @brief 构造快照。
  const TerminalReflowSnapshot({
    required this.lines,
    required this.lengths,
    required this.wrapped,
    required this.cols,
    required this.rows,
    required this.cursorOffset,
    required this.chars,
    required this.nowrapHash,
    required this.hasSelection,
  });

  /// @brief 重排前的物理行（引用，尺寸变化后仍可读）。
  final List<BufferLine> lines;

  /// @brief 每行的有效长度（`getTrimmedLength`，已含宽字符的第二格）。
  final List<int> lengths;

  /// @brief 每行是否"上一行的续行"（`BufferLine.isWrapped`）。
  final List<bool> wrapped;

  /// @brief 重排前的列数。
  final int cols;

  /// @brief 重排前的行数（视口高度）。
  final int rows;

  /// @brief 光标在"去掉换行后的字符序列"里的绝对偏移。
  final int cursorOffset;

  /// @brief 重排前去掉换行后的字符数（打点用）。
  final int chars;

  /// @brief 重排前去掉换行后的字符序列哈希（不变量）。
  final int nowrapHash;

  /// @brief 是否有选区（有选区时重建会让锚点失效，需要清掉）。
  final bool hasSelection;
}

/// @brief 转屏/宽度变化时的 reflow：**快照文本+属性 → 新建缓冲 → 逐字符重放**。
///
/// 这是照抄原版 JuiceSSH（`UnicodeTranscript.resize` 返回 false 之后调用方走的
/// 慢速重建路径）的模型：
///
/// 1. `UnicodeTranscript.resize` 列数不变只调行数；列数变化**直接返回 false**；
/// 2. 调用方 `snapshot()` 取出文本 + 每个字符的颜色/属性；
/// 3. 用新尺寸**新建** transcript；
/// 4. **逐字符 `emit(ch, color)` 重放** —— 重放走正常写入路径，按新列宽自然折行。
///
/// 所以"横屏后历史内容填满新列宽"不是把旧行拉宽，而是**重新折行**。
class TerminalReflow {
  /// @brief 私有构造。
  const TerminalReflow._();

  /// @brief `CellContent.widthShift`（xterm 4.0.0 `core/cell.dart`）。
  static const int _widthShift = 22;

  /// @brief 捕获重排前的快照；备用屏返回 null（alt buffer 不重排）。
  static TerminalReflowSnapshot? capture(Buffer buffer) {
    if (buffer.isAltBuffer) return null;

    final count = buffer.lines.length;
    final cols = buffer.viewWidth;
    final lines = <BufferLine>[];
    final lengths = <int>[];
    final wrapped = <bool>[];
    // 字符统计只在诊断构建里做：万行缓冲拼一次整文本是毫秒级开销，
    // 正常发版不需要它。
    final text = _measure ? StringBuffer() : null;

    for (var i = 0; i < count; i++) {
      final line = buffer.lines[i];
      // getTrimmedLength 只去掉"从未写入的 cell"（codePoint == 0），
      // 真实写入的空格（0x20）会保留 —— 与 Buffer.getText 的口径一致，
      // 所以 chars / nowrapHash 在重排前后可以逐位比对。
      final length = line.getTrimmedLength(cols);
      lines.add(line);
      lengths.add(length);
      wrapped.add(line.isWrapped);
      if (text != null && length > 0) text.write(line.getText(0, length));
    }

    // 光标绝对偏移：前面所有物理行的字符数 + 本行光标左侧的列数。
    final cursorRow = buffer.absoluteCursorY.clamp(0, math.max(0, count - 1)).toInt();
    var offset = 0;
    for (var i = 0; i < cursorRow; i++) {
      offset += lengths[i];
    }
    offset += math.min(buffer.cursorX, lengths.isEmpty ? 0 : lengths[cursorRow]);

    final plain = text?.toString() ?? '';
    return TerminalReflowSnapshot(
      lines: lines,
      lengths: lengths,
      wrapped: wrapped,
      cols: cols,
      rows: buffer.viewHeight,
      cursorOffset: offset,
      chars: _measure ? ReflowDiag.nowrapChars(plain) : 0,
      nowrapHash: _measure ? ReflowDiag.nowrapHash(plain) : 0,
      hasSelection: false,
    );
  }

  /// @brief 按新列宽重放快照，替换掉 [buffer] 的全部行；返回重排后的统计。
  ///
  /// 调用时机：**必须是 xterm 已经把 `viewWidth/viewHeight` 更新成新值之后**
  /// （否则 `setCursor` 会按旧视口高度 clamp）。本项目的调用点在
  /// `ReflowingTerminal.resize` 里 `super.resize(...)` 之后。
  static TerminalReflowStats? rebuild(
    Buffer buffer,
    TerminalReflowSnapshot snapshot,
    int newCols,
    int newRows,
  ) {
    if (buffer.isAltBuffer || newCols <= 0 || newRows <= 0) return null;

    final out = <BufferLine>[];
    var line = BufferLine(newCols);
    var column = 0;
    var lineWrapped = false;
    var written = 0;
    int? cursorColumn;
    int? cursorLine;
    var logicalLines = 1;
    final cell = CellData.empty();

    /// 结束当前物理行，开一行新的。
    void flush({required bool nextWrapped}) {
      line.isWrapped = lineWrapped;
      out.add(line);
      line = BufferLine(newCols);
      lineWrapped = nextWrapped;
      column = 0;
    }

    for (var i = 0; i < snapshot.lines.length; i++) {
      final source = snapshot.lines[i];
      final length = snapshot.lengths[i];
      if (i > 0) {
        if (!snapshot.wrapped[i]) {
          // 源行的这一行不是续行 → 逻辑行结束。
          flush(nextWrapped: false);
          logicalLines++;
        } else if (column >= newCols) {
          // 续行，且上一段刚好写满 → 从新的一行接着写（链式折行）。
          flush(nextWrapped: true);
        }
      }
      var j = 0;
      while (j < length) {
        source.getCellData(j, cell);
        final width = cell.content >> _widthShift;
        final advance = width == 2 ? 2 : 1;
        if (column + advance > newCols) {
          // 写不下 → 自然折行，新行标记为"续行"（与原版 emit 走写入路径同义）。
          flush(nextWrapped: true);
        }
        if (cursorColumn == null && written >= snapshot.cursorOffset) {
          cursorColumn = column;
          cursorLine = out.length;
        }
        line.setCellData(column, cell);
        column += advance;
        written += advance;
        j += advance;
      }
    }
    // 最后一行同样要收进缓冲（flush 只负责把当前行追加进去）。
    line.isWrapped = lineWrapped;
    out.add(line);
    line = BufferLine(newCols);

    // 先砍掉**前导空行**：内容必须从 row 0 开始（用户验收口径：顶部对齐、
    // 空白只在末尾）。
    //
    // 真机实测的病因就是这个：键盘弹起时 `viewHeight=24` 而 `lines.length=48`
    // （缓冲带 scrollback），内容停在 23..47 行；键盘收起变高到 48 行时，
    // xterm 只把 `_cursorY` 往下推、行不动，于是屏幕上"内容从 40% 处开始、
    // 上方一大片空"。重建时把这段前导空行去掉，内容自然回到 0..N。
    var leadingEmpty = 0;
    while (leadingEmpty < out.length &&
        out[leadingEmpty].getTrimmedLength(newCols) == 0) {
      leadingEmpty++;
    }
    if (leadingEmpty > 0 && leadingEmpty < out.length) {
      for (var k = 0; k < leadingEmpty; k++) {
        out[k].dispose();
      }
      out.removeRange(0, leadingEmpty);
    }

    // 再砍掉**尾部的空行**再补到一屏。
    //
    // snapshot 抓的是整个 buffer（竖屏 53 行），里面往往只有前 8~20 行有内容，
    // 后面全是未使用的空行。原样 push 回去的话 `lines.length`(48) > `viewHeight`(22)，
    // xterm 的 `scrollBack = length - viewHeight` 会把渲染起点推到第 26 行 ——
    // 屏幕上几乎全是空白。真机实测就是这种情况：`chars=506` 一个字符没丢，
    // 但横屏只能看到首行和提示符两行。
    // 尾部空行没有信息量，砍掉之后 `lines.length <= newRows`、`scrollBack = 0`，
    // 视口正好从第 0 行开始（顶部对齐、非空行连续）。
    while (out.length > newRows) {
      final last = out.last;
      if (last.getTrimmedLength(newCols) == 0) {
        last.dispose();
        out.removeLast();
      } else {
        break;
      }
    }
    // 缓冲区至少要够一屏，否则渲染时视口会悬空。
    while (out.length < newRows) {
      out.add(BufferLine(newCols));
    }

    // **高度变化一律"贴底"**：屏幕 = 缓冲区最后 `viewHeight` 行（`buffer.dart:83`），
    // 变高时视口起点自然上移、顶部露出更多历史内容、底部补空白。
    //
    // 这正是原版 `UnicodeTranscript.resize` 的语义：屏幕变高 N 行时
    // `mScreenFirstRow -= N`（取模回绕），`mActiveTranscriptRows += N`
    // 并以下限 0 收敛 —— 视觉上就是"内容整体下移 N 行、顶部露出 N 行历史、
    // 底部多出 N 行空白"，也就是真终端的贴底行为。项目验收口径同样写着
    // "内容顶部对齐，第一行贴顶，空白只在末尾"（docs/STATE.md）。
    //
    // 曾经试过相反的"视觉锚点"（补空行把视口起点钉死，让屏幕内容一行不挪）：
    // 虽然能保证 zsh 的屏幕行号不变，但用户实测验收不通过 —— 收键盘后内容停在
    // 滚动位置，必须手动往上滑才能看到 MOTD 前半，用户原话："应该自己落回原始
    // 位置，必须和原版标答效果一致"。所以这里**不补锚点行**。
    const keepBottom = 0;

    buffer.lines.clear();
    buffer.lines.pushAll(out);
    line.dispose();

    // 光标必须落在**最后一个非空行的下一行、列 0**（内容末尾），绝不能落到
    // 屏幕底部。病灶：原实现 `cursorLine ?? out.length - 1` —— 重放时若没能
    // 对上 `cursorOffset`（远端输出与快照不同步时会发生），就退化成"最后一行"，
    // 而补满一屏之后最后一行正好是空白底部；zsh 收到 SIGWINCH 就在那儿重绘，
    // 于是屏幕上出现**两个提示符中间夹 16 行空白**（真机 p3170-term.png）。
    var lastNonEmptyRow = -1;
    for (var i = 0; i < out.length; i++) {
      if (out[i].getTrimmedLength(newCols) > 0) lastNonEmptyRow = i;
    }
    // 重放记下的行号要按前导空行裁剪量修正。
    var cursorRow = cursorLine == null ? null : cursorLine - leadingEmpty;
    if (cursorRow == null || cursorRow < 0 || cursorRow >= out.length) {
      cursorRow = lastNonEmptyRow + 1;
      cursorColumn = null;
    }

    final total = buffer.lines.length;
    final scrollBack = math.max(0, total - newRows);
    final absoluteCursor =
        cursorRow.clamp(0, math.max(0, total - 1)).toInt();
    final relativeCursor =
        (absoluteCursor - scrollBack).clamp(0, newRows - 1).toInt();
    buffer.setCursor(cursorColumn ?? 0, relativeCursor);

    final text = _measure ? buffer.getText() : '';
    return TerminalReflowStats(
      oldCols: snapshot.cols,
      newCols: newCols,
      logicalLines: logicalLines,
      physicalLines: total,
      chars: _measure ? ReflowDiag.nowrapChars(text) : 0,
      nowrapHash: _measure ? ReflowDiag.nowrapHash(text) : 0,
      beforeChars: snapshot.chars,
      beforeHash: snapshot.nowrapHash,
      bottomPad: keepBottom,
    );
  }
}

/// @brief 一次重排的前后统计（打点用）。
class TerminalReflowStats {
  /// @brief 构造。
  const TerminalReflowStats({
    required this.oldCols,
    required this.newCols,
    required this.logicalLines,
    required this.physicalLines,
    required this.chars,
    required this.nowrapHash,
    required this.beforeChars,
    required this.beforeHash,
    this.bottomPad = 0,
  });

  /// @brief 重排前列数。
  final int oldCols;

  /// @brief 重排后列数。
  final int newCols;

  /// @brief 合并后的逻辑行数（`isWrapped` 合并）。
  final int logicalLines;

  /// @brief 重排后物理行数。
  final int physicalLines;

  /// @brief 重排后去掉换行的字符数。
  final int chars;

  /// @brief 重排后去掉换行的字符序列哈希。
  final int nowrapHash;

  /// @brief 重排前去换行字符数。
  final int beforeChars;

  /// @brief 重排前去换行哈希。
  final int beforeHash;

  /// @brief 内容是否逐字符保持不变（chars 与 nowrapHash 同时相等）。
  bool get intact => chars == beforeChars && nowrapHash == beforeHash;

  /// @brief 这次重建在末尾补了几行"视觉锚点"空行（纯高度变高时 > 0）。
  ///
  /// 页面层裁末尾空行时必须把这段留着，否则锚点刚补上就被裁掉
  /// （`terminal_page._trimTrailingBlankLines`）。
  final int bottomPad;
}

/// @brief 带自研 reflow 的 [Terminal]。
///
/// 为什么必须覆写 [resize] 而不是在外面观察：xterm 的 `Buffer.resize` 在宽度变化时
/// 会把每行**截断/补齐**，截断是不可逆的 —— 等 resize 之后再去重排，被截掉的字符
/// 已经没了。所以顺序只能是：
///
/// ```
/// 1. 先快照（此时行还是旧宽度，内容完整）
/// 2. super.resize（xterm 自己更新 viewWidth/viewHeight，并对行做有损裁剪）
/// 3. 用快照按新宽度重放，替换缓冲内容
/// ```
///
/// 第 3 步之后缓冲区已经是新宽度的正确内容，随后 `Buffer.resize` 的宽度分支
/// （`line.resize(newWidth)`）对同等宽度的行是 no-op，不会二次破坏。
///
/// `Terminal.reflowEnabled` 保持 **false**：xterm 自带的 `reflow()` 在环形缓冲上
/// 有行序错位的历史缺陷（见 AGENTS.md 第 4 条），本项目一律走这条自研路径。
class ReflowingTerminal extends Terminal {
  /// @brief 构造。
  ReflowingTerminal({
    super.maxLines,
    super.onBell,
    super.onTitleChange,
    super.onIconChange,
    super.onOutput,
    super.onResize,
    super.platform,
    super.inputHandler,
    super.mouseHandler,
    super.reflowEnabled,
  });

  /// @brief 退化尺寸的下限：低于它不重排（网格太小，重排只会制造垃圾）。
  static const int minColumns = 20;

  /// @brief 退化行数下限。
  static const int minRows = 5;

  /// @brief 最近一次重排的统计（没有重排时为 null）。
  TerminalReflowStats? lastReflow;

  /// @brief 重排累计次数（打点用）。
  int reflowCount = 0;

  /// @brief 上一次重建在末尾补的"视觉锚点"空行数（纯高度变高时 > 0）。
  ///
  /// 页面层裁末尾空行时要按它留出这段，否则等于把锚点裁掉
  /// （见 `TerminalReflowStats.bottomPad`）。
  int lastBottomPad = 0;

  /// @brief 宽度变化（转屏）后是否给页面层发了一张"允许裁一次尾部空行"的许可。
  ///
  /// 为什么必须限定在宽度变化：裁掉缓冲区末尾的空行会让视口起点**前移**
  /// （[xterm 视口 = 最后 viewHeight 行](`buffer.dart:83`)），屏幕上的内容整体
  /// 上移若干行。远端（zsh）仍按它自己记的行号做绝对定位与 `ESC[J`，于是擦在
  /// 真实内容上 —— 真机复现：Tab 补全菜单 → Esc → 立刻收键盘，MOTD 被擦掉
  /// 一半，日志里就是 `trimmed=12` 紧跟一次 `scrollBack 12 → 0`。
  ///
  /// 转屏（列数变化）是唯一安全的时机：zsh 收到 SIGWINCH 会整屏重排重绘，
  /// 我们这边也必须把上一尺寸的残留行清掉（否则首行被顶出屏幕）。
  /// 纯高度变化（键盘起落）与远端输出都不许裁。
  bool _widthResizePending = false;

  /// @brief 取走一张"宽度变化后允许裁剪一次"的许可。
  bool takeWidthResizePermit() {
    final permit = _widthResizePending;
    _widthResizePending = false;
    return permit;
  }

  @override
  void resize(
    int newWidth,
    int newHeight, [
    int? pixelWidth,
    int? pixelHeight,
  ]) {
    final oldWidth = viewWidth;
    final oldHeight = viewHeight;
    final sizeChanged = newWidth != oldWidth || newHeight != oldHeight;
    final widthChanged = newWidth != oldWidth;
    final usable = newWidth >= minColumns &&
        newHeight >= minRows &&
        oldWidth >= minColumns &&
        oldHeight >= minRows;

    // **宽度变了、或者高度变了（两个方向都算）**，都必须先 capture 再重建。
    //
    // 两个都是实测踩出来的：
    // 1. 原来只判 `widthChanged`，纯高度变化交给 xterm 的 `Buffer.resize`。
    //    它在**变高**时把内容**锚到底部**（新行插在顶部）——真机 51x24 收键盘
    //    变 51x53，20 行内容停在 33..52 行，屏幕上 60% 是空的，用户看到的就是
    //    "内容从屏幕中间开始、提示符贴底"。
    // 2. 它在**变矮**时直接删顶部行，而这个 buffer 没有 scrollback 余量，
    //    内容真丢（实测 51x41 弹键盘变 51x14，chars 491→343，连按几次只剩 69）。
    //
    // 自己重建的语义：内容永远从第 0 行开始（顶部对齐），不够的行补在**底部**，
    // 光标保持绝对行索引；内容比新网格高时其余部分留在 `lines` 里当 scrollback。
    final needsReflow =
        (widthChanged || newHeight != oldHeight) && usable;
    // 转屏是唯一允许页面层裁尾部空行（会移动视口起点）的时机，见
    // `_widthResizePending`。退化尺寸不算：那种情况下我们根本没重建。
    if (widthChanged && usable) _widthResizePending = true;
    final snapshot =
        needsReflow ? TerminalReflow.capture(mainBuffer) : null;

    super.resize(newWidth, newHeight, pixelWidth, pixelHeight);

    if (snapshot != null) {
      final stats = TerminalReflow.rebuild(mainBuffer, snapshot, newWidth, newHeight);
      if (stats != null) {
        lastReflow = stats;
        lastBottomPad = stats.bottomPad;
        reflowCount++;
        ReflowDiag.log(
          'reflow cols=${stats.oldCols}->${stats.newCols} '
          'rows=$oldHeight->$newHeight '
          'logical=${stats.logicalLines} physical=${stats.physicalLines} '
          'anchor=top pad=${stats.bottomPad} '
          'contentRows=0..${stats.logicalLines > 0 ? stats.logicalLines - 1 : 0} '
          // 缓冲总行数：反复转屏时若它单调增长，就是"越转越丢"的典型病因，
          // 所以每一次 reflow 都打出来对账。
          'bufferLines=${mainBuffer.lines.length} '
          'chars=${stats.beforeChars}->${stats.chars} '
          'nowrapHash=${stats.beforeHash}->${stats.nowrapHash} '
          'intact=${stats.intact}',
        );
        _logRowLayout(mainBuffer);
      }
    } else if (sizeChanged) {
      // 只会在 alt buffer 或退化尺寸时走到这里（正常的高度变化也会重建）。
      // 这里必须显式打 `anchor=xterm` —— xterm 的 Buffer.resize 在变高时锚底、
      // 变矮时删顶部行，两种都不是我们想要的语义。
      ReflowDiag.log(
        'resize-no-reflow cols=$oldWidth->$newWidth rows=$oldHeight->$newHeight '
        'alt=$isUsingAltBuffer usable=$usable anchor=xterm '
        'chars=${_measure ? ReflowDiag.nowrapChars(mainBuffer.getText()) : 0}',
      );
      _logRowLayout(mainBuffer);
    }
  }

  /// @brief 打出新缓冲里每一行的真实位置（只有诊断构建才跑）。
  ///
  /// 只打 `chars` 总和是不够的：数据一个字符没丢、但行落在空白区时，
  /// `chars`/`nowrapHash` 一模一样，屏幕上却是空的（真机横屏就是这个症状）。
  /// 所以每次重建后都把**非空行的行号 + 行首**列出来，判定标准：
  /// 非空行从 `row=0` 开始**连续**，`scrollBack == 0`。
  static void _logRowLayout(Buffer buffer) {
    if (!_measure) return;
    final viewWidth = buffer.viewWidth;
    var nonEmpty = 0;
    var lastNonEmpty = -1;
    final heads = <String>[];
    for (var i = 0; i < buffer.lines.length; i++) {
      final line = buffer.lines[i];
      final len = line.getTrimmedLength(viewWidth);
      if (len == 0) continue;
      nonEmpty++;
      lastNonEmpty = i;
      if (heads.length < 24) {
        heads.add('$i:${line.getText(0, math.min(20, len)).trimRight()}');
      }
    }
    ReflowDiag.log(
      'layout viewHeight=${buffer.viewHeight} lines=${buffer.lines.length} '
      'nonEmpty=$nonEmpty cursorRow=${buffer.absoluteCursorY} cursorX=${buffer.cursorX} '
      'lastNonEmpty=$lastNonEmpty '
      // 光标必须落在"最后一个非空行 + 1"。注意要比**绝对行号**——
      // `cursorY` 是相对视口的，有 scrollBack 时两者不等，拿相对值比会误报。
      'cursorOk=${buffer.absoluteCursorY == lastNonEmpty + 1} '
      'scrollBack=${buffer.lines.length - buffer.viewHeight} '
      'anchor=top rows=${heads.join('|')}',
    );
  }
}
