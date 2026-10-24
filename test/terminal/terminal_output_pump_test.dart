import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/terminal_output_pump.dart';

/// @brief 可手动驱动的调度器：把"下一帧"变成测试里显式的一次 tick。
class _ManualScheduler {
  /// @brief 已挂起、尚未执行的排空回调。
  final List<void Function()> _pending = <void Function()>[];

  /// @brief 累计被调度了多少次（用来断言"空闲后不再空转"）。
  int scheduleCount = 0;

  /// @brief 交给 `TerminalOutputPump` 的调度函数。
  void schedule(void Function() flush) {
    scheduleCount++;
    _pending.add(flush);
  }

  /// @brief 跑一帧：执行当前挂起的全部排空回调。
  void tick() {
    final due = List<void Function()>.of(_pending);
    _pending.clear();
    for (final flush in due) {
      flush();
    }
  }

  /// @brief 一直跑到泵空闲为止（最多 10 万帧，防死循环）。
  void drainAll() {
    var guard = 0;
    while (_pending.isNotEmpty) {
      tick();
      if (++guard > 100000) {
        fail('排空没有收敛，疑似死循环');
      }
    }
  }
}

/// @brief 记录泵写出去的内容与次数。
class _Recorder {
  final StringBuffer text = StringBuffer();
  int writes = 0;
  int notifies = 0;
  int maxWrite = 0;

  void onWrite(String chunk) {
    writes++;
    if (chunk.length > maxWrite) maxWrite = chunk.length;
    text.write(chunk);
  }

  void onChanged() => notifies++;
}

void main() {
  group('TerminalOutputPump 按帧合并', () {
    test('同一帧内的多块只写一次、只通知一次', () {
      final scheduler = _ManualScheduler();
      final rec = _Recorder();
      final pump = TerminalOutputPump(
        onWrite: rec.onWrite,
        onChanged: rec.onChanged,
        scheduler: scheduler.schedule,
      );

      pump.add('aaa');
      pump.add('bbb');
      pump.add('ccc');

      // 还没到下一帧：一个字节都不该写出去。
      expect(rec.writes, 0);
      expect(pump.pendingLength, 9);
      expect(scheduler.scheduleCount, 1, reason: '同一帧内只挂一次排空');

      scheduler.tick();

      expect(rec.writes, 1);
      expect(rec.notifies, 1);
      expect(rec.text.toString(), 'aaabbbccc');
      expect(pump.isIdle, isTrue);
    });

    test('大量小块合并不丢数据、顺序不变', () {
      final scheduler = _ManualScheduler();
      final rec = _Recorder();
      final pump = TerminalOutputPump(
        onWrite: rec.onWrite,
        onChanged: rec.onChanged,
        scheduler: scheduler.schedule,
      );

      final expected = StringBuffer();
      for (var i = 0; i < 2000; i++) {
        final chunk = 'line-$i\r\n';
        expected.write(chunk);
        pump.add(chunk);
      }
      scheduler.drainAll();

      expect(rec.text.toString(), expected.toString());
      expect(rec.writes, rec.notifies);
      // 关键收益：2000 块最多只产生一帧次数的写入。
      expect(rec.writes, lessThanOrEqualTo(2));
    });

    test('单帧写入有上限，剩余留到下一帧', () {
      final scheduler = _ManualScheduler();
      final rec = _Recorder();
      final pump = TerminalOutputPump(
        onWrite: rec.onWrite,
        onChanged: rec.onChanged,
        maxBytesPerFlush: 4,
        scheduler: scheduler.schedule,
      );

      pump.add('abcdefghij');
      scheduler.tick();

      expect(rec.writes, 1);
      expect(rec.text.toString(), 'abcd');
      expect(pump.pendingLength, 6);

      scheduler.drainAll();
      expect(rec.text.toString(), 'abcdefghij');
      expect(rec.maxWrite, lessThanOrEqualTo(4));
    });

    test('不把代理对（emoji）切成两半', () {
      final scheduler = _ManualScheduler();
      final rec = _Recorder();
      final pump = TerminalOutputPump(
        onWrite: rec.onWrite,
        onChanged: rec.onChanged,
        maxBytesPerFlush: 3, // 偶数长度 2 的字符，3 会落在第二个字符的中间
        scheduler: scheduler.schedule,
      );

      pump.add('😀😀');
      scheduler.drainAll();

      expect(rec.text.toString(), '😀😀');
      // 每次写出的都必须是完整的字符，不能出现孤立代理。
      for (final rune in rec.text.toString().runes) {
        expect(rune, 0x1F600);
      }
    });

    test('排空后不再空转调度', () {
      final scheduler = _ManualScheduler();
      final rec = _Recorder();
      final pump = TerminalOutputPump(
        onWrite: rec.onWrite,
        onChanged: rec.onChanged,
        scheduler: scheduler.schedule,
      );

      pump.add('x');
      scheduler.drainAll();
      final afterIdle = scheduler.scheduleCount;
      scheduler.drainAll();
      expect(scheduler.scheduleCount, afterIdle);
      expect(pump.isIdle, isTrue);
    });

    test('flushNow 同步写完积压', () {
      final scheduler = _ManualScheduler();
      final rec = _Recorder();
      final pump = TerminalOutputPump(
        onWrite: rec.onWrite,
        onChanged: rec.onChanged,
        scheduler: scheduler.schedule,
      );

      pump.add('tail-bytes');
      pump.flushNow();

      expect(rec.text.toString(), 'tail-bytes');
      expect(pump.isIdle, isTrue);
    });

    test('空块被忽略，不会触发多余调度', () {
      final scheduler = _ManualScheduler();
      final rec = _Recorder();
      final pump = TerminalOutputPump(
        onWrite: rec.onWrite,
        onChanged: rec.onChanged,
        scheduler: scheduler.schedule,
      );

      pump.add('');
      expect(scheduler.scheduleCount, 0);
      expect(rec.writes, 0);
    });
  });
}
