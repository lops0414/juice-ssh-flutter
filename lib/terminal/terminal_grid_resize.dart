import 'package:flutter/foundation.dart';
import 'package:xterm/xterm.dart';

/// @brief 诊断开关：`--dart-define=REFLOW_DIAG=true` 编译期打开，发版恒为 false。
const bool kReflowDiag = bool.fromEnvironment('REFLOW_DIAG');

/// @brief 打一行 `REFLOW ...` 诊断（只有诊断构建才会真的输出）。
///
/// 用 `print` 而不是 `debugPrint`：release 下 `debugPrint` 会节流丢日志，
/// 而这里要看的恰恰是连续几帧的尺寸序列（`adb logcat -s flutter`）。
void reflowLog(String message) {
  if (!kReflowDiag) return;
  // ignore: avoid_print
  print('REFLOW $message');
}

/// @brief 改网格 + **零丢失**重建缓冲（v2 唯一允许的 resize 入口）。
///
/// ## 为什么不能直接用 xterm 的 `Buffer.resize`
///
/// `Terminal.resize` → `Buffer.resize` 有两处硬伤，都会吞历史内容：
///
/// 1. 高度收缩分支先 `lines.pop()` 再 reflow，而 `Buffer.reflow` **只重建行、
///    不重新定位光标**；光标落到内容中间后，远端收到 `SIGWINCH` 重绘提示符就把
///    已有输出覆盖掉。
/// 2. `Buffer.resize` 用 `IndexAwareCircularBuffer.replaceWith` 装回 reflow 结果，
///    而它在缓冲绕过一圈（`_startIndex != 0`，scrollback 写满过）时按**旧**
///    `_startIndex` 写槽位再归零，行序整体错位；长度小于 `maxLength` 时还会留
///    空洞，`buffer.lines[i]` 直接取到 null。
///
/// 所以这里走"快照 → 改尺寸 → 重建"三步，和原版（Android Terminal Emulator 的
/// `setScreenSize` 只裁/补、从不重排）语义一致：
///
/// * **快照**：在 xterm 动缓冲之前，把每行有效内容与光标位置记下来；宽度变化时
///   用 `BufferLine.copyFrom` 搬 cell（颜色/字体属性一并保留，宽字符不劈开）；
/// * **改尺寸**：`Terminal.resize` 只发生**一次**，PTY 的 `window-change` 在这里
///   发出（`onResize` → `SshSession.resize`），行列数由它维护；
/// * **重建**：按新宽度重新装箱，用 `clear()` + `pushAll` 装回去（**不用**有 bug
///   的 `replaceWith`），再用 CUP 序列把光标送回内容所在位置。
class TerminalGridResize {
  /// @brief 真正执行过的 resize 次数（一次 = 一个远端 `window-change`）。
  static int appliedCount = 0;

  /// @brief 把终端改成 [columns]×[rows]；尺寸没变时什么都不做（幂等）。
  ///
  /// 返回是否真的改过。调用方负责保证 `columns/rows` 是**终值**：这里不做任何
  /// 防抖/合并，看见不同就改 —— 但输入恒定，所以一次用户动作只会走到一次。
  static bool apply(
    Terminal terminal,
    int columns,
    int rows, {
    int pixelWidth = 0,
    int pixelHeight = 0,
  }) {
    if (columns < 1 || rows < 1) return false;
    if (columns == terminal.viewWidth && rows == terminal.viewHeight) {
      return false;
    }
    if (kReflowDiag) reflowLog('before ${fingerprint(terminal)}');
    final rebuilt = _snapshot(terminal, columns, rows);

    // 唯一的一次尺寸变更：PTY 的 window-change 随 `onResize` 一起发出。
    terminal.resize(columns, rows, pixelWidth, pixelHeight);
    if (rebuilt != null) _install(terminal, rebuilt);
    appliedCount++;

    // `Terminal.resize` 自己不通知监听者（只有 write 会），少了这一下渲染层
    // 在远端不出声时会一直停在旧网格上。
    terminal.write('');
    if (kReflowDiag) reflowLog('after ${fingerprint(terminal)}');
    return true;
  }

  /// @brief 缓冲内容指纹：列数、可见字符总数、字符码累加和。
  ///
  /// 转屏前后各打一行，逐字符零丢失可以直接用 `chars`/`hash` 对账
  /// （远端 shell 收到 `SIGWINCH` 会重画提示符，于是 `chars` 变大 —— 那不是丢失）。
  static String fingerprint(Terminal terminal) {
    final buffer = terminal.buffer;
    var chars = 0;
    var hash = 0;
    for (var i = 0; i < buffer.lines.length; i++) {
      final line = buffer.lines[i];
      final length = line.getTrimmedLength(terminal.viewWidth);
      if (length <= 0) continue;
      chars += length;
      for (var c = 0; c < length; c++) {
        hash = (hash + line.getCodePoint(c)) & 0x7fffffff;
      }
    }
    return 'cols=${terminal.viewWidth} rows=${terminal.viewHeight} '
        'lines=${buffer.lines.length} chars=$chars hash=$hash '
        'cursor=(${buffer.cursorX},${buffer.cursorY})';
  }

  // ---------------------------------------------------------------------------
  // 重建缓冲
  // ---------------------------------------------------------------------------

  /// @brief 按 [newWidth] / [newHeight] 从当前缓冲算出重建结果。
  ///
  /// 备用屏（htop/vim 这类全屏程序）返回 null：它本来就只有一屏、没有回滚缓冲，
  /// 沿用 xterm 自己的裁/补行为，转屏后由远端程序自己重画。
  static _RebuiltBuffer? _snapshot(
    Terminal terminal,
    int newWidth,
    int newHeight,
  ) {
    final buffer = terminal.buffer;
    if (buffer.isAltBuffer) return null;

    final oldWidth = terminal.viewWidth;
    final lines = buffer.lines;
    final count = lines.length;
    if (count == 0) return null;

    final parts = List<_LinePart>.generate(count, (i) {
      final line = lines[i];
      return _LinePart(
        line,
        // 用旧宽度取有效内容：变窄时不能把已经折行的内容当成"到边就被裁掉"。
        line.getTrimmedLength(oldWidth),
        line.isWrapped,
      );
    });

    final cursorAbsolute = buffer.absoluteCursorY.clamp(0, count - 1);
    final cursorX = buffer.cursorX;

    final out = <BufferLine>[];
    var cursorIndex = -1;
    var cursorColumn = 0;

    if (newWidth == oldWidth) {
      // 宽度没变（软键盘弹/收、键位条显/隐）：行对象原样装回，不拷 cell。
      out.addAll(parts.map((part) => part.line));
      cursorIndex = cursorAbsolute;
      cursorColumn = cursorX;
    } else {
      var i = 0;
      while (i < count) {
        final groupStart = i;
        final members = <_LinePart>[parts[i]];
        // 逻辑行 = 首行 + 后续带 isWrapped 标记的续行。
        while (i + 1 < count && parts[i + 1].wrapped) {
          i++;
          members.add(parts[i]);
        }
        final groupEnd = i;
        i++;

        final chunkStart = out.length;
        final cursorMemberIndex =
            cursorAbsolute >= groupStart && cursorAbsolute <= groupEnd
                ? cursorAbsolute - groupStart
                : -1;
        var cursorOffset = -1;
        if (cursorMemberIndex >= 0) {
          var acc = 0;
          for (var k = 0; k < cursorMemberIndex; k++) {
            acc += members[k].trimmed;
          }
          cursorOffset = acc + cursorX;
        }

        var chunk = BufferLine(newWidth);
        var chunkLength = 0;
        for (final member in members) {
          var from = 0;
          while (from < member.trimmed) {
            var take = member.trimmed - from;
            final space = newWidth - chunkLength;
            if (take > space) take = space;
            // 不要把双宽字符劈成两半（与 xterm 自己的处理一致）。
            if (take > 0 && member.line.getWidth(from + take - 1) == 2) {
              take--;
            }
            if (take <= 0) {
              chunk.isWrapped = true;
              out.add(chunk);
              chunk = BufferLine(newWidth);
              chunkLength = 0;
              continue;
            }
            chunk.copyFrom(member.line, from, chunkLength, take);
            from += take;
            chunkLength += take;
            if (chunkLength == newWidth) {
              chunk.isWrapped = true;
              out.add(chunk);
              chunk = BufferLine(newWidth);
              chunkLength = 0;
            }
          }
        }

        final chunkCount = out.length - chunkStart;
        if (chunkLength > 0 || chunkCount == 0) {
          // 逻辑行到此结束：末段不再带折行标记。
          chunk.isWrapped = false;
          out.add(chunk);
        } else {
          // 内容正好填满：最后一个已入列的段才是逻辑行末尾。
          out[out.length - 1].isWrapped = false;
        }

        if (cursorOffset >= 0) {
          final groupChunks = out.length - chunkStart;
          final index = (cursorOffset ~/ newWidth).clamp(0, groupChunks - 1);
          cursorIndex = chunkStart + index;
          cursorColumn =
              (cursorOffset - index * newWidth).clamp(0, newWidth - 1);
        }
      }
    }

    if (cursorIndex < 0) {
      cursorIndex = out.length - 1;
      cursorColumn = 0;
    }

    // 每行都要铺满新宽度：`copyFrom` 只把行拉到内容长度，长度小于 viewWidth 的
    // 行会让远端随后的写入落在 `_length` 之外（`getTrimmedLength` 看不见）。
    for (final line in out) {
      if (line.length != newWidth) line.resize(newWidth);
    }

    // 光标以下的空行只是屏幕填充：转屏后留着它们会把内容顶出可视区。
    while (out.length - 1 > cursorIndex &&
        out.last.getTrimmedLength(newWidth) == 0) {
      out.removeLast();
    }

    // 缓冲至少要能铺满一屏。
    while (out.length < newHeight) {
      out.add(BufferLine(newWidth));
    }

    return _RebuiltBuffer(out, cursorIndex, cursorColumn);
  }

  /// @brief 把重建结果装回缓冲，并把光标送回内容所在位置。
  static void _install(Terminal terminal, _RebuiltBuffer rebuilt) {
    final buffer = terminal.buffer;
    final lines = buffer.lines;

    lines.clear();
    // pushAll 超出 maxLines 时丢掉最旧的行，符合回滚缓冲的语义。
    lines.pushAll(rebuilt.lines);

    final dropped = rebuilt.lines.length - lines.length;
    final absolute = (rebuilt.cursorIndex - dropped).clamp(0, lines.length - 1);
    final row =
        (absolute - (lines.length - terminal.viewHeight)).clamp(0, terminal.viewHeight - 1);
    final column = rebuilt.cursorColumn.clamp(0, terminal.viewWidth - 1);

    if (buffer.cursorY != row || buffer.cursorX != column) {
      // `Buffer` 没有公开的光标定位 API，用 CUP 序列把光标送回内容所在位置。
      // 此时 `Terminal.resize` 已把滚屏边距复位成整屏，CUP 即绝对定位。
      terminal.write('\x1b[${row + 1};${column + 1}H');
    }
  }
}

/// @brief 快照里的一行：行对象 + 旧宽度下的有效长度 + 折行标记。
@immutable
class _LinePart {
  /// @brief 构造。
  const _LinePart(this.line, this.trimmed, this.wrapped);

  /// @brief 原缓冲行。
  final BufferLine line;

  /// @brief 旧宽度下的有效内容长度。
  final int trimmed;

  /// @brief 是否是上一行折下来的续行。
  final bool wrapped;
}

/// @brief 重建结果：行列表 + 光标位置。
@immutable
class _RebuiltBuffer {
  /// @brief 构造。
  const _RebuiltBuffer(this.lines, this.cursorIndex, this.cursorColumn);

  /// @brief 重建后的行。
  final List<BufferLine> lines;

  /// @brief 光标所在行在 [lines] 中的下标。
  final int cursorIndex;

  /// @brief 光标列。
  final int cursorColumn;
}