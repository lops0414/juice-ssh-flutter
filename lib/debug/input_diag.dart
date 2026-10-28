import 'dart:async';
import 'dart:io' show pid;
import 'dart:isolate';

import 'package:path_provider/path_provider.dart';

import 'diag_log_isolate.dart';

/// @brief 输入/回显/补丁/绘制/心跳的**时间戳埋点**，只写文件，绝不写进终端画面。
///
/// 为什么必须写文件而不是 `print`：终端画面里出现的任何字符都会被当作远端输出
/// 解析、再回显，之前用 `print` 埋点直接引发过自触发风暴（日志 → 画面 → 引擎 →
/// 更多日志）。这里所有数据只走 `SendPort`，一行都不经过 UI 渲染。
///
/// ## 为什么日志要由独立 isolate 写
///
/// 上一版在 UI isolate 上攒 200ms 批量写 `IOSink`。用户实测"打字卡 2 秒、返回
/// 不即时"，而那段时间的日志**一片空白** —— 无法区分到底是
/// (a) 补丁没到、(b) 补丁到了没重绘、(c) UI 线程被堵死（连日志都写不出来）。
/// 现在文件 IO 全部搬进 [DiagLogIsolate]，UI 侧只剩一次同步非阻塞的 `send`：
///
/// * UI 被长帧堵死时，`hb`（心跳）照常连续落盘，只是 UI 事件（`input`/`send`/
///   `recv`/`paint`）断开 —— 这三种情况第一次能分开；
/// * 引擎 isolate 也**直接**发给日志 isolate（不经过 UI），所以即使 UI 卡死，
///   引擎侧的 `hb` 与 `emit` 仍然在日志里。
///
/// 只在 `--dart-define=INPUT_DIAG=true` 的构建里生效；[diag] 为 `false` 时
/// [init] 直接返回，**不建 isolate、不开文件、不起定时器**，所有埋点入口都是
/// 编译期就能被树摇掉的一行 `if (!diag) return;`。
///
/// 日志位置（与用户给的验收路径一致）：
/// `/sdcard/Android/data/com.juicessh.juice_ssh_flutter/files/input_diag.log`
/// = `getExternalStorageDirectory()` + `input_diag.log`。
///
/// 每行格式：`+1234.567 12:34:56.789 kind k=v k=v`，第一列是**日志 isolate 收到
/// 这条消息时**的单调毫秒，用来算"按键 → 发送 → 回显 → 补丁 → 绘制"的差值，
/// 不受系统改时间影响。
///
/// ## 判读口径
///
/// * `hb src=pulse`（100ms）与 `hb src=engine`（100ms，会话起来后才有）连续，
///   而 `input`/`send`/`recv`/`paint` 断开 = **UI 线程被堵死**；
/// * `hb` 与 `log_hb`（500ms）一起断 = 整个进程被冻住（或日志 isolate 崩了）；
/// * 一个个 `recv seq=N` 与 `paint seq=N` 比对，就能列出"**哪些 seq 到了却没画**"。
class InputDiag {
  const InputDiag._();

  /// @brief 编译期开关（本改造唯一的埋点总闸）。
  static const bool diag = bool.fromEnvironment(
    'INPUT_DIAG',
    defaultValue: false,
  );

  /// @brief 是否记录（所有调用点都先问它，关闭时零开销）。
  static bool get enabled => diag;

  /// @brief 日志文件名。
  static const String fileName = 'input_diag.log';

  /// @brief 日志 isolate 的落盘间隔。
  static const Duration flushInterval = Duration(milliseconds: 200);

  /// @brief `hb` 心跳间隔（心跳 isolate 与引擎 isolate 各自按这个频率发）。
  static const Duration heartbeatInterval = Duration(milliseconds: 100);

  /// @brief `log_hb` 心跳间隔（日志 isolate 自己写）。
  static const Duration logHeartbeatInterval = Duration(milliseconds: 500);

  /// @brief 日志 isolate 里最多攒多少行没落盘；超了只记 `drop` 计数，不阻塞发送方。
  static const int maxPendingLines = 20000;

  /// @brief 一帧内脏行数超过它就额外打一条 `heavy`。
  static const int heavyDirtyRows = 8;

  /// @brief 一次绘制耗时（微秒）超过它就额外打一条 `heavy`（= 8ms）。
  static const int heavyPaintMicros = 8000;

  /// @brief 等日志 isolate 打开文件的上限；超时就不等了（引擎不能因此卡住）。
  static const Duration initTimeout = Duration(seconds: 2);

  static DiagLogHandle? _handle;
  static Isolate? _pulse;
  static SendPort? _port;
  static String? _path;
  static Future<void>? _startup;
  static bool _isolateStarted = false;
  static int _sent = 0;
  static int _dropped = 0;
  static final Stopwatch _clock = Stopwatch();

  /// @brief 日志文件路径（[init] 成功后才非 null）。
  static String? get path => _path;

  /// @brief 日志 isolate 是否已经就绪（准备好收消息）。
  static bool get ready => _port != null;

  /// @brief 是否真的起过日志 isolate（关闭埋点时必须为 `false`）。
  static bool get isolateStarted => _isolateStarted;

  /// @brief 日志 isolate 的收件端口；给**引擎 isolate** 直接发消息用。
  static SendPort? get port => _port;

  /// @brief 已发往日志 isolate 的行数（关闭埋点/未就绪时恒 0）。
  static int get sentLines => _sent;

  /// @brief 未就绪时被丢掉的行数（只在埋点开启但文件还没打开时才会增长）。
  static int get droppedLines => _dropped;

  /// @brief 单调毫秒（保留 3 位小数）；引擎侧心跳也用它做对照。
  static String stamp() => diagStamp(_clock.elapsedMicroseconds);

  /// @brief 当前墙钟（微秒），用来算跨 isolate 延迟 / 单帧绘制耗时。
  static int nowMicros() => DateTime.now().microsecondsSinceEpoch;

  /// @brief 打开日志（起日志 isolate + 心跳 isolate）并写启动行。
  ///
  /// [overridePath] 只给测试用：真机上走 `getExternalStorageDirectory()`。
  /// 任何异常都被吞掉 —— 埋点失败绝不能影响终端本身（打不开就退化成不记录）。
  static Future<void> init({String? overridePath}) {
    if (!diag) return Future<void>.value();
    final existing = _startup;
    if (existing != null) return existing;
    final started = _start(overridePath);
    _startup = started;
    return started;
  }

  static Future<void> _start(String? overridePath) async {
    _clock.start();
    try {
      var path = overridePath;
      if (path == null) {
        final dir = await getExternalStorageDirectory();
        path = dir == null ? null : '${dir.path}/$fileName';
      }
      if (path == null) return;
      _isolateStarted = true;
      final handle = await DiagLogIsolate.spawn(
        path: path,
        flushInterval: flushInterval,
        heartbeatInterval: logHeartbeatInterval,
        maxPendingLines: maxPendingLines,
        readyTimeout: initTimeout,
      );
      if (handle == null) return;
      _handle = handle;
      _port = handle.port;
      _path = path;
      log('boot', <String, Object?>{
        'pid': pid,
        'file': path,
        'isolate': 'ui',
        'flush_ms': flushInterval.inMilliseconds,
        'hb_ms': heartbeatInterval.inMilliseconds,
      });
      // 冷启动就有的心跳源：用户还没连任何会话也必须有 `hb`，否则无法断定
      // "UI 之外还有线程在按时干活"。
      _pulse = await spawnDiagPulse(
        port: handle.port,
        interval: heartbeatInterval,
      );
    } catch (_) {
      _sinkReset();
    }
  }

  static void _sinkReset() {
    _port = null;
    _handle = null;
    _pulse = null;
    _path = null;
  }

  /// @brief 引擎 isolate 用的日志端口（未开启/没就绪时返回 null）。
  ///
  /// 等 init 完成，但**最多 [initTimeout]**：引擎启动不能被埋点拖住。
  static Future<SendPort?> engineLogPort() async {
    if (!diag) return null;
    final startup = _startup;
    if (startup != null && _port == null) {
      try {
        await startup.timeout(initTimeout);
      } catch (_) {}
    }
    return _port;
  }

  /// @brief 记一行日志（关闭时是空操作，且不分配任何东西）。
  static void log(String kind, [Map<String, Object?>? fields]) {
    if (!diag) return;
    final port = _port;
    if (port == null) {
      _dropped++;
      return;
    }
    final message = <Object?>[kind];
    if (fields != null) {
      fields.forEach((key, value) {
        message
          ..add(key)
          ..add(value);
      });
    }
    port.send(message);
    _sent++;
  }

  /// @brief 关掉日志（测试与进程退出前用）。
  static Future<void> close() async {
    final handle = _handle;
    final pulse = _pulse;
    _handle = null;
    _pulse = null;
    _port = null;
    _path = null;
    _startup = null;
    try {
      pulse?.kill(priority: Isolate.immediate);
    } catch (_) {}
    if (handle == null) return;
    try {
      await handle.close();
    } catch (_) {}
  }

  // ------------------------------------------------- 具体埋点 --

  /// @brief 一个输入字符（或一串）进入接收器的时刻。
  ///
  /// [source] 标记来源：`ime`（输入法整段回填）/ `key`（硬件键）/ `action`。
  static void inputIn(String source, String text) {
    if (!diag) return;
    log('input', <String, Object?>{
      'src': source,
      'codes': codeList(text),
      'len': text.length,
    });
  }

  /// @brief 一次输入发往 SSH 的时刻（每个字符一行，带字符码）。
  static void inputOut(String source, String text) {
    if (!diag) return;
    log('send', <String, Object?>{
      'src': source,
      'codes': codeList(text),
      'len': text.length,
    });
  }

  /// @brief 输入法回填被丢弃的原因（组词中 / 长度不变 / 字符比对为空）。
  static void inputDrop(String reason, Map<String, Object?> fields) {
    if (!diag) return;
    log('input_drop', <String, Object?>{'why': reason, ...fields});
  }

  /// @brief UI isolate **收到**一条补丁（`recv seq=N`）。
  ///
  /// [emitMicros] 是引擎 isolate 里 `DateTime.now().microsecondsSinceEpoch`，
  /// 与 UI 侧同一套时钟，所以 `lat_us` 是真正的跨 isolate 延迟。
  ///
  /// 每条补丁都记，不做限流：事后要能逐条比对 `recv` 与 `paint`，少一条就出现
  /// "缺口"，限流会把这个缺口伪造出来。代价只是多几次 `send`，IO 在别的 isolate。
  static void patchIn({
    required int seq,
    required int emitMicros,
    required int dirty,
    required bool full,
    required int cols,
    required int rows,
  }) {
    if (!diag) return;
    final port = _port;
    if (port == null) {
      _dropped++;
      return;
    }
    final latUs = emitMicros > 0
        ? DateTime.now().microsecondsSinceEpoch - emitMicros
        : -1;
    port.send(<Object?>[
      'recv',
      'seq',
      seq,
      'rows',
      dirty,
      'full',
      full ? 1 : 0,
      'cols',
      cols,
      'screen_rows',
      rows,
      'lat_us',
      latUs,
    ]);
    _sent++;
  }

  /// @brief 一条绘制记录（`paint seq=N`），必要时再补一条 `heavy`。
  ///
  /// 只在 [_ScreenPainter] 里调用，而且已经由 [PaintDiagCounters] 保证
  /// **每帧最多一条**、同一 `seq` 被重复绘制时带 `dup=1`。
  ///
  /// [paints] 是这个屏幕累计的绘制次数，方便直接看出"一共画了多少次"。
  static void paintDone({
    required int seq,
    required int dirty,
    required int micros,
    required int paints,
    required bool dup,
  }) {
    if (!diag) return;
    final port = _port;
    if (port == null) {
      _dropped++;
      return;
    }
    port.send(<Object?>[
      'paint',
      'seq',
      seq,
      'rows',
      dirty,
      'us',
      micros,
      'dup',
      dup ? 1 : 0,
      'paints',
      paints,
    ]);
    _sent++;
    if (dirty > heavyDirtyRows || micros > heavyPaintMicros) {
      // 定点：一帧内脏行数 > 8 行或画一次 > 8ms，单独留一条好抓的。
      port.send(<Object?>[
        'heavy',
        'seq',
        seq,
        'rows',
        dirty,
        'us',
        micros,
      ]);
      _sent++;
    }
  }

  /// @brief 返回键三段：`enter`（PopScope 进入）→ `dialog`（showDialog 已调用）
  /// → `first_frame`（对话框首帧）。
  static void back(String stage) {
    if (!diag) return;
    log('back', <String, Object?>{'at': stage});
  }

  /// @brief 用户在 `background_session` 对话框上点了「是」/「否」。
  ///
  /// 日志形如 `dismiss t=no`。它是"返回键到主界面"这条时间线的**起点**：
  /// 与后面的 `home_frame` 相减，就是用户点完「否」到主界面重新出现的毫秒数。
  static void dismiss(String choice) {
    if (!diag) return;
    log('dismiss', <String, Object?>{'t': choice});
  }

  /// @brief 页面 pop 之后的**首个后帧** = 主界面重新出现。
  ///
  /// [micros] 是同一只 `Stopwatch` 从 `dismiss` 起量到的微秒数，所以不需要
  /// 依赖日志行里的时间戳（跨 isolate 写盘的顺序不保证）。
  static void homeFrame(int micros) {
    if (!diag) return;
    log('home_frame', <String, Object?>{'us': micros});
  }

  /// @brief 会话清理（`SessionHost.close`）的进度与耗时。
  ///
  /// 改造后它**不在**返回路径上（pop 之后才跑）；这条日志的唯一用途是量出
  /// 改造前那一段"点了「否」却还卡在终端页"的时间：`ev=cleanup_done` 的
  /// `us` 就是旧代码 `await close()` 的阻塞时长。
  static void cleanup(String event, int micros) {
    if (!diag) return;
    log('cleanup', <String, Object?>{'ev': event, 'us': micros});
  }

  /// @brief 字符码列表，逗号分隔（空串给 `-`）。
  static String codeList(String text) {
    if (text.isEmpty) return '-';
    final codes = <int>[for (final unit in text.codeUnits) unit];
    return codes.join(',');
  }
}

/// @brief 绘制计数器：把"这一次 paint 对应哪个补丁、画了几行、花了多久"记下来。
///
/// 纯整数运算、**不分配对象**，所以即使埋点关闭也照样累加（关闭时只是不写日志）——
/// 这样它才能在普通单测/组件测试里被验证，而不必依赖 `--dart-define`。
///
/// 三条规则：
/// * `paints` 记**所有** `paint()` 调用（包括被"每帧一条"压掉的）；
/// * 同一个帧标识（[record] 的 `frame`）里只允许写一条日志，重复的计入
///   `suppressed`；
/// * 同一 `seq` 在新的一帧里又画了一次 → `dup`（`repaint=dup`），计入 `duplicates`。
class PaintDiagCounters {
  /// @brief `paint()` 被调用的总次数。
  int paints = 0;

  /// @brief 真正写出的 `paint` 行数（每帧最多一条）。
  int logged = 0;

  /// @brief 同一 `seq` 被重复绘制的行数（`dup=1`）。
  int duplicates = 0;

  /// @brief 因为"本帧已经写过一条"而没写的次数。
  int suppressed = 0;

  /// @brief 最近一次 `paint()` 对应的补丁序号。
  int lastSeq = -1;

  /// @brief 最近一次 `paint()` 对应补丁的脏行数。
  int lastDirtyRows = 0;

  /// @brief 最近一次 `paint()` 的耗时（微秒）。
  int lastMicros = 0;

  /// @brief 最近一条写出的记录是否是重复绘制。
  bool lastDup = false;

  int _lastFrame = 0;
  bool _hasFrame = false;
  int _lastLoggedSeq = -1;

  /// @brief 最近一帧是否算 `heavy`（脏行数 > 8 或耗时 > 8ms）。
  bool get heavy =>
      lastDirtyRows > InputDiag.heavyDirtyRows ||
      lastMicros > InputDiag.heavyPaintMicros;

  /// @brief 记一次绘制；返回 `true` 表示"这一帧应该写一条 `paint` 日志"。
  ///
  /// [frame] 是当前帧的标识（同一帧内多次 `paint` 必须相同）；传 null 表示
  /// 拿不到调度器（纯单测直接调绘制），这时每次绘制都当作独立的一帧。
  ///
  /// 无论返回什么，[paints] / [lastSeq] / [lastMicros] 都已经更新 ——
  /// 被压掉的那次绘制仍然算数。
  bool record({
    required int seq,
    required int dirtyRows,
    required int micros,
    int? frame,
  }) {
    paints++;
    lastSeq = seq;
    lastDirtyRows = dirtyRows;
    lastMicros = micros;
    if (frame != null) {
      if (_hasFrame && frame == _lastFrame) {
        suppressed++;
        return false;
      }
      _hasFrame = true;
      _lastFrame = frame;
    }
    final dup = _lastLoggedSeq >= 0 && seq == _lastLoggedSeq;
    lastDup = dup;
    if (dup) duplicates++;
    _lastLoggedSeq = seq;
    logged++;
    return true;
  }

  /// @brief 复位（新接入一个终端屏幕时用，测试里也直接 new 一个）。
  void reset() {
    paints = 0;
    logged = 0;
    duplicates = 0;
    suppressed = 0;
    lastSeq = -1;
    lastDirtyRows = 0;
    lastMicros = 0;
    lastDup = false;
    _lastFrame = 0;
    _hasFrame = false;
    _lastLoggedSeq = -1;
  }
}