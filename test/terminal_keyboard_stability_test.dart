import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/keyboard_stability.dart';

void main() {
  test('键盘第一次弹出：跟随动画并记住终值', () async {
    final insets = StableKeyboardInsets(
      learnDelay: const Duration(milliseconds: 20),
    );
    expect(insets.resolve(0), 0);
    expect(insets.resolve(120), 120, reason: '首次没有缓存，只能跟随');
    expect(insets.resolve(300), 300);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(insets.cached, 300, reason: '动画停下后应该记住终值');
  });

  test('第二次弹出：第一帧就跳到终值，动画期间一帧都不变', () async {
    final insets = StableKeyboardInsets(
      learnDelay: const Duration(milliseconds: 20),
    );
    insets.resolve(300);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(insets.cached, 300);

    // 键盘动画的每一帧：喂进来的 viewInsets 在变，生效值必须恒定 = 终值。
    for (final raw in <double>[30, 90, 160, 240, 300]) {
      expect(insets.resolve(raw), 300, reason: 'raw=$raw 时可视区动了');
    }
    // 动画结束到达终值：幂等。
    expect(insets.resolve(300), 300);

    // 收起：开始变化的那一帧就还原到无键盘布局。
    expect(insets.resolve(0), 0);
    expect(insets.resolve(0), 0);

    // 再弹出：仍然第一帧到位。
    expect(insets.resolve(60), 300);
  });

  test('输入法 show 去重：一次用户动作只 show 一次', () {
    final guard = KeyboardShowGuard(suppress: const Duration(seconds: 5));
    expect(guard.allow(), isTrue);
    guard.markShown();
    expect(guard.allow(), isFalse, reason: '同一次动作里的第二次 show 必须被吞掉');
    expect(guard.allow(alreadyVisible: true), isFalse,
        reason: '键盘已经弹着时不该再 show');
    expect(guard.count, 1);
  });

  test('启动网格缓存：记住上一次稳定尺寸，连接时直接用（不等布局）', () {
    final cache = StartupGridCache();
    expect(cache.primed, isFalse);
    expect(<int>[cache.columns, cache.rows], <int>[80, 25]);

    cache.remember(51, 24);
    expect(cache.primed, isTrue);
    expect(<int>[cache.columns, cache.rows], <int>[51, 24]);

    cache.remember(3, 2); // 退化尺寸不记
    expect(<int>[cache.columns, cache.rows], <int>[51, 24]);
    expect(StartupGridCache.instance.primed, isFalse,
        reason: '单例只由会话层写入');
  });
}
