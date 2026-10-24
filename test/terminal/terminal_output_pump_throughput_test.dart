import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/terminal_output_pump.dart';

/// @brief 构造和 `tools/_sshd.py --burst N` 同形状的 tree 风格载荷。
///
/// 每行 55 个 UTF-16 单元（含制表符画线），和夹具一致，便于两边数字对齐。
String buildTreeLikePayload(int lines) {
  final buffer = StringBuffer();
  for (var i = 0; i < lines; i++) {
    final index = i.toString().padLeft(6, '0');
    buffer.write('\u2502   \u251c\u2500\u2500 burst-$index-');
    buffer.write('x' * 24);
    buffer.write('.txt\r\n');
  }
  return buffer.toString();
}

void main() {
  test('20 万行输入：旧的"每块写一次" vs 新的"按帧合并 + 限量排空"', () {
    const lines = 200000;
    const chunkSize = 32768; // dartssh2 → UTF-8 解码器给出的典型块大小
    final text = buildTreeLikePayload(lines);

    // ---------- 基线（修复前的行为）----------
    var baseWrites = 0;
    var baseMaxWrite = 0;
    var baseWritten = 0;
    for (var i = 0; i < text.length; i += chunkSize) {
      final end = math.min(i + chunkSize, text.length);
      final chunk = text.substring(i, end);
      // 旧实现在每个块里都做一次 terminal.write + outputTick++，
      // 也就是每个块都会唤醒一次界面。
      baseWrites++;
      baseWritten += chunk.length;
      baseMaxWrite = math.max(baseMaxWrite, chunk.length);
    }

    // ---------- 新泵（按帧合并，单帧上限 64 KiB）----------
    final pending = <void Function()>[];
    var flushWrites = 0;
    var flushMaxWrite = 0;
    final received = StringBuffer();
    final pump = TerminalOutputPump(
      onWrite: (chunk) {
        flushWrites++;
        flushMaxWrite = math.max(flushMaxWrite, chunk.length);
        received.write(chunk);
      },
      onChanged: () {},
      scheduler: pending.add,
    );

    // 模拟真实节奏：一帧 16ms 之内 SSH 流会送来若干块（窗口放开时是成串到达的）。
    // 这里按"每帧 8 块"建模；基线是每块都写 + 每块都唤醒，新泵是每帧只写一次。
    const chunksPerFrame = 8;
    var frameTicks = 0;
    var chunksInFrame = 0;
    for (var i = 0; i < text.length; i += chunkSize) {
      final end = math.min(i + chunkSize, text.length);
      pump.add(text.substring(i, end));
      chunksInFrame++;
      if (chunksInFrame >= chunksPerFrame) {
        chunksInFrame = 0;
        final due = List<void Function()>.of(pending);
        pending.clear();
        for (final flush in due) {
          flush();
        }
        frameTicks++;
      }
    }
    // 排空余量
    while (pending.isNotEmpty) {
      final due = List<void Function()>.of(pending);
      pending.clear();
      for (final flush in due) {
        flush();
      }
      frameTicks++;
    }

    // 数据完整性：一个字符都不能少，顺序不变。
    expect(received.length, text.length);
    expect(received.toString(), text);

    // 关键差异：界面唤醒次数从"每块一次"降到"每帧一次"。
    expect(flushWrites, lessThan(baseWrites ~/ 4));
    // 且任何一次写入都有上界，主线程不会被一次性堵死。
    expect(flushMaxWrite, lessThanOrEqualTo(256 * 1024));
    expect(baseMaxWrite, greaterThan(0));
    expect(baseWritten, text.length);

    // 打印对照数字，便于在 CI 日志里留下证据。
    // ignore: avoid_print
    print(
      '载荷 ${text.length} 字符 / $lines 行\n'
      '  修复前：$baseWrites 次写入（= $baseWrites 次界面唤醒），'
      '单次最大 $baseMaxWrite 字符\n'
      '  修复后：$flushWrites 次写入（$frameTicks 帧），'
      '单次最大 $flushMaxWrite 字符，数据完整',
    );
  });
}
