import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

void main() {
  group('本地清屏（不再把控制序列发给远端）', () {
    /// 和 `TerminalSessionController.clearScreen()` 用的是同一串序列：
    /// RIS（完整复位）+ ED2（清屏）+ ED3（清回滚）+ CUP（光标归位）。
    const clearSequence = '\u001bc\u001b[2J\u001b[3J\u001b[H';

    test('清屏序列能清掉可见内容与回滚缓冲', () {
      final terminal = Terminal(maxLines: 1000);
      terminal.write('hello world\r\n');
      terminal.write('second line\r\n');
      // 制造足够的输出把内容顶进回滚缓冲。
      for (var i = 0; i < 60; i++) {
        terminal.write('scroll line $i\r\n');
      }

      final before = terminal.buffer.getText();
      expect(before.contains('hello world'), isTrue);
      expect(before.contains('scroll line'), isTrue);

      terminal.write(clearSequence);

      final after = terminal.buffer
          .getText()
          .replaceAll(RegExp(r'\s'), '');
      expect(after, isEmpty, reason: '清屏后不应残留可见内容或回滚内容');
    });

    test('清屏后新输出从首行开始', () {
      final terminal = Terminal(maxLines: 1000);
      terminal.write('old stuff\r\n');
      terminal.write(clearSequence);
      terminal.write('fresh');

      final text = terminal.buffer.getText();
      expect(text.contains('old stuff'), isFalse);
      expect(text.contains('fresh'), isTrue);
    });
  });
}
