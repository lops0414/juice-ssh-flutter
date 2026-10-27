// 旋转屏幕（行列数变化）时终端会不会"吞文本" —— 纯逻辑层的回归测试。
//
// 用户的报告：横屏再转回竖屏后，终端里"文本被吞了"（他输入 `pwd` 也看不到）。
// 旋转本身只是方向变化，理论上只该影响换行重排，不该丢字符。这个测试把
// "写入 → 变宽 → 变窄回来" 的完整序列跑一遍，逐项断言：
//
//   1. 变宽后内容还在（reflow 合并换行）
//   2. 变窄回来后内容还在（reflow 重新折行）
//   3. 尺寸退化成 0 时不会把缓冲区搞坏
//   4. 变窄后继续输入仍然正常回显

import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/terminal_metrics.dart';
import 'package:xterm/xterm.dart';

Terminal _terminal() => Terminal(
      maxLines: 1000,
      platform: TerminalTargetPlatform.android,
    );

void main() {
  test('竖屏写入 → 横屏 → 竖屏，文本不丢', () {
    final terminal = _terminal();
    terminal.resize(20, 5);
    terminal.write('abcdefghij0123456789\r\n');
    terminal.write('hello world\r\n');

    final before = terminal.buffer.getText();
    expect(before, contains('abcdefghij0123456789'));
    expect(before, contains('hello world'));

    // 横屏：更宽更矮
    terminal.resize(40, 3);
    expect(terminal.buffer.getText(), contains('hello world'));

    // 转回竖屏
    terminal.resize(20, 5);
    final after = terminal.buffer.getText();
    expect(after, contains('hello world'), reason: '旋转回来后 hello world 丢了');
    expect(after, contains('0123456789'), reason: '旋转回来后长行内容丢了');
  });

  test('尺寸为 0 的 resize 不能破坏缓冲区', () {
    final terminal = _terminal();
    terminal.resize(20, 5);
    terminal.write('keep me\r\n');
    terminal.resize(0, 0);
    terminal.resize(20, 5);
    expect(terminal.buffer.getText(), contains('keep me'));
  });

  test('视口偏移按光标行计算，而不是贴底', () {
    // 光标在缓冲区靠上位置（内容只有几行）：应该看到顶部，偏移 0
    expect(
      terminalScrollOffsetForCursor(
        cursorRow: 10,
        viewHeight: 45,
        cellHeight: 24,
        maxScrollExtent: 200,
      ),
      0,
    );
    // 光标在缓冲区底部：光标行正好落在视口最后一行
    expect(
      terminalScrollOffsetForCursor(
        cursorRow: 50,
        viewHeight: 45,
        cellHeight: 10,
        maxScrollExtent: 1000,
      ),
      60,
    );
    // 退化尺寸不应产生 NaN 或负偏移
    expect(
      terminalScrollOffsetForCursor(
        cursorRow: 5,
        viewHeight: 0,
        cellHeight: 0,
        maxScrollExtent: 100,
      ),
      0,
    );
  });

  test('旋转后继续输入仍然回显', () {
    final terminal = _terminal();
    terminal.resize(20, 5);
    terminal.write('first\r\n');
    terminal.resize(40, 3);
    terminal.resize(20, 5);
    // 模拟远端回显（本地不替远端 echo，这里直接写回去）
    terminal.write('pwd\r\n');
    expect(terminal.buffer.getText(), contains('pwd'));
  });
}
