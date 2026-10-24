import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/data/models.dart';
import 'package:juice_ssh_flutter/ssh/isolated_ssh_session.dart';
import 'package:juice_ssh_flutter/ssh/ssh_service.dart';

/// @brief 内存版已知主机存储。
class _MemoryHostKeyStore implements HostKeyStore {
  KnownHost? stored;

  @override
  Future<KnownHost?> find(String hostname) async => stored;

  @override
  Future<void> remember(KnownHost host) async => stored = host;
}

/// @brief 20ms 一次的心跳采样器，用来测「主 isolate 最长卡了多久」。
///
/// 真机 ANR 的直接原因就是这段间隔：心跳停了十几秒，系统就不再把输入事件
/// 派发给应用。
class _Heartbeat {
  final Stopwatch _clock = Stopwatch()..start();
  Timer? _timer;
  int _last = 0;
  int ticks = 0;
  int maxGapMs = 0;

  void start() {
    _last = _clock.elapsedMilliseconds;
    _timer = Timer.periodic(const Duration(milliseconds: 20), (_) {
      final now = _clock.elapsedMilliseconds;
      final gap = now - _last;
      _last = now;
      ticks++;
      if (gap > maxGapMs) maxGapMs = gap;
    });
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }
}

/// @brief 把会话输出收完并统计字符数（不写终端，纯链路）。
Future<int> _drain(SshSession session) async {
  var chars = 0;
  var tail = '';
  final done = Completer<void>();
  final subscription = session.output.listen(
    (Uint8List chunk) {
      chars += chunk.length;
      tail += String.fromCharCodes(chunk);
      if (tail.length > 512) tail = tail.substring(tail.length - 512);
      if (tail.contains('##BURST-DONE##') && !done.isCompleted) done.complete();
    },
    onError: (Object error, StackTrace stack) {
      if (!done.isCompleted) done.completeError(error, stack);
    },
    onDone: () {
      if (!done.isCompleted) done.complete();
    },
  );
  await done.future.timeout(const Duration(seconds: 180));
  await subscription.cancel();
  return chars;
}

const _connection = Connection(
  nickname: 'burst',
  address: '127.0.0.1',
  port: 2222,
);
const _identities = <Identity>[
  Identity(nickname: 'burst', username: 'juice', password: 'juice'),
];

/// @brief 本机 2222 上有没有夹具。
Future<bool> _hasFixture() async {
  try {
    final socket = await Socket.connect(
      '127.0.0.1',
      2222,
      timeout: const Duration(seconds: 1),
    );
    socket.destroy();
    return true;
  } catch (_) {
    return false;
  }
}

void main() {
  test('后台 isolate 会话：灌 20 万行期间主 isolate 心跳不中断', () async {
    if (!await _hasFixture()) {
      // ignore: avoid_print
      print('SKIP: 本机 2222 没有夹具（先跑 python tools/_sshd.py 2222 --burst 200000）');
      return;
    }

    final heartbeat = _Heartbeat()..start();
    final session = await IsolateSshSession.open(
      connection: _connection,
      identities: _identities,
      hostKeyStore: _MemoryHostKeyStore(),
      onHostKey: (_) async => HostKeyVerdict.accepted,
      onPassword: (_, _) async => 'juice',
      timeout: const Duration(seconds: 10),
    );
    final connectedGap = heartbeat.maxGapMs;
    final chars = await _drain(session);
    heartbeat.stop();
    await session.close();

    // ignore: avoid_print
    print('后台 isolate：收 $chars 字符；建连期间最长卡 ${connectedGap}ms，'
        '整个灌数据期间最长卡 ${heartbeat.maxGapMs}ms（心跳 ${heartbeat.ticks} 次）');

    expect(chars, greaterThan(9000000));
    // 关键指标：加解密在 worker 上，主 isolate 只搬数据，不能再出现秒级停顿。
    expect(
      heartbeat.maxGapMs,
      lessThan(800),
      reason: '主 isolate 被卡了 ${heartbeat.maxGapMs}ms —— 加解密没有真正离开 UI 线程',
    );
  }, timeout: const Timeout(Duration(minutes: 4)));

  test('对照：进程内会话会把主 isolate 卡住数秒', () async {
    if (!await _hasFixture()) {
      // ignore: avoid_print
      print('SKIP: 本机 2222 没有夹具');
      return;
    }

    final heartbeat = _Heartbeat()..start();
    final session = await SshConnector.connect(
      connection: _connection,
      identities: _identities,
      hostKeyStore: _MemoryHostKeyStore(),
      onHostKey: (_) async => HostKeyVerdict.accepted,
      onPassword: (_, _) async => 'juice',
      timeout: const Duration(seconds: 10),
    );
    final chars = await _drain(session);
    heartbeat.stop();
    await session.close();

    // ignore: avoid_print
    print('进程内：收 $chars 字符；整个灌数据期间最长卡 ${heartbeat.maxGapMs}ms'
        '（心跳 ${heartbeat.ticks} 次）');

    expect(chars, greaterThan(9000000));
    // 这就是真机 ANR 的机理：加解密占住主 isolate，心跳停摆。
    expect(heartbeat.maxGapMs, greaterThan(500));
  }, timeout: const Timeout(Duration(minutes: 4)));
}
