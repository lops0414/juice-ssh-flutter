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

const _connection = Connection(
  nickname: 'fixture',
  address: '127.0.0.1',
  port: 2222,
);
const _identities = <Identity>[
  Identity(nickname: 'fixture', username: 'juice', password: 'juice'),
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
  // 转发会挂原生通知，而通知走 MethodChannel —— 测试里要先有 binding，
  // 否则 `binaryMessenger` 断言直接失败。
  TestWidgetsFlutterBinding.ensureInitialized();

  test('后台 isolate 会话里的 -L 转发真的能把连接送过去', () async {
    if (!await _hasFixture()) {
      // ignore: avoid_print
      print('SKIP: 本机 2222 没有夹具（先跑 python tools/_sshd.py 2222 --burst 2000）');
      return;
    }

    const localPort = 18080;
    final forward = PortForward(
      id: 7,
      name: '到夹具的 22',
      mode: PortForwardMode.local,
      connectionId: 1,
      host: '127.0.0.1',
      localPort: localPort,
      remotePort: 2222,
    );

    final session = await IsolateSshSession.open(
      connection: _connection,
      identities: _identities,
      hostKeyStore: _MemoryHostKeyStore(),
      onHostKey: (_) async => HostKeyVerdict.accepted,
      onPassword: (_, _) async => 'juice',
      timeout: const Duration(seconds: 10),
      portForwards: <PortForward>[forward],
    );

    // 会话输出要一直消费掉，否则 worker 的发包队列会堆起来。
    var chars = 0;
    final subscription = session.output.listen((Uint8List chunk) {
      chars += chunk.length;
    });

    // 转发本身是"会话建立后由 worker 自动启动"的，这里等它挂上。
    final control = session.portForwardControl;
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!control.isActive(forward) && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(control.isActive(forward), isTrue, reason: '转发没有被 worker 起来');

    // 真的连过去：夹具的 sshd 会先吐自己的版本横幅。
    final banner = await _readBanner(localPort);
    // ignore: avoid_print
    print('-L 转发收到的横幅: ${banner.trim()}（同期会话输出 $chars 字符）');
    expect(banner, contains('SSH-2.0'));

    // 关掉之后应该连不上了。
    await control.toggle(forward);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(control.isActive(forward), isFalse);
    var refused = false;
    try {
      final socket = await Socket.connect(
        '127.0.0.1',
        localPort,
        timeout: const Duration(seconds: 2),
      );
      socket.destroy();
    } catch (_) {
      refused = true;
    }
    expect(refused, isTrue, reason: '转发已停，但端口仍然接受连接');

    await subscription.cancel();
    await session.close();
  }, timeout: const Timeout(Duration(minutes: 3)));
}

/// @brief 连到本机 [port] 读一段数据（夹具的 SSH 横幅）。
Future<String> _readBanner(int port) async {
  final socket = await Socket.connect(
    '127.0.0.1',
    port,
    timeout: const Duration(seconds: 5),
  );
  final buffer = BytesBuilder(copy: false);
  final completer = Completer<String>();
  late final StreamSubscription<Uint8List> subscription;
  subscription = socket.listen(
    (Uint8List data) {
      buffer.add(data);
      if (!completer.isCompleted) {
        completer.complete(String.fromCharCodes(buffer.takeBytes()));
      }
    },
    onError: (Object error) {
      if (!completer.isCompleted) completer.completeError(error);
    },
    onDone: () {
      if (!completer.isCompleted) {
        completer.complete(String.fromCharCodes(buffer.takeBytes()));
      }
    },
  );
  final banner = await completer.future.timeout(
    const Duration(seconds: 5),
    onTimeout: () => '',
  );
  await subscription.cancel();
  socket.destroy();
  return banner;
}