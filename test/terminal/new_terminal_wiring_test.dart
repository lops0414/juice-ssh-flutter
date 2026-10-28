import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_engine.dart';
import 'package:juice_ssh_flutter/terminal/terminal_session.dart';

/// @brief 假的引擎端点：只记录调用，并按测试需要推补丁 / 注入错误。
///
/// 真 `TerminalEngine` 的构造函数是私有的、只能靠 `Isolate.spawn` 起来，
/// 单测里既断言不到"输入有没有被写进引擎"，也控制不了补丁内容 —— 所以这里
/// 用 [TerminalEngineEndpoint] 的替身把三条语义固定下来：
/// 开关关闭不创建引擎 / 补丁能驱动 controller / 输入不进引擎。
class _FakeEndpoint implements TerminalEngineEndpoint {
  final StreamController<ScreenPatch> _patches =
      StreamController<ScreenPatch>.broadcast();

  /// @brief 会话事件流（替身默认不发任何事件）。
  final StreamController<EngineEvent> _events =
      StreamController<EngineEvent>.broadcast();

  /// @brief [wholeSessionText] 的返回值（测试可改）。
  String wholeSessionTextResult = '';

  /// @brief 收到的远端输出（按顺序）。
  final List<String> writes = <String>[];

  /// @brief 收到的 resize 请求。
  final List<(int, int)> resizes = <(int, int)>[];

  /// @brief 被销毁的次数。
  int disposals = 0;

  @override
  Stream<ScreenPatch> get patches => _patches.stream;

  @override
  Stream<EngineEvent> get events => _events.stream;

  @override
  Future<String> wholeSessionText() async => wholeSessionTextResult;

  @override
  void write(String data) => writes.add(data);

  @override
  void resize(int cols, int rows) => resizes.add((cols, rows));

  @override
  void scrollTo({required int fromLine, int count = 0}) {}

  @override
  void scrollToBottom() {}

  @override
  void dispose() {
    disposals++;
    unawaited(_patches.close());
    unawaited(_events.close());
  }

  /// @brief 推一份补丁（模拟引擎 isolate 的回包）。
  void push(ScreenPatch patch) => _patches.add(patch);

  /// @brief 让补丁流中断（模拟 isolate 挂掉）。
  void fail(Object error) => _patches.addError(error);
}

void main() {
  test('开关关闭时不创建引擎：启动器一次都不调，输入仍直发 SSH', () async {
    var started = 0;
    final sent = <String>[];
    final host = TerminalEngineHost(
      enabled: false,
      startEngine: (cols, rows) async {
        started++;
        return _FakeEndpoint();
      },
      sendToSession: sent.add,
    );

    expect(await host.start(cols: 80, rows: 25), isFalse);
    expect(started, 0, reason: '开关关闭时绝不能起 isolate');
    expect(host.active, isFalse);
    expect(host.screen, isNull, reason: '没有引擎就没有补丁驱动的屏幕');
    expect(host.writeRemote('远端输出'), isFalse, reason: '调用方应继续走旧 terminal');
    expect(host.writeCount, 0);

    host.sendInput('ls\r');
    expect(sent, <String>['ls\r'], reason: '输入仍然直发 SSH 会话');

    await host.dispose();
  });

  test('开关打开时：远端输出进引擎，补丁驱动 controller，输入不进引擎', () async {
    final endpoint = _FakeEndpoint();
    final sent = <String>[];
    final host = TerminalEngineHost(
      enabled: true,
      startEngine: (cols, rows) async => endpoint,
      sendToSession: sent.add,
    );

    expect(await host.start(cols: 40, rows: 10), isTrue);
    expect(host.active, isTrue);
    expect(host.screen, isNotNull);

    expect(host.writeRemote('hello remote\r\n'), isTrue);
    expect(endpoint.writes, <String>['hello remote\r\n'],
        reason: '远端回显必须进引擎');

    final screen = host.screen!;
    endpoint.push(
      const ScreenPatch(
        cols: 40,
        rows: 10,
        cursorX: 0,
        cursorY: 1,
        firstDirtyRow: 0,
        dirtyRows: <String>['hello remote', ''],
        full: true,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(screen.rows.first, 'hello remote', reason: '补丁要驱动屏幕 controller');

    // 输入只发 SSH，绝不进引擎 —— M3c 最容易搞反的一条。
    host.sendInput('echo hi\r');
    expect(sent, <String>['echo hi\r']);
    expect(endpoint.writes.length, 1, reason: '本地输入不能写进引擎');

    host.resize(50, 12);
    expect(endpoint.resizes, <(int, int)>[(50, 12)]);

    await host.dispose();
    expect(endpoint.disposals, 1);
  });

  test('引擎启动失败：异常不上抛，直接标记不可用并通知页面回退', () async {
    var unavailable = 0;
    final host = TerminalEngineHost(
      enabled: true,
      startEngine: (cols, rows) async => throw StateError('spawn failed'),
      sendToSession: (_) {},
      onUnavailable: () => unavailable++,
    );

    expect(await host.start(cols: 40, rows: 10), isFalse);
    expect(host.active, isFalse);
    expect(host.screen, isNull);
    expect(unavailable, 1, reason: '页面收不到通知就会卡在空白引擎画面上');

    await host.dispose();
  });

  test('补丁流中断：标记不可用、回收引擎，远端输出改走旧路径', () async {
    final endpoint = _FakeEndpoint();
    var unavailable = 0;
    final host = TerminalEngineHost(
      enabled: true,
      startEngine: (cols, rows) async => endpoint,
      sendToSession: (_) {},
      onUnavailable: () => unavailable++,
    );

    expect(await host.start(cols: 40, rows: 10), isTrue);
    endpoint.fail(StateError('isolate died'));
    await Future<void>.delayed(Duration.zero);

    expect(host.failed, isTrue);
    expect(host.active, isFalse);
    expect(host.screen, isNull);
    expect(unavailable, 1);
    expect(host.writeRemote('x'), isFalse, reason: '回退后调用方走旧 terminal');
    expect(endpoint.disposals, 1, reason: '挂掉的引擎要回收');

    await host.dispose();
  });
}
