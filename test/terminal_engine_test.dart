import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_engine.dart';
import 'package:xterm/xterm.dart';

/// @brief 用收到的补丁拼出当前可见屏幕。
List<String> assemble(int rows, List<ScreenPatch> patches) {
  final screen = List<String>.filled(rows, '');
  for (final patch in patches) {
    for (var i = 0; i < patch.dirtyRows.length; i++) {
      final row = patch.firstDirtyRow + i;
      if (row >= 0 && row < rows) screen[row] = patch.dirtyRows[i];
    }
  }
  return screen;
}

/// @brief 参考实现：同样的输入直接喂给本地 Terminal。
List<String> reference(String script, int cols, int rows) {
  final terminal = Terminal(maxLines: 5000, reflowEnabled: false);
  terminal.resize(cols, rows);
  terminal.write(script);
  final out = <String>[];
  final lines = terminal.buffer.lines;
  final start = (lines.length - rows).clamp(0, lines.length);
  for (var i = start; i < start + rows && i < lines.length; i++) {
    out.add(lines[i].getText());
  }
  while (out.length < rows) {
    out.add('');
  }
  return out;
}

void main() {
  const cols = 40;
  const rows = 10;

  test('engine isolate 解析结果与本地 Terminal 一致（含颜色/光标移动/擦除）', () async {
    final engine = await TerminalEngine.start(cols: cols, rows: rows);
    final patches = <ScreenPatch>[];
    final done = Completer<void>();
    final sub = engine.patches.listen((patch) {
      patches.add(patch);
      if (!done.isCompleted && patch.dirtyRows.join('\n').contains('done')) {
        done.complete();
      }
    });

    const script =
        'plain text\r\n'
        '\x1b[31mred\x1b[0m and \x1b[1;32mbold green\x1b[0m\r\n'
        'line3\r\n'
        '\x1b[2J\x1b[H' // 清屏 + 光标回原点
        'after clear\r\n'
        '\x1b[4;10Hpositioned\r\n'
        'last line\r\n'
        'done\r\n';
    engine.write(script);

    await done.future.timeout(const Duration(seconds: 5));
    await sub.cancel();

    expect(assemble(rows, patches), reference(script, cols, rows));
    engine.dispose();
  });

  test('resize 会发整屏补丁，且退化尺寸被忽略', () async {
    final engine = await TerminalEngine.start(cols: cols, rows: rows);
    final patches = <ScreenPatch>[];
    final sub = engine.patches.listen(patches.add);

    engine.write('alpha\r\nbeta\r\n');
    await Future<void>.delayed(const Duration(milliseconds: 120));

    engine.resize(60, 20);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(patches.any((p) => p.full && p.cols == 60 && p.rows == 20), isTrue,
        reason: '正常尺寸应产生整屏补丁');

    final before = patches.length;
    engine.resize(60, 1); // 退化尺寸，必须被引擎丢掉
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(patches.length, before, reason: '退化尺寸不应产生补丁');

    await sub.cancel();
    engine.dispose();
  });
}
