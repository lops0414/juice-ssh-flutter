// 转屏重排（reflow）回归测试：**按新宽度重新折行** 且 **内容一个都不丢**。
//
// 用户实测的两个问题（老终端）：
//   1. 竖屏正常，切横屏后已有内容仍按竖屏宽度换行（= 没重排）；
//   2. 历史上把 `reflowEnabled` 打开时，转屏会吞内容。
//
// 本文件断言 `ReflowOnSettleTerminal` 同时满足两条：
//   * 51 列写入 → 稳定到 106 列：所有字符仍在（逐字符比对），且确实重排
//     （最长行变长、有内容的行数变少）；
//   * 再稳定回 51 列：同样两条成立；
//   * 转屏动画那一串中间尺寸（含 106x1 这种退化值）：**只在最终尺寸 reflow 一次**，
//     中间一个字都不动、远端 PTY 也只收到一次 window-change。
import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/terminal_reflow.dart';
import 'package:xterm/xterm.dart';

/// @brief 防抖时长：测试里用短的，避免真等 160ms。
const _settle = Duration(milliseconds: 30);

/// @brief 等防抖到期（留足余量）。
Future<void> _waitSettled() =>
    Future<void>.delayed(const Duration(milliseconds: 300));

/// @brief 去掉所有空白后的文本：换行/补空格都被重排改写过，字符本身不该变。
String _squash(String text) => text.replaceAll(RegExp(r'\s'), '');

/// @brief 最长有效行长度（忽略右侧补的空格）。
int _maxLineLength(Terminal terminal) {
  var max = 0;
  for (var i = 0; i < terminal.buffer.lines.length; i++) {
    final length =
        terminal.buffer.lines[i].getTrimmedLength(terminal.viewWidth);
    if (length > max) max = length;
  }
  return max;
}

/// @brief 有内容的行数（不受高度补空行影响，用来判"行数变少"）。
int _contentLineCount(Terminal terminal) {
  var count = 0;
  for (var i = 0; i < terminal.buffer.lines.length; i++) {
    if (terminal.buffer.lines[i].getTrimmedLength(terminal.viewWidth) > 0) {
      count++;
    }
  }
  return count;
}

/// @brief 竖屏 51 列下的一段典型输出：8 行短行 + 一条 120 字符会长折行的长行 + 提示符。
String _payload() {
  final buffer = StringBuffer();
  for (var i = 0; i < 8; i++) {
    buffer.write('$i: 0123456789012345678901234567890123456789\r\n');
  }
  buffer.write('${'A' * 120}\r\n');
  buffer.write(r'pi@opi:~$ ');
  return buffer.toString();
}

/// @brief 记录 PTY 收到的 window-change。
class _ResizeRecorder {
  final List<List<int>> calls = <List<int>>[];

  void record(int width, int height, int pixelWidth, int pixelHeight) {
    calls.add(<int>[width, height, pixelWidth, pixelHeight]);
  }

  List<int> get last => calls.last;
}

void main() {
  test('51 列写入多行 → 稳定到 106 列：字符全在，且按新宽度重排', () async {
    final pty = _ResizeRecorder();
    final terminal = ReflowOnSettleTerminal(
      settleDelay: _settle,
      startupDelay: _settle,
      keyboardDelay: _settle,
      onResize: pty.record,
    );

    // 首次布局的尺寸同样走防抖：连接后只发生一次 resize + 一个 window-change。
    terminal.resize(51, 20);
    await _waitSettled();
    expect(terminal.viewWidth, 51);
    expect(terminal.viewHeight, 20);

    terminal.write(_payload());
    final beforeText = _squash(terminal.buffer.getText());
    final beforeMax = _maxLineLength(terminal);
    final beforeLines = _contentLineCount(terminal);
    expect(beforeMax, 51, reason: '竖屏时最长行应该顶到 51 列');
    expect(beforeText.contains('A' * 120), isTrue);

    // 横屏 106 列：先确认还没生效（防抖中），再等它稳定。
    terminal.resize(106, 12, 760, 320);
    expect(terminal.viewWidth, 51, reason: '中间尺寸不该立刻 reflow');
    await _waitSettled();

    expect(terminal.viewWidth, 106, reason: '稳定后必须按横屏宽度重排');
    expect(terminal.viewHeight, 12);

    final afterText = _squash(terminal.buffer.getText());
    final afterMax = _maxLineLength(terminal);
    final afterLines = _contentLineCount(terminal);

    // ① 所有字符仍在（逐字符比对，顺序也要一致）。
    expect(afterText, beforeText, reason: '重排后内容丢了字符');
    expect(afterText.length, beforeText.length);

    // ② 确实发生了重排：最长行变长、有内容的行数变少。
    expect(afterMax, 106, reason: '没有按 106 列重新折行');
    expect(afterMax, greaterThan(beforeMax));
    expect(afterLines, lessThan(beforeLines),
        reason: '重排后行数应该变少（被折的 3 行并成 1 行）');

    // PTY 与网格一致：首帧一次 + 稳定后一次，总共两次，最后一次就是终态尺寸。
    expect(pty.calls.length, 2,
        reason: '中间尺寸不该再给 PTY 发 window-change（首帧一次 + 稳定后一次）');
    expect(pty.last[0], terminal.viewWidth);
    expect(pty.last[1], terminal.viewHeight);
    expect(pty.last[2], 760);
    expect(pty.last[3], 320);
  });

  test('再稳定回 51 列：同样"字符全在 + 重新重排"', () async {
    final terminal = ReflowOnSettleTerminal(
      settleDelay: _settle,
      startupDelay: _settle,
      keyboardDelay: _settle,
    );
    terminal.resize(51, 20);
    await _waitSettled();
    terminal.write(_payload());
    final portraitText = _squash(terminal.buffer.getText());
    final portraitMax = _maxLineLength(terminal);
    final portraitLines = _contentLineCount(terminal);

    terminal.resize(106, 12);
    await _waitSettled();
    expect(terminal.viewWidth, 106);

    // 转回竖屏。
    terminal.resize(51, 20);
    expect(terminal.viewWidth, 106, reason: '中间尺寸不该立刻 reflow');
    await _waitSettled();

    expect(terminal.viewWidth, 51);
    final text = _squash(terminal.buffer.getText());
    expect(text, portraitText, reason: '转回竖屏后内容丢了字符');
    expect(_maxLineLength(terminal), portraitMax, reason: '没有按 51 列重新折行');
    expect(_contentLineCount(terminal), portraitLines);
  });

  test('转屏动画的一串中间尺寸：只在最终尺寸 reflow 一次，中间内容一字不动', () async {
    final pty = _ResizeRecorder();
    final terminal = ReflowOnSettleTerminal(
      settleDelay: _settle,
      startupDelay: _settle,
      keyboardDelay: _settle,
      onResize: pty.record,
    );

    terminal.resize(51, 53);
    await _waitSettled();
    terminal.write(_payload());
    final beforeText = _squash(terminal.buffer.getText());
    final beforeMax = _maxLineLength(terminal);
    expect(pty.calls.length, 1);

    // 真机 `resize_diag.log` 里的形状：竖屏 51 列一路缩高度，中途冒出 106x1 / 106x17，
    // 然后回到竖屏，最后落在横屏 106x17。
    const sequence = <List<int>>[
      [51, 48],
      [51, 46],
      [51, 40],
      [106, 1],
      [106, 17],
      [51, 48],
      [51, 46],
      [51, 2],
      [51, 53],
      [106, 1],
      [106, 17],
    ];
    for (final size in sequence) {
      terminal.resize(size[0], size[1]);
      if (size[1] < 5) continue; // 退化尺寸被整体忽略
      // 宽度不变的中间尺寸（键盘式）网格会立刻跟随盒子；宽度变化的转屏尺寸不动网格。
      // 两种情况下都**不结算**、不动缓冲区、不打扰远端 PTY。
      expect(terminal.viewWidth, 51, reason: '中间尺寸 ${size[0]}x${size[1]} 被立刻应用了');
      expect(_squash(terminal.buffer.getText()), beforeText,
          reason: '中间尺寸 ${size[0]}x${size[1]} 改动了缓冲区内容');
      expect(pty.calls.length, 1, reason: '中间尺寸又给 PTY 发了一次 window-change');
    }

    // 动画停下：只对最终尺寸（106x17）重排一次。
    await _waitSettled();
    expect(terminal.viewWidth, 106);
    expect(terminal.viewHeight, 17);
    expect(pty.calls.length, 2, reason: '一次旋转只该发一次 window-change');
    expect(pty.last[0], 106);
    expect(pty.last[1], 17);

    final afterText = _squash(terminal.buffer.getText());
    expect(afterText, beforeText, reason: '转屏后内容丢了字符');
    expect(_maxLineLength(terminal), 106, reason: '最终尺寸没有 reflow');
    expect(_maxLineLength(terminal), greaterThan(beforeMax));
  });

  test('退化尺寸被忽略：不会把终端缩成 1 列 / 1 行', () async {
    final pty = _ResizeRecorder();
    final terminal = ReflowOnSettleTerminal(
      settleDelay: _settle,
      startupDelay: _settle,
      keyboardDelay: _settle,
      onResize: pty.record,
    );
    terminal.resize(51, 20);
    terminal.write('hello\r\n');
    final text = _squash(terminal.buffer.getText());

    terminal.resize(10, 20);
    terminal.resize(106, 1);
    await _waitSettled();

    expect(terminal.viewWidth, 51);
    expect(terminal.viewHeight, 20);
    expect(terminal.hasPendingResize, isFalse);
    expect(pty.calls.length, 1);
    expect(_squash(terminal.buffer.getText()), text);
  });

  test('尺寸没变时不重复通知 PTY', () async {
    final pty = _ResizeRecorder();
    final terminal = ReflowOnSettleTerminal(
      settleDelay: _settle,
      startupDelay: _settle,
      keyboardDelay: _settle,
      onResize: pty.record,
    );
    terminal.resize(51, 20);
    terminal.resize(51, 20);
    terminal.resize(51, 20);
    await _waitSettled();
    expect(pty.calls.length, 1);
  });
}
