import 'dart:async';
import 'dart:io';
import 'dart:isolate';

/// @brief 日志 isolate 与主 isolate 之间的一次性控制字（绝不写进日志文件）。
const String diagCloseCommand = '__close';

/// @brief 日志 isolate 处理完 [diagCloseCommand]（已经 flush + close 文件）后的回执。
const String diagClosedReply = '__closed';

/// @brief 本地单调时间戳：`+1234.567`（毫秒，3 位小数）。
///
/// 由**写文件的那个 isolate** 在收到消息时打，所以它反映的是"日志 isolate 收到
/// 这条消息的时刻"。UI 线程被堵死时，`hb` 照常每秒 10 条、时间戳正常推进，
/// 而被堵住的那些 UI 行会在解堵的同一瞬间挤在一起 —— 这本身就是证据。
String diagStamp(int micros) => '+${(micros / 1000).toStringAsFixed(3)}';

/// @brief 墙钟 `12:34:56.789`，只用来和用户口述的"几秒钟"对齐。
String diagWallClock(DateTime now) {
  String two(int value) => value.toString().padLeft(2, '0');
  return '${two(now.hour)}:${two(now.minute)}:${two(now.second)}'
      '.${now.millisecond.toString().padLeft(3, '0')}';
}

/// @brief 一条日志行的前缀：`+1234.567 12:34:56.789`。
String diagHeader(int micros, DateTime wall) =>
    '${diagStamp(micros)} ${diagWallClock(wall)}';

/// @brief 把一条跨 isolate 消息拼成一行日志；空消息/关闭控制字返回 null。
///
/// 协议是 `[kind, key1, value1, key2, value2, ...]`：首元素是 kind，后面按
/// `key, value` 成对。落单的尾部 `key` 会被忽略（发送方写错也不至于整行崩掉）。
///
/// 抽成纯函数不只是为了好测：它是"日志格式"这层跨 isolate 契约的唯一实现，
/// 日志 isolate 和单测必须走同一份代码，否则测过的格式和线上跑的不是一回事。
String? formatDiagMessage(
  List<Object?> message, {
  required int micros,
  required DateTime wall,
}) {
  if (message.isEmpty) return null;
  final kind = message[0];
  if (kind == diagCloseCommand) return null;
  final line = StringBuffer(diagHeader(micros, wall))
    ..write(' ')
    ..write(kind);
  for (var i = 1; i + 1 < message.length; i += 2) {
    line
      ..write(' ')
      ..write(message[i])
      ..write('=')
      ..write(message[i + 1]);
  }
  return line.toString();
}

/// @brief 日志 isolate 的句柄。
///
/// 对外只暴露一个 [port]：UI 侧和引擎 isolate 都往它 `send` 同一个形状的消息
/// （一个 `List`，首元素是 kind，后面按 `key, value` 成对），**同步非阻塞**，
/// 谁都不用等文件 IO。
///
/// 为什么要塞进独立 isolate：上一版在 UI isolate 上每 200ms 批量写 `IOSink`，
/// 一旦 UI 线程被长帧堵死，日志就是一片空白，事后无法区分"补丁没到 / 到了没重绘
/// / 线程被堵死"。写文件搬到独立 isolate 之后，UI 再堵，`hb` 与 `log_hb` 仍然
/// 连续落盘，"断"与"堵"第一次能分开。
class DiagLogHandle {
  DiagLogHandle._(this.port, this._control, this._isolate, this._closed);

  /// @brief 日志 isolate 的收件端口（同步 `send`，永不阻塞）。
  final SendPort port;

  final ReceivePort _control;
  final Isolate _isolate;
  final Future<void> _closed;
  bool _isClosed = false;

  /// @brief 是否已经调用过 [close]。
  bool get isClosed => _isClosed;

  /// @brief 让日志 isolate flush 并关掉文件，然后退出。
  ///
  /// [timeout] 到了就强杀 —— 埋点再重要也不能拖住进程退出。
  Future<void> close({Duration timeout = const Duration(seconds: 2)}) async {
    if (_isClosed) return;
    _isClosed = true;
    try {
      await _closed.timeout(timeout);
    } catch (_) {
      // 超时 / isolate 已经崩了：下面照样收尾。
    }
    _control.close();
    try {
      _isolate.kill(priority: Isolate.beforeNextEvent);
    } catch (_) {}
  }
}

/// @brief 独占日志文件的**独立 isolate**。
///
/// 职责边界：
/// * 自己打开/持有 `IOSink`（主 isolate 一个字节都不碰文件）；
/// * 收 `List` 消息 → 拼成一行 → 攒进队列 → 每 [flushInterval] 落一次盘；
/// * 每 500ms 自己写一条 `log_hb`，证明"写日志这条路"活着（与 UI 是否有事件无关）；
/// * 队列满了只累加 `drop` 计数，绝不反过来阻塞生产者。
class DiagLogIsolate {
  const DiagLogIsolate._();

  /// @brief 起一个日志 isolate 并等它把文件打开。
  ///
  /// 返回 null 表示起不来（没权限 / 路径不对 / 超时）：调用方退化成"不记录"，
  /// 埋点失败绝不能影响终端本身。
  static Future<DiagLogHandle?> spawn({
    required String path,
    Duration flushInterval = const Duration(milliseconds: 200),
    Duration heartbeatInterval = const Duration(milliseconds: 500),
    int maxPendingLines = 20000,
    Duration readyTimeout = const Duration(seconds: 2),
  }) async {
    final control = ReceivePort();
    final ready = Completer<SendPort>();
    final closed = Completer<void>();
    control.listen((Object? message) {
      if (message is SendPort) {
        if (!ready.isCompleted) ready.complete(message);
      } else if (message == diagClosedReply) {
        if (!closed.isCompleted) closed.complete();
      }
    });
    Isolate isolate;
    try {
      isolate = await Isolate.spawn<_LogBootstrap>(
        _logMain,
        _LogBootstrap(
          reply: control.sendPort,
          path: path,
          flushMs: flushInterval.inMilliseconds,
          heartbeatMs: heartbeatInterval.inMilliseconds,
          maxPending: maxPendingLines,
        ),
        debugName: 'input_diag_log',
      );
    } catch (_) {
      control.close();
      return null;
    }
    try {
      final port = await ready.future.timeout(readyTimeout);
      return DiagLogHandle._(port, control, isolate, closed.future);
    } catch (_) {
      control.close();
      try {
        isolate.kill(priority: Isolate.immediate);
      } catch (_) {}
      return null;
    }
  }
}

/// @brief 冷启动就存在的**心跳源**（独立 isolate，不依赖任何终端会话）。
///
/// 为什么需要它：`hb` 的判读口径是"UI 之外还有线程在按时干活"。引擎 isolate
/// 只在用户连上会话之后才存在，而验收要求"冷启动、不做任何操作也要有心跳"，
/// 所以这里单独起一个只有计时器的 isolate，每 100ms 往日志 isolate 丢一条
/// `hb src=pulse`。会话起来之后引擎 isolate 会另外再发 `hb src=engine`，
/// 两路都**不经过 UI isolate**，任何一路连续都说明 UI 之外是活的。
///
/// 只发一个 `List`（几次分配），没有文件 IO、没有平台通道，卡不住任何人。
Future<Isolate?> spawnDiagPulse({
  required SendPort port,
  Duration interval = const Duration(milliseconds: 100),
  String source = 'pulse',
}) async {
  try {
    return await Isolate.spawn<_PulseBootstrap>(
      _pulseMain,
      _PulseBootstrap(
        port: port,
        intervalMs: interval.inMilliseconds,
        source: source,
      ),
      debugName: 'input_diag_pulse',
    );
  } catch (_) {
    return null;
  }
}

/// @brief 日志 isolate 的启动参数。
class _LogBootstrap {
  const _LogBootstrap({
    required this.reply,
    required this.path,
    required this.flushMs,
    required this.heartbeatMs,
    required this.maxPending,
  });

  final SendPort reply;
  final String path;
  final int flushMs;
  final int heartbeatMs;
  final int maxPending;
}

/// @brief 心跳 isolate 的启动参数。
class _PulseBootstrap {
  const _PulseBootstrap({
    required this.port,
    required this.intervalMs,
    required this.source,
  });

  final SendPort port;
  final int intervalMs;
  final String source;
}

/// @brief 心跳 isolate 主体：只有一个 `Timer.periodic`，发完就完事。
void _pulseMain(_PulseBootstrap boot) {
  final interval = Duration(milliseconds: boot.intervalMs);
  var count = 0;
  Timer.periodic(interval, (_) {
    count++;
    boot.port.send(<Object?>['hb', 'src', boot.source, 'n', count]);
  });
}

/// @brief 日志 isolate 主体。
///
/// 消息格式：`<Object?>[kind, key1, value1, key2, value2, ...]`。
/// 选 `List` 而不是 `Map`：跨 isolate 拷贝更便宜，拼行时也只是按下标跑一遍。
Future<void> _logMain(_LogBootstrap boot) async {
  final control = ReceivePort();

  IOSink? sink;
  String? openError;
  try {
    final file = File(boot.path);
    await file.parent.create(recursive: true);
    sink = file.openWrite(mode: FileMode.append);
  } catch (error) {
    openError = '$error';
  }
  boot.reply.send(control.sendPort);

  final clock = Stopwatch()..start();
  final queue = <String>[];
  final flushEvery = Duration(milliseconds: boot.flushMs);
  final heartbeatEvery = Duration(milliseconds: boot.heartbeatMs);
  final closed = Completer<void>();

  var written = 0;
  var dropped = 0;
  var received = 0;
  var heartbeats = 0;

  void enqueue(String line) {
    if (queue.length >= boot.maxPending) {
      dropped++;
      return;
    }
    queue.add(line);
  }

  String header(int micros) => diagHeader(micros, DateTime.now());

  Future<void> flush() async {
    final target = sink;
    if (target == null) {
      queue.clear();
      return;
    }
    if (queue.isEmpty && dropped == 0) return;
    final buffer = StringBuffer();
    if (dropped > 0) {
      buffer
        ..write(header(clock.elapsedMicroseconds))
        ..write(' drop n=$dropped\n');
      dropped = 0;
    }
    if (queue.isNotEmpty) {
      buffer
        ..write(queue.join('\n'))
        ..write('\n');
      written += queue.length;
      queue.clear();
    }
    try {
      target.write(buffer);
      await target.flush();
    } catch (_) {
      // 文件被删 / 权限变了都不该让日志 isolate 崩掉。
    }
  }

  /// @brief 收到的每条消息 → 一行文本。
  void handle(Object? message) {
    if (message is! List || message.isEmpty) return;
    if (message[0] == diagCloseCommand) {
      if (!closed.isCompleted) closed.complete();
      return;
    }
    final line = formatDiagMessage(
      message,
      micros: clock.elapsedMicroseconds,
      wall: DateTime.now(),
    );
    if (line == null) return;
    received++;
    if (message[0] == 'hb') heartbeats++;
    enqueue(line);
  }

  final subscription = control.listen(handle);

  final flushTimer = Timer.periodic(flushEvery, (_) => flush());

  // `log_hb`：日志 isolate 自己的心跳。它连续 = 这条写文件的通路活着；
  // 它和 `hb` 一起断 = 整个进程都被冻住了（不是 UI 线程的事）。
  final heartbeatTimer = Timer.periodic(heartbeatEvery, (_) {
    enqueue(
      '${header(clock.elapsedMicroseconds)} log_hb'
      ' n=$written q=${queue.length} d=$dropped hb=$heartbeats rx=$received',
    );
  });

  enqueue(
    '${header(clock.elapsedMicroseconds)} iso_boot'
    ' file=${boot.path} err=${openError ?? '-'}',
  );
  await flush();

  await closed.future;
  flushTimer.cancel();
  heartbeatTimer.cancel();
  await subscription.cancel();
  control.close();
  await flush();
  final target = sink;
  if (target != null) {
    try {
      await target.close();
    } catch (_) {}
  }
  boot.reply.send(diagClosedReply);
  // 消息都已经发出去了：直接退出，不要给宿主留一个空转的 isolate。
  Isolate.exit();
}