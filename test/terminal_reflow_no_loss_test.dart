import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/terminal_reflow.dart';
import 'package:xterm/xterm.dart';

/// 逐字符取内容：把所有非空行的有效内容首尾相接（折行只改变行边界，不改变
/// 这个字符序列）。用它做"一个字符都没少"的强断言。
String _units(Terminal terminal) {
  final buffer = terminal.buffer;
  final out = StringBuffer();
  for (var i = 0; i < buffer.lines.length; i++) {
    final line = buffer.lines[i];
    final length = line.getTrimmedLength(terminal.viewWidth);
    if (length > 0) {
      out.write(line.getText(0, length));
    }
  }
  return out.toString();
}

int _maxLineLength(Terminal terminal) {
  var max = 0;
  final buffer = terminal.buffer;
  for (var i = 0; i < buffer.lines.length; i++) {
    final length = buffer.lines[i].getTrimmedLength(terminal.viewWidth);
    if (length > max) max = length;
  }
  return max;
}

int _lastContentLine(Terminal terminal) {
  final buffer = terminal.buffer;
  for (var i = buffer.lines.length - 1; i >= 0; i--) {
    if (buffer.lines[i].getTrimmedLength(terminal.viewWidth) > 0) return i;
  }
  return -1;
}

/// 尺寸请求 + 立即生效（跳过防抖等待）。首次布局也走这条路径。
void _rotate(ReflowOnSettleTerminal terminal, int width, int height) {
  terminal.resize(width, height);
  terminal.flushPendingResize();
}

ReflowOnSettleTerminal _terminal({int maxLines = 1000}) =>
    ReflowOnSettleTerminal(maxLines: maxLines);

/// 记录远端 PTY 收到的 window-change。
class _PtyRecorder {
  final List<List<int>> calls = <List<int>>[];

  void record(int width, int height, int pixelWidth, int pixelHeight) {
    calls.add(<int>[width, height, pixelWidth, pixelHeight]);
  }
}

void main() {
  test('scrollback 写满后转屏：逐字符零丢失（旧实现会行序错乱/取到 null）', () {
    final terminal = _terminal(maxLines: 40);
    _rotate(terminal, 51, 24);
    // 每行 90 字符，51 列下折成两行；写 60 行足以让 40 行的缓冲绕过一圈。
    for (var i = 0; i < 60; i++) {
      terminal.write('row$i ${'y' * 86}\r\n');
    }
    terminal.write('prompt\$ ');
    final before = _units(terminal);
    expect(before.length, greaterThan(1000));
    // 缓冲确实绕过了一圈（这是触发 xterm replaceWith bug 的前提）。
    expect(terminal.buffer.lines.length, 40);

    _rotate(terminal, 106, 17);

    // 旧实现到这里 buffer.lines[i] 会取到 null（getText 抛
    // "Null check operator used on a null value"），内容被判为丢失。
    expect(() => terminal.buffer.getText(), returnsNormally);
    final after = _units(terminal);
    expect(after, before, reason: '转屏后内容必须逐字符一致');
    expect(_maxLineLength(terminal), greaterThan(51),
        reason: '内容要按新宽度重新折行（原来最长 51）');
  });

  test('scrollback 写满后来回转屏：逐字符零丢失', () {
    final terminal = _terminal(maxLines: 30);
    _rotate(terminal, 51, 20);
    for (var i = 0; i < 80; i++) {
      terminal.write('row$i ${'z' * 70}\r\n');
    }
    terminal.write('prompt\$ ');
    final before = _units(terminal);

    _rotate(terminal, 106, 17);
    expect(_units(terminal), before);
    _rotate(terminal, 51, 20);
    expect(_units(terminal), before);
    expect(() => terminal.buffer.getText(), returnsNormally);
  });

  test('转屏时远端正在输出：输出与历史都在', () {
    final terminal = _terminal();
    _rotate(terminal, 51, 20);
    for (var i = 0; i < 10; i++) {
      terminal.write('out$i ${'a' * 60}\r\n');
    }
    terminal.write('prompt\$ ');
    final before = _units(terminal);

    // 尺寸还在防抖等待中，远端继续吐字节（写进旧网格）。
    terminal.resize(106, 17);
    terminal.write('mid-1 ${'b' * 60}\r\n');
    terminal.flushPendingResize();
    final after = _units(terminal);
    expect(after.startsWith(before), isTrue, reason: '历史内容不能被动过');
    expect(after.contains('mid-1'), isTrue);
    expect(after.length, before.length + 'mid-1 ${'b' * 60}'.length);
  });

  test('高度收缩时内容在光标下方：不 pop 掉内容', () {
    final terminal = _terminal();
    _rotate(terminal, 51, 20);
    for (var i = 0; i < 16; i++) {
      terminal.write('line$i ${'c' * 30}\r\n');
    }
    // 光标移到顶部：此时光标下方全是内容行，旧实现的高度收缩分支会
    // lines.pop() 掉 12 行真实内容。
    terminal.write('\x1b[1;1H');
    final before = _units(terminal);

    _rotate(terminal, 106, 8);
    expect(_units(terminal), before);
    expect(() => terminal.buffer.getText(), returnsNormally);
  });

  test('重建后光标回到内容末尾，远端继续输出不覆盖历史', () {
    final terminal = _terminal();
    _rotate(terminal, 51, 20);
    for (var i = 0; i < 6; i++) {
      // 120 字符一行，51 列下折 3 行，转屏后合并。
      terminal.write('row$i ${'x' * 115}\r\n');
    }
    terminal.write('prompt\$ ');
    final before = _units(terminal);

    _rotate(terminal, 106, 17);
    expect(terminal.buffer.absoluteCursorY, _lastContentLine(terminal),
        reason: '光标必须落在最后一行内容上');
    expect(_units(terminal), before);

    // 远端接着输出：落在光标处（内容末尾），不碰历史。
    terminal.write('more');
    expect(_units(terminal), '${before}more');
  });

  test('多种宽度来回重建：内容始终逐字符一致', () {
    const widths = [20, 31, 51, 80, 106, 132];
    final terminal = _terminal(maxLines: 200);
    _rotate(terminal, 51, 20);
    for (var i = 0; i < 25; i++) {
      // 长度在 0..150 之间变化，兼顾"折行 / 不折行 / 正好到边"。
      terminal.write('L$i ${'p' * (i * 6 % 150)}\r\n');
    }
    terminal.write('prompt\$ ');
    final before = _units(terminal);
    for (final width in widths) {
      _rotate(terminal, width, 20);
      expect(_units(terminal), before, reason: '宽度 $width 下内容必须一致');
      expect(() => terminal.buffer.getText(), returnsNormally);
    }
    for (final width in widths.reversed) {
      _rotate(terminal, width, 20);
      expect(_units(terminal), before, reason: '宽度 $width 回程内容必须一致');
    }
  });

  test('真机那串 30 次中间尺寸：只有 1 次 resize + 1 个 window-change', () {
    final pty = _PtyRecorder();
    final terminal =
        ReflowOnSettleTerminal(onResize: pty.record, maxLines: 200);
    _rotate(terminal, 51, 53);
    for (var i = 0; i < 40; i++) {
      terminal.write('out$i ${'w' * 64}\r\n');
    }
    terminal.write('prompt\$ ');
    final before = _units(terminal);
    final resizeBefore = terminal.appliedResizeCount;
    final ptyBefore = pty.calls.length;
    expect(resizeBefore, 1);

    // 转屏动画期间：布局层连续请求约 30 个尺寸（含 106x1 这类退化值）。
    const sequence = <List<int>>[
      [51, 48],
      [51, 46],
      [51, 40],
      [51, 32],
      [51, 24],
      [51, 16],
      [51, 8],
      [51, 2],
      [51, 1],
      [106, 1],
      [106, 2],
      [106, 4],
      [106, 8],
      [106, 12],
      [106, 16],
      [106, 17],
      [51, 17],
      [51, 20],
      [51, 30],
      [51, 40],
      [51, 48],
      [51, 53],
      [51, 52],
      [51, 50],
      [106, 1],
      [106, 4],
      [106, 8],
      [106, 12],
      [106, 15],
      [106, 17],
    ];
    for (final size in sequence) {
      terminal.resize(size[0], size[1]);
      // 退化尺寸（高 < 5）直接忽略，不改变任何状态。
      if (size[1] < 5) continue;
      // 宽度不变（51）：软键盘式"网格立刻跟随盒子"，但**不结算**、不发 window-change；
      // 宽度变化（106）：转屏式"尺寸调整中"，网格一动不动。
      final widthChanged = size[0] != 51;
      // 宽度变化（转屏）必须进入"尺寸调整中"；宽度不变的中间尺寸**可以**仍处于
      // 同一个settle 窗口里（转屏常连带键盘高度变化，两者合并成 1 次结算），
      // 所以这里只断言"网格没被提前改、没结算、没发 window-change"。
      if (widthChanged) {
        expect(terminal.isResizing, isTrue,
            reason: '尺寸 ${size[0]}x${size[1]} 应进入尺寸调整中');
        expect(terminal.viewHeight, greaterThan(5));
      }
      expect(terminal.viewWidth, 51, reason: '网格宽度被提前改了');
      expect(_units(terminal), before, reason: '中间尺寸改动了缓冲区内容');
      expect(terminal.appliedResizeCount, resizeBefore,
          reason: '中间尺寸触发了一次 resize');
      expect(pty.calls.length, ptyBefore, reason: '中间尺寸发了一次 window-change');
    }

    // 尺寸调整完成：只做一次 resize，只发一个 window-change，只重排一次。
    terminal.flushPendingResize();
    expect(terminal.appliedResizeCount, resizeBefore + 1,
        reason: '一次转屏必须只发生 1 次 Terminal.resize');
    expect(pty.calls.length, ptyBefore + 1,
        reason: '一次转屏必须只给 PTY 发 1 个 window-change');
    expect(terminal.isResizing, isFalse);
    expect(terminal.viewWidth, 106);
    expect(terminal.viewHeight, 17);
    expect(pty.calls.last[0], 106);
    expect(pty.calls.last[1], 17);
    expect(_units(terminal), before, reason: '转屏后内容丢了字符');
    expect(_maxLineLength(terminal), greaterThan(51));
    expect(terminal.requestedResizeCount, greaterThan(20),
        reason: '30 次尺寸请求里 6 个退化尺寸被直接丢弃，其余都只记录不生效');
  });

  test('退化尺寸（106x1）与中间尺寸都不动缓冲区', () {
    final terminal = _terminal();
    _rotate(terminal, 51, 20);
    for (var i = 0; i < 8; i++) {
      terminal.write('row$i ${'d' * 40}\r\n');
    }
    final before = _units(terminal);
    final countBefore = terminal.appliedResizeCount;
    terminal.resize(106, 1);
    terminal.resize(51, 2);
    // 退化尺寸必须被**直接丢弃**：不结算、不改网格、不碰缓冲区。
    // 注意：`_rotate(51,20)` 是"只变高度"，网格已即时跟随、pending 只用于稍后补通知，
    // 所以这里先结算掉那次高度变化，再看退化尺寸有没有留下新的 pending。
    terminal.flushPendingResize();
    expect(terminal.hasPendingResize, isFalse, reason: '退化尺寸不应留下待结算的 resize');
    terminal.resize(106, 1);
    terminal.resize(51, 2);
    expect(terminal.hasPendingResize, isFalse, reason: '退化尺寸不应留下待结算的 resize');
    expect(_units(terminal), before);
    expect(terminal.appliedResizeCount, countBefore);
    expect(terminal.viewWidth, 51);
    expect(terminal.viewHeight, 20);
  });
}