import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/data/models.dart';
import 'package:juice_ssh_flutter/ssh/ssh_service.dart';

/// @brief 内存版已知主机存储（测试用，完全不碰数据库）。
class _MemoryHostKeyStore implements HostKeyStore {
  /// @brief 记住的那条记录。
  KnownHost? stored;

  @override
  Future<KnownHost?> find(String hostname) async => stored;

  @override
  Future<void> remember(KnownHost host) async => stored = host;
}

/// @brief 本机 2222 上有没有 SSH 夹具。
Future<bool> _fixtureReachable() async {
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
  group('连接超时只统计非交互时间', () {
    test('对照：把"等用户"算进 timeout 的旧写法必然超时', () async {
      // 旧实现就是 `client.authenticated.timeout(30s)`，而握手里有等对话框的
      // 环节。这里用 2 秒预算 + 6 秒"思考"把它复现出来。
      final userThinking = Future<void>.delayed(const Duration(seconds: 6));
      await expectLater(
        userThinking.timeout(const Duration(seconds: 2)),
        throwsA(isA<TimeoutException>()),
      );
    });

    test('修复后：对话框停留 6 秒，连接仍然成功（端到端，走真 SSH 夹具）', () async {
      if (!await _fixtureReachable()) {
        // ignore: avoid_print
        print('SKIP: 本机 2222 没有夹具（先跑 python tools/_sshd.py 2222）');
        return;
      }

      final store = _MemoryHostKeyStore();
      var prompts = 0;
      final watch = Stopwatch()..start();

      final session = await SshConnector.connect(
        connection: const Connection(
          nickname: 'burst',
          address: '127.0.0.1',
          port: 2222,
        ),
        identities: const <Identity>[
          Identity(nickname: 'burst', username: 'juice', password: 'juice'),
        ],
        hostKeyStore: store,
        onHostKey: (_) async {
          prompts++;
          // 用户盯着"是否接受主机密钥"的对话框，犹豫了 6 秒。
          await Future<void>.delayed(const Duration(seconds: 6));
          return HostKeyVerdict.accepted;
        },
        onPassword: (_, _) async => 'juice',
        // 关键：非交互预算只给 2 秒，远小于对话框上停留的 6 秒。
        timeout: const Duration(seconds: 2),
      );
      watch.stop();

      expect(prompts, 1, reason: '应当走过一次主机密钥确认');
      expect(store.stored, isNotNull, reason: '接受之后应当记住主机密钥');
      expect(
        watch.elapsed,
        greaterThan(const Duration(seconds: 6)),
        reason: '整体耗时超过 6 秒，说明对话框上的停留没有被算进 2 秒预算',
      );

      await session.close();
    }, timeout: const Timeout(Duration(seconds: 90)));
  });
}
