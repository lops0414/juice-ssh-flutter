import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_engine.dart';

/// 回归：**补丁必须携带"发出那一刻"的缓冲区内容**，不是上一拍的旧画面。
///
/// 真机症状（zsh 里敲 `ls`）：
/// * 敲 `l` → 红色 `l`（正确，zsh 把无效命令标红）；
/// * 敲 `s` → **画面不更新**（仍只有红色 `l`），回车却能执行 `ls`；
/// * 再敲一个 `s` → 这时才出现红色 `lss`（上一拍的字符这会儿才画出来）；
/// * 退格删掉最后一个 `s` → 变成绿色 `ls`。
///
/// 症状 = 补丁晚一拍 + 带旧内容（旧颜色）。这里锁两件事：
/// 1. 同一合并窗口内的连续两次写入，窗口结束时发出的补丁必须是**最新缓冲区**，
///    逐 cell（含颜色/属性）比对；
/// 2. **文本没变、只有颜色变了**也必须发补丁 —— xterm 的脏行判断如果只看
///    `getText()`，zsh 把同一行从红重画成绿时就一条补丁都发不出去，UI 永远
///    停在旧颜色上。
const int kCols = 80;
const int kRows = 24;

Future<void> settle([int ms = 100]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

/// 补丁 → {绝对行号: cell 数据}（`Int32List`，`cols*4` 个 int）。
Map<int, Int32List> cellsByRow(ScreenPatch patch) {
  final out = <int, Int32List>{};
  final cells = patch.dirtyCells;
  if (cells == null) return out;
  for (var i = 0; i < cells.length; i++) {
    out[patch.firstDirtyRow + i] = cells[i];
  }
  return out;
}

String dump(ScreenPatch p) =>
    'seq=${p.seq} full=${p.full} first=${p.firstDirtyRow} '
    'dirty=${p.dirtyRows.length} text=${p.dirtyRows.join('|')}';

String dumpCells(Int32List? row) =>
    row == null ? 'null' : '[${row.join(',')}]';

/// 取权威内容：同尺寸 `resize` 会让引擎 `emit(full: true)`，那一帧是重新从
/// 缓冲区读出来的整屏，可以当作"最新缓冲区内容"的基准。
Future<Map<int, Int32List>> authoritative(
  TerminalEngine engine,
  List<ScreenPatch> patches,
) async {
  patches.clear();
  engine.resize(kCols, kRows);
  await settle();
  final full = patches.lastWhere((p) => p.full);
  return cellsByRow(full);
}

void main() {
  test('同一合并窗口内连续两次写入：发出的补丁必须是最新缓冲区（逐 cell 含颜色）', () async {
    final engine = await TerminalEngine.start(cols: kCols, rows: kRows);
    final patches = <ScreenPatch>[];
    final subscription = engine.patches.listen(patches.add);
    await settle(150);
    patches.clear();

    // 第一次：距上次补丁很久 → 立刻 emit（= 敲 `l` 那一拍）。
    engine.write('\x1b[31ml');
    // 第二次：紧跟其后，落在同一个 8ms 合并窗口里（= 马上敲 `s`，zsh 把同一
    // 行重画成绿色的 `ls`）。
    engine.write('\r\x1b[32mls');
    await settle(120);

    expect(patches, isNotEmpty, reason: '合并窗口结束必须发出补丁');
    final last = patches.last;
    final sent = cellsByRow(last);
    final truth = await authoritative(engine, patches);

    for (final row in sent.keys) {
      expect(
        sent[row],
        truth[row],
        reason:
            '第 $row 行发出去的 cell 不是最新缓冲区内容（旧画面/旧颜色）\n'
            '发送: ${dumpCells(sent[row])}\n'
            '当前: ${dumpCells(truth[row])}\n'
            '补丁: ${dump(last)}',
      );
    }
    expect(last.dirtyRows.join('\n'), contains('ls'), reason: dump(last));

    await subscription.cancel();
    engine.dispose();
  });

  test('文本没变、只有颜色变了，也必须发出补丁', () async {
    final engine = await TerminalEngine.start(cols: kCols, rows: kRows);
    final patches = <ScreenPatch>[];
    final subscription = engine.patches.listen(patches.add);
    await settle(150);
    patches.clear();

    // 先画成红色 `ls`（= 敲完 ls 那一刻，zsh 还没确认它是有效命令）。
    engine.write('\x1b[31mls');
    await settle();
    expect(patches, isNotEmpty, reason: '第一次写入必须发补丁');

    // 再原地重画成绿色 `ls`：文本一个字节都没变，只有 SGR 颜色变了。
    // 这正是 zsh-syntax-highlighting 把 `ls` 从红改判成绿时发生的事。
    patches.clear();
    engine.write('\r\x1b[32mls');
    await settle();

    expect(
      patches,
      isNotEmpty,
      reason: '文本没变但颜色变了：一条补丁都没发 → 画面永远停在旧颜色',
    );
    final last = patches.last;
    expect(
      last.dirtyRows.join('\n'),
      contains('ls'),
      reason: '补丁应包含发生颜色变化的行：${dump(last)}',
    );

    await subscription.cancel();
    engine.dispose();
  });

  test('方向键移动光标（内容一个 cell 都没变）也必须发出补丁', () async {
    final engine = await TerminalEngine.start(cols: kCols, rows: kRows);
    final patches = <ScreenPatch>[];
    final subscription = engine.patches.listen(patches.add);
    await settle(150);
    patches.clear();

    engine.write('ab');
    await settle();
    expect(patches, isNotEmpty, reason: '第一次写入必须发补丁');
    final before = patches.last;
    expect(before.cursorX, 2, reason: '写两个字符后光标应在第 2 列');

    // 左方向键：只移动光标，缓冲区文本与 cell 全都没变。
    patches.clear();
    engine.write('\x1b[D');
    await settle();

    expect(
      patches,
      isNotEmpty,
      reason: '光标变了但内容没变：一条补丁都没发 → 屏幕上的光标永远不动',
    );
    expect(patches.last.cursorX, 1, reason: '补丁应带上新光标列');

    await subscription.cancel();
    engine.dispose();
  });

  test('正常打字节奏（每次间隔 >30ms）：每一拍都必须是最新内容', () async {
    final engine = await TerminalEngine.start(cols: kCols, rows: kRows);
    final patches = <ScreenPatch>[];
    final subscription = engine.patches.listen(patches.add);
    await settle(150);
    patches.clear();

    // 模拟 zsh 在每次按键后整行重画（回车到行首 + 改色 + 重写整行）。
    const steps = <String>['l', 'ls', 'lss'];
    for (final text in steps) {
      engine.write('\r\x1b[31m$text');
      await settle(60);
      expect(patches, isNotEmpty, reason: '输入 "$text" 后应有补丁');
      final last = patches.last;
      expect(
        last.dirtyRows.join('\n'),
        contains(text),
        reason: '输入 "$text" 后画面应立刻是最新内容，实际：${dump(last)}',
      );
      patches.clear();
    }

    await subscription.cancel();
    engine.dispose();
  });
}