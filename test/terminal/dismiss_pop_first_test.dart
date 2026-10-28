import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/terminal_dismiss.dart';

/// 「点『否』→ 主界面不立即返回」的回归护栏。
///
/// 真机上（刷屏时按返回 → 确认框 → 点「否」）对话框消失得很快，但主界面要等
/// `SessionHost.close()` 跑完才回来，用户原话「点击了'否'触发返回到主界面不是
/// 立即返回，阻塞」。根因是收尾顺序写反了：`await close(...)` 在 `pop()` 之前。
///
/// 这里锁住 [dismissThenCleanup] 的两条不变量：
/// 1. `pop` 在**同一个同步栈**里执行 —— 清理再慢也不能让页面多留一帧；
/// 2. 清理放到后台之后，成功 / 失败都只记一笔 trace，绝不冒到未捕获异常区。
void main() {
  test('「否」分支：pop 立即发生，清理未完成也不阻塞返回', () {
    final never = Completer<void>();
    var popped = false;
    var cleanupStarted = false;
    final trace = <String>[];

    dismissThenCleanup(
      pop: () => popped = true,
      cleanup: () {
        cleanupStarted = true;
        return never.future; // 模拟 SSH 断开迟迟不回来（刷屏时的真实情形）
      },
      trace: (String event, int micros) => trace.add(event),
    );

    expect(popped, isTrue, reason: 'pop 必须同步执行，不能等清理完成');
    expect(cleanupStarted, isTrue, reason: '清理仍然要真的启动，不能只是被丢掉');
    expect(trace, <String>['pop'], reason: '此刻清理还没完成，只应有 pop 一条');
    expect(trace, isNot(contains('cleanup_done')));
  });

  test('清理抛异常只记一笔，不把已经返回的界面拖成崩溃', () async {
    final trace = <String>[];
    var popped = false;

    dismissThenCleanup(
      pop: () => popped = true,
      cleanup: () async => throw StateError('ssh 断开失败'),
      trace: (String event, int micros) => trace.add(event),
    );
    await Future<void>.delayed(Duration.zero);

    expect(popped, isTrue);
    expect(trace, <String>['pop', 'cleanup_error'],
        reason: '异常必须被吃掉，只留一条 cleanup_error');
  });

  test('清理同步抛异常也不影响 pop，且不会漏到未捕获区', () {
    final trace = <String>[];
    var popped = false;

    dismissThenCleanup(
      pop: () => popped = true,
      cleanup: () => throw StateError('会话已经被别人关掉'),
      trace: (String event, int micros) => trace.add(event),
    );

    expect(popped, isTrue);
    expect(trace, <String>['pop', 'cleanup_error']);
  });

  test('清理正常完成时记 cleanup_done，且耗时是正的', () async {
    final trace = <String, int>{};
    var popped = false;

    dismissThenCleanup(
      pop: () => popped = true,
      cleanup: () async {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      },
      trace: (String event, int micros) => trace[event] = micros,
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(popped, isTrue);
    expect(trace.keys, containsAll(<String>['pop', 'cleanup_done']));
    expect(trace['cleanup_done'], greaterThan(0));
  });
}
