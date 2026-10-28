import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/debug/input_diag.dart';

/// 埋点开关（`--dart-define=INPUT_DIAG`）关闭时**行为必须与改造前一致**：
/// 不建日志文件、不起定时器、不攒任何日志行。这里锁住这条契约。
void main() {
  test('默认构建（未传 INPUT_DIAG）不启用埋点', () {
    expect(InputDiag.diag, isFalse);
    expect(InputDiag.enabled, isFalse);
  });

  test('关闭时 init 是空操作，各埋点入口都不攒行', () async {
    await InputDiag.init();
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
    InputDiag.patchFrame(1, 80, 24);
    InputDiag.back('enter');

    expect(InputDiag.pendingLines, 0);
    expect(InputDiag.droppedLines, 0);
    expect(InputDiag.path, isNull);
    expect(InputDiag.ready, isFalse);
    await InputDiag.close();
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
}
