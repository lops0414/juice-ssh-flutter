import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/debug/input_diag.dart';

/// 埋点开关（`--dart-define=INPUT_DIAG`）关闭时**行为必须与改造前一致**：
/// 不建日志 isolate、不建心跳 isolate、不开文件、不攒任何日志行。
void main() {
  test('默认构建（未传 INPUT_DIAG）不启用埋点', () {
    expect(InputDiag.diag, isFalse);
    expect(InputDiag.enabled, isFalse);
  });

  test('关闭时 init 不建 isolate，各埋点入口都不攒行', () async {
    await InputDiag.init();
    expect(InputDiag.isolateStarted, isFalse, reason: '关闭时不许起日志 isolate');
    expect(InputDiag.port, isNull, reason: '没有端口，引擎也不会拿到心跳通路');
    expect(InputDiag.ready, isFalse);

    InputDiag.log('boot', <String, Object?>{'x': 1});
    InputDiag.inputIn('ime', 'tree');
    InputDiag.inputOut('ime', 'tree');
    InputDiag.inputDrop('composing', <String, Object?>{'len': 2});
    InputDiag.patchIn(
      seq: 1,
      emitMicros: 1,
      dirty: 2,
      full: false,
      cols: 80,
      rows: 24,
    );
    InputDiag.paintDone(seq: 1, dirty: 2, micros: 100, paints: 1, dup: false);
    InputDiag.back('enter');

    expect(InputDiag.sentLines, 0);
    expect(InputDiag.droppedLines, 0, reason: '关闭时连"丢弃"都不该计数');
    expect(InputDiag.path, isNull);
    expect(await InputDiag.engineLogPort(), isNull);
    await InputDiag.close();
    expect(InputDiag.isolateStarted, isFalse);
  });

  test('字符码列表能把具体按键写进日志', () {
    expect(InputDiag.codeList('t'), '116');
    expect(InputDiag.codeList('ree'), '114,101,101');
    expect(InputDiag.codeList('\x7f'), '127');
    expect(InputDiag.codeList(''), '-');
  });

  test('时间戳单调递增且带毫秒小数', () {
    final a = double.parse(InputDiag.stamp().substring(1));
    final b = double.parse(InputDiag.stamp().substring(1));
    expect(InputDiag.stamp(), startsWith('+'));
    expect(InputDiag.stamp(), contains('.'));
    expect(b, greaterThanOrEqualTo(a));
  });

  group('PaintDiagCounters：计数与 seq 关联', () {
    test('一帧只写一条，同帧的重复绘制被压掉但仍计入 paints', () {
      final counters = PaintDiagCounters();
      expect(
        counters.record(seq: 3, dirtyRows: 2, micros: 120, frame: 1000),
        isTrue,
      );
      expect(counters.paints, 1);
      expect(counters.logged, 1);
      expect(counters.lastSeq, 3);
      // 同一帧被画第二次（父级重绘 / 两个 repaint boundary）→ 不写日志。
      expect(
        counters.record(seq: 3, dirtyRows: 2, micros: 60, frame: 1000),
        isFalse,
      );
      expect(counters.paints, 2);
      expect(counters.logged, 1);
      expect(counters.suppressed, 1);
      expect(counters.duplicates, 0, reason: '同帧的重复不算 dup，只是被压掉');
      // 耗时/脏行数仍然跟着最近一次绘制走。
      expect(counters.lastMicros, 60);
    });

    test('同一 seq 在新的一帧又被画 → dup', () {
      final counters = PaintDiagCounters();
      counters.record(seq: 5, dirtyRows: 1, micros: 300, frame: 10);
      counters.record(seq: 5, dirtyRows: 1, micros: 200, frame: 26);
      expect(counters.logged, 2);
      expect(counters.duplicates, 1);
      expect(counters.lastDup, isTrue, reason: 'repaint=dup');
      // seq 前进 → 不再是 dup。
      counters.record(seq: 6, dirtyRows: 1, micros: 100, frame: 42);
      expect(counters.lastDup, isFalse);
      expect(counters.duplicates, 1);
      expect(counters.lastSeq, 6);
    });

    test('拿不到帧标识时每次绘制都算独立一帧', () {
      final counters = PaintDiagCounters();
      expect(counters.record(seq: 1, dirtyRows: 0, micros: 0), isTrue);
      expect(counters.record(seq: 1, dirtyRows: 0, micros: 0), isTrue);
      expect(counters.logged, 2);
      expect(counters.suppressed, 0);
      expect(counters.duplicates, 1);
    });

    test('脏行数 > 8 或绘制 > 8ms 才算 heavy', () {
      final counters = PaintDiagCounters();
      counters.record(seq: 1, dirtyRows: 8, micros: 8000, frame: 1);
      expect(counters.heavy, isFalse, reason: '等于阈值不算');
      counters.record(seq: 2, dirtyRows: 9, micros: 100, frame: 2);
      expect(counters.heavy, isTrue);
      counters.record(seq: 3, dirtyRows: 1, micros: 8001, frame: 3);
      expect(counters.heavy, isTrue);
    });

    test('reset 之后重新从 0 开始', () {
      final counters = PaintDiagCounters();
      counters.record(seq: 7, dirtyRows: 3, micros: 500, frame: 9);
      counters.reset();
      expect(counters.paints, 0);
      expect(counters.logged, 0);
      expect(counters.lastSeq, -1);
      expect(counters.duplicates, 0);
      expect(counters.lastDup, isFalse);
    });
  });
}