import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/ssh/interactive_deadline.dart';

void main() {
  group('InteractiveDeadline 只统计非交互时间', () {
    test('用户盯着对话框的时间不计入超时', () async {
      // 上限 300ms，但其中 500ms 花在"等用户点确认"上：不该判超时。
      final deadline = InteractiveDeadline(const Duration(milliseconds: 300));
      final work = Future<void>.delayed(const Duration(milliseconds: 120));

      final guarded = deadline.guard(work, pollInterval: const Duration(milliseconds: 20));
      deadline.pause();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      deadline.resume();

      // 上面 500ms 是暂停的，真正的非交互耗时只有 ~120ms。
      await expectLater(guarded, completes);
      expect(deadline.elapsed.inMilliseconds, lessThan(300));
      deadline.dispose();
    });

    test('没有暂停时按真实等待时间判超时', () async {
      final deadline = InteractiveDeadline(const Duration(milliseconds: 120));
      final work = Future<void>.delayed(const Duration(seconds: 2));

      await expectLater(
        deadline.guard(work, pollInterval: const Duration(milliseconds: 20)),
        throwsA(isA<TimeoutException>()),
      );
      deadline.dispose();
    });

    test('对话框内部再弹对话框（嵌套暂停）也能正确恢复', () async {
      final deadline = InteractiveDeadline(const Duration(milliseconds: 100));
      deadline.start();

      deadline.pause(); // 主机密钥对话框
      await Future<void>.delayed(const Duration(milliseconds: 150));
      deadline.pause(); // 里面又弹了密码框
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(deadline.isPaused, isTrue);

      deadline.resume();
      expect(deadline.isPaused, isTrue, reason: '还有一层没恢复');
      deadline.resume();
      expect(deadline.isPaused, isFalse);
      // 只恢复一次就提前跑起来是 bug，这里断言累计暂停时间确实被排除了。
      expect(deadline.elapsed.inMilliseconds, lessThan(100));
      deadline.dispose();
    });

    test('run 在异常时也会恢复计时', () async {
      final deadline = InteractiveDeadline(const Duration(seconds: 1));
      deadline.start();

      await expectLater(
        deadline.run<void>(() async => throw StateError('用户取消了对话框')),
        throwsA(isA<StateError>()),
      );
      expect(deadline.isPaused, isFalse, reason: '异常路径也必须恢复，否则闸门永久停摆');
      deadline.dispose();
    });

    test('guard 完成后不再有定时器空转', () async {
      final deadline = InteractiveDeadline(const Duration(seconds: 5));
      final value = await deadline.guard(
        Future<int>.value(7),
        pollInterval: const Duration(milliseconds: 10),
      );
      expect(value, 7);
      // 完成后再等一会儿，若定时器没被取消，这里不会有可观察的错误；
      // 通过 elapsed 停止增长来间接确认计时已随 guard 结束。
      final stopped = deadline.elapsed;
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(deadline.elapsed, stopped);
      deadline.dispose();
    });
  });
}
