import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/data/models.dart';
import 'package:juice_ssh_flutter/ssh/ssh_service.dart';

/// @brief 内存版已知主机存储。
class _MemoryHostKeyStore implements HostKeyStore {
  KnownHost? stored;

  @override
  Future<KnownHost?> find(String hostname) async => stored;

  @override
  Future<void> remember(KnownHost host) async => stored = host;
}

void main() {
  test('纯链路吞吐：不写终端，只收数据并解码丢弃', () async {
    try {
      final socket = await Socket.connect(
        '127.0.0.1',
        2222,
        timeout: const Duration(seconds: 1),
      );
      socket.destroy();
    } catch (_) {
      // ignore: avoid_print
      print('SKIP: 本机 2222 没有夹具');
      return;
    }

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
      hostKeyStore: _MemoryHostKeyStore(),
      onHostKey: (_) async => HostKeyVerdict.accepted,
      onPassword: (_, _) async => 'juice',
      timeout: const Duration(seconds: 10),
    );
    final connectedMs = watch.elapsedMilliseconds;

    var chars = 0;
    var chunks = 0;
    var maxChunkMicros = 0;
    var tail = '';
    final done = Completer<void>();

    final sub = const Utf8Decoder(allowMalformed: true)
        .bind(session.output.cast<List<int>>())
        .listen(
      (chunk) {
        final block = Stopwatch()..start();
        chars += chunk.length;
        chunks++;
        final joined = tail + chunk;
        tail = joined.length > 512
            ? joined.substring(joined.length - 512)
            : joined;
        block.stop();
        if (block.elapsedMicroseconds > maxChunkMicros) {
          maxChunkMicros = block.elapsedMicroseconds;
        }
        if (tail.contains('##BURST-DONE##') && !done.isCompleted) {
          done.complete();
        }
      },
      onError: (Object error, StackTrace stack) {
        if (!done.isCompleted) done.completeError(error, stack);
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
    );

    await done.future.timeout(const Duration(seconds: 180));
    watch.stop();
    await sub.cancel();
    await session.close();

    final dataMs = watch.elapsedMilliseconds - connectedMs;
    final charsPerSec = dataMs == 0 ? 0 : (chars * 1000 ~/ dataMs);
    // ignore: avoid_print
    print('连接 ${connectedMs}ms；收 $chars 字符 / $chunks 块，'
        '数据期 ${dataMs}ms，≈$charsPerSec 字符/秒，'
        '单块最长 ${(maxChunkMicros / 1000).toStringAsFixed(2)}ms');
    expect(chars, greaterThan(9000000));
  }, timeout: const Timeout(Duration(minutes: 4)));
}
