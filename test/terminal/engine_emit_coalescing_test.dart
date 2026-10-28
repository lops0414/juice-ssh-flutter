import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_engine.dart';

/// 洪峰期补丁合并（用户实测的两个问题的共同根因）。
///
/// `tree` 这类命令的输出在 `terminal_session.dart` 里被切成 4096 字符的块，
/// 每块一条 `write` 命令。改造前引擎**每块发一条补丁**，UI isolate 要在
/// 成百上千条补丁之后才轮到输入事件和返回键 —— 表现就是"打字卡住 / 返回不弹框"。
/// 这里锁住两点：
/// 1. 连续写入被合并窗口压成少量补丁，且**最终内容一字不少**；
/// 2. 空闲后的单次输入立刻出补丁（正常打字的回显不能被合并窗口拖慢）。
void main() {
  test('连续写入被合并成少量补丁，且最终内容完整', () async {
    final engine = await TerminalEngine.start(cols: 80, rows: 24);
    final patches = <ScreenPatch>[];
    final subscription = engine.patches.listen(patches.add);

    // 等启动那一帧整屏补丁过去再开始计数。
    await Future<void>.delayed(const Duration(milliseconds: 100));
    patches.clear();

    for (var i = 0; i < 80; i++) {
      engine.write('x');
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));

    expect(
      patches.length,
      lessThan(40),
      reason: '80 次写入应被 8ms 合并窗口压成少量补丁',
    );
    expect(patches, isNotEmpty);
    expect(patches.last.dirtyRows.join('\n'), contains('x' * 80));

    // 空闲之后：单次写入必须立刻出补丁（交互回显零额外延迟）。
    patches.clear();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    engine.write('y');
    await Future<void>.delayed(const Duration(milliseconds: 40));

    expect(patches, isNotEmpty, reason: '空闲后的单次写入不应被合并窗口推迟');
    expect(patches.last.dirtyRows.join('\n'), contains('y'));

    await subscription.cancel();
    engine.dispose();
  });
}
