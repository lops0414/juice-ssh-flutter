import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/data/models.dart';
import 'package:juice_ssh_flutter/ssh/ssh_service.dart';
import 'package:juice_ssh_flutter/terminal/terminal_output_pump.dart';
import 'package:xterm/xterm.dart';

/// @brief 内存版已知主机存储。
class _MemoryHostKeyStore implements HostKeyStore {
  KnownHost? stored;

  @override
  Future<KnownHost?> find(String hostname) async => stored;

  @override
  Future<void> remember(KnownHost host) async => stored = host;
}

/// @brief 本机 2222 上有没有带 `--burst` 的夹具。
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

/// @brief 连一次夹具并把远端输出完整喂给 [onChunk]，直到收到结束标记。
///
/// 用真的 `SshConnector` + 真的 UTF-8 流式解码，和 App 里的路径一致。
Future<void> _consumeFixture(Future<void> Function(String chunk) onChunk) async {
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

  final decoder =
      const Utf8Decoder(allowMalformed: true).bind(session.output.cast<List<int>>());
  final done = Completer<void>();
  var tail = '';

  late final StreamSubscription<String> sub;
  sub = decoder.listen(
    (chunk) async {
      await onChunk(chunk);
      tail = (tail + chunk).length > 256
          ? (tail + chunk).substring((tail + chunk).length - 256)
          : tail + chunk;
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

  await done.future.timeout(const Duration(seconds: 120));
  await sub.cancel();
  await session.close();
}

void main() {
  test('真夹具灌 20 万行：旧的每块直写 vs 新的按帧合并', () async {
    if (!await _fixtureReachable()) {
      // ignore: avoid_print
      print('SKIP: 本机 2222 没有夹具（先跑 python tools/_sshd.py 2222 --burst 200000）');
      return;
    }

    // ---------- 旧策略：每个数据块同步 write 一次 ----------
    final oldTerminal = Terminal(maxLines: 10000);
    var oldWrites = 0;
    var oldChars = 0;
    var oldMaxBlockUs = 0;
    final oldWatch = Stopwatch()..start();

    await _consumeFixture((chunk) async {
      final block = Stopwatch()..start();
      oldTerminal.write(chunk);
      block.stop();
      if (block.elapsedMicroseconds > oldMaxBlockUs) {
        oldMaxBlockUs = block.elapsedMicroseconds;
      }
      oldWrites++;
      oldChars += chunk.length;
    });
    oldWatch.stop();

    // ---------- 新策略：按帧合并 + 单帧上限 ----------
    final newTerminal = Terminal(maxLines: 10000);
    var newFlushes = 0;
    var newChars = 0;
    var newMaxFlushLength = 0;
    var newMaxBlockUs = 0;
    final queue = <void Function()>[];
    final pump = TerminalOutputPump(
      onWrite: (text) {
        final block = Stopwatch()..start();
        newTerminal.write(text);
        block.stop();
        if (block.elapsedMicroseconds > newMaxBlockUs) {
          newMaxBlockUs = block.elapsedMicroseconds;
        }
        if (text.length > newMaxFlushLength) newMaxFlushLength = text.length;
        newChars += text.length;
        newFlushes++;
      },
      onChanged: () {},
      scheduler: queue.add,
    );

    // 帧循环：只有在"有重建请求"时才跑一帧（和 Flutter 一样，空闲不出帧）。
    var pumping = true;
    final frameLoop = () async {
      while (pumping) {
        if (queue.isNotEmpty) {
          final flush = queue.removeAt(0);
          flush();
          await Future<void>.delayed(Duration.zero);
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
      }
    }();
    final newWatch = Stopwatch()..start();

    await _consumeFixture((chunk) async {
      pump.add(chunk);
    });
    // 等泵排空
    while (pump.pendingLength > 0 || queue.isNotEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    newWatch.stop();
    pumping = false;
    await frameLoop;

    expect(oldChars, newChars, reason: '两条路径喂到终端的字符数必须一致');
    // 夹具发的是 11,000,016 **字节**；制表符画线每个 3 字节（UTF-8），
    // 解码后是 9,400,434 个字符 —— 断言按字符数来。
    expect(oldChars, greaterThan(9000000), reason: '确认真的灌满了大流量');
    expect(newFlushes, lessThan(oldWrites ~/ 4), reason: '按帧合并后唤醒次数应显著减少');
    expect(newMaxFlushLength, lessThanOrEqualTo(256 * 1024),
        reason: '任何一次写入都不超过单帧上限');

    // ignore: avoid_print
    print(
      '真夹具 20 万行对照（$oldChars 字符）\n'
      '  旧策略：$oldWrites 次写入，单次最长阻塞 ${(oldMaxBlockUs / 1000).toStringAsFixed(1)}ms，'
      '总耗时 ${oldWatch.elapsedMilliseconds}ms\n'
      '  新策略：$newFlushes 次写入，单次最长阻塞 ${(newMaxBlockUs / 1000).toStringAsFixed(1)}ms，'
      '单次最大写入 $newMaxFlushLength 字符，总耗时 ${newWatch.elapsedMilliseconds}ms',
    );
  }, timeout: const Timeout(Duration(minutes: 5)));
}
