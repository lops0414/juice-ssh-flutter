import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/terminal_dismiss.dart';

/// 「点『否』→ 主界面不立即返回」的回归护栏（老终端路径）。
///
/// 老路径 `TerminalPage._handleBackPressed` 原来的收尾顺序是
/// `await SessionHost.instance.close(id)` 之后才 `Navigator.pop()`。
/// 真机上（`tree` 洪流中按返回 → 确认框 → 点「否」）对话框消失得很快，但主界面
/// 要等 `close()` 跑完才回来，用户原话「点击了『否』触发返回到主界面不是立即返回，
/// 阻塞」。
///
/// 这里锁住 [dismissThenCleanup] 的三条不变量：
/// 1. `pop` 在**同一个同步栈**里执行 —— 清理再慢也不能让页面多留一帧
///    （清理的 Future 永远不完成时，pop 也必须已经发生）；
/// 2. 清理放到后台之后，成功 / 失败都只记一笔 trace，绝不冒到未捕获异常区；
/// 3. 清理**同步**抛异常也不能影响已发生的 pop。
void main() {
  test('「否」分支：清理永不完成，pop 也已经发生', () {
    final never = Completer<void>();
    var popped = false;
    var cleanupStarted = false;
    final trace = <String>[];

    dismissThenCleanup(
      pop: () => popped = true,
      cleanup: () {
        cleanupStarted = true;
        // 模拟刷屏时 SSH 断开迟迟不回来（真机上的真实情形）。
        return never.future;
      },
      trace: (String event, int micros) => trace.add(event),
    );

    expect(popped, isTrue, reason: 'pop 必须同步执行，不能等清理完成');
    expect(cleanupStarted, isTrue, reason: '清理仍然要真的启动，不能只是被丢掉');
    expect(trace, <String>['pop'], reason: '此刻清理还没完成，只应有 pop 一条');
    expect(trace, isNot(contains('cleanup_done')));

    // 让清理在很久之后才完成 / 干脆永远不完成：pop 已经发生，不需要再发生一次。
    expect(popped, isTrue);
  });

  test('清理异步抛错只记一笔，不把已经返回的界面拖成崩溃', () async {
    final trace = <String>[];
    var popped = false;

    dismissThenCleanup(
      pop: () => popped = true,
      cleanup: () async => throw StateError('ssh 断开失败'),
      trace: (String event, int micros) => trace.add(event),
    );
    // 若有未捕获异常，flutter_test 会把它算成这个测试的失败。
    await Future<void>.delayed(Duration.zero);

    expect(popped, isTrue);
    expect(
      trace,
      <String>['pop', 'cleanup_error'],
      reason: '异常必须被吃掉，只留一条 cleanup_error',
    );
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
    expect(trace.keys, <String>['pop'], reason: 'pop 阶段清理还没跑完');
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(popped, isTrue);
    expect(trace.keys, containsAll(<String>['pop', 'cleanup_done']));
    expect(trace['cleanup_done'], greaterThan(0));
  });

  test('pop 与 cleanup 都在同一个同步栈里起步（不经过 microtask 排队）', () {
    final order = <String>[];
    dismissThenCleanup(
      pop: () => order.add('pop'),
      cleanup: () {
        order.add('cleanup-start');
        return Future<void>.value();
      },
    );
    // 调用返回时两件事都已经开始 —— 中间没有被任何 await 拆开。
    expect(order, <String>['pop', 'cleanup-start']);
  });
}