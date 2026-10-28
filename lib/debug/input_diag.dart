import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// @brief 输入/回显/补丁/返回键的**时间戳埋点**，只写文件，绝不写进终端画面。
///
/// 为什么必须写文件而不是 `print`：终端画面里出现的任何字符都会被当作远端输出
/// 解析、再回显，之前用 `print` 埋点直接引发过自触发风暴（日志 → 画面 → 引擎 →
/// 更多日志）。这里所有数据只走 `IOSink`，一行都不经过 UI。
///
/// 只在 `--dart-define=INPUT_DIAG=true` 的构建里生效；[diag] 为 `false` 时
/// [init] 直接返回，不建文件、不起定时器，[log] 是空操作 —— 正常发版行为不变。
///
/// 日志位置（与用户给的验收路径一致）：
/// `/sdcard/Android/data/com.juicessh.juice_ssh_flutter/files/input_diag.log`
/// = `getExternalStorageDirectory()` + `input_diag.log`。
///
/// 每行格式：`+1234.567 12:34:56.789 kind k=v k=v`，第一列是**单调毫秒**，
/// 用来算"按键 → 发送 → 回显 → 补丁 → 应用 → 首帧"的差值，不受系统改时间影响。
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

  /// @brief 最多缓存多少行没落盘；超过就丢并记一条汇总，绝不拖慢主线程。
  static const int maxPendingLines = 4000;

  /// @brief 落盘间隔：攒够一批再一次写，洪峰时也不会把 IO 变成瓶颈。
  static const Duration flushInterval = Duration(milliseconds: 200);

  /// @brief 补丁行限流间隔：两条 `patch` 之间至少隔这么久。
  ///
  /// 洪峰期补丁每秒上百条，逐条写会把"量延迟"变成"造延迟"。被限流的条数
  /// 会累计到下一行 `patch` 的 `skip=` 字段里，不丢信息。
  static const Duration patchLogInterval = Duration(milliseconds: 8);

  static IOSink? _sink;
  static String? _path;
  static final List<String> _queue = <String>[];
  static Timer? _flushTimer;
  static int _dropped = 0;
  static int _lastPatchMicros = -1 << 30;
  static int _skippedPatches = 0;
  static final Stopwatch _clock = Stopwatch();

  /// @brief 日志文件路径（[init] 成功后才非 null）。
  static String? get path => _path;

  /// @brief 是否已打开日志文件。
  static bool get ready => _sink != null;

  /// @brief 还没落盘的行数（测试用来断言"关闭时一行不攒"）。
  static int get pendingLines => _queue.length;

  /// @brief 因为缓冲满而丢弃的行数。
  static int get droppedLines => _dropped;

  /// @brief 单调毫秒（保留 3 位小数）。
  static String stamp() {
    final us = _clock.elapsedMicroseconds;
    return '+${(us / 1000).toStringAsFixed(3)}';
  }

  static String _wallClock() {
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(now.hour)}:${two(now.minute)}:${two(now.second)}'
        '.${now.millisecond.toString().padLeft(3, '0')}';
  }

  /// @brief 打开日志文件并写启动行。
  ///
  /// [overridePath] / [overrideSink] 只给测试用：真机上走
  /// `getExternalStorageDirectory()`。任何异常都被吞掉 —— 埋点失败绝不能影响
  /// 终端本身（打不开就退化成不记录）。
  static Future<void> init({String? overridePath, IOSink? overrideSink}) async {
    if (!diag || _sink != null) return;
    _clock.start();
    try {
      String? path = overridePath;
      if (overrideSink != null) {
        _sink = overrideSink;
      } else {
        if (path == null) {
          final dir = await getExternalStorageDirectory();
          path = dir == null ? null : '${dir.path}/$fileName';
        }
        if (path == null) return;
        final file = File(path);
        await file.parent.create(recursive: true);
        _sink = file.openWrite(mode: FileMode.append);
      }
      _path = path;
      log('boot', <String, Object?>{
        'pid': pid,
        'file': path ?? 'override',
        'isolate': 'ui',
      });
      _flushTimer = Timer.periodic(flushInterval, (_) => flush());
      flush();
    } catch (_) {
      _sink = null;
      _path = null;
    }
  }

  /// @brief 记一行日志（关闭时是空操作，且不分配任何东西）。
  static void log(String kind, [Map<String, Object?>? fields]) {
    if (!diag || _sink == null) return;
    final buffer = StringBuffer()
      ..write(stamp())
      ..write(' ')
      ..write(_wallClock())
      ..write(' ')
      ..write(kind);
    if (fields != null) {
      fields.forEach((key, value) {
        buffer
          ..write(' ')
          ..write(key)
          ..write('=')
          ..write(value);
      });
    }
    _enqueue(buffer.toString());
  }

  static void _enqueue(String line) {
    if (_queue.length >= maxPendingLines) {
      _dropped++;
      return;
    }
    _queue.add(line);
  }

  /// @brief 把攒下的行一次性写文件并 flush。
  static void flush() {
    final sink = _sink;
    if (sink == null) return;
    if (_dropped > 0) {
      _queue.insert(
        0,
        '${stamp()} ${_wallClock()} drop n=$_dropped',
      );
      _dropped = 0;
    }
    if (_queue.isEmpty) return;
    final payload = '${_queue.join('\n')}\n';
    _queue.clear();
    try {
      sink.write(payload);
      unawaited(sink.flush());
    } catch (_) {
      // 文件被删/权限变了都不该影响终端。
    }
  }

  /// @brief 关掉日志（测试与进程退出前用）。
  static Future<void> close() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    flush();
    final sink = _sink;
    _sink = null;
    _path = null;
    if (sink == null) return;
    try {
      await sink.close();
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

  /// @brief 补丁从引擎发出 → UI 收到。
  ///
  /// [emitMicros] 是引擎 isolate 里 `DateTime.now().microsecondsSinceEpoch`，
  /// 与 UI 侧同一套时钟，所以 `lat_us` 是真正的跨 isolate 延迟。
  static void patchIn({
    required int seq,
    required int emitMicros,
    required int dirty,
    required bool full,
    required int cols,
    required int rows,
  }) {
    if (!diag) return;
    final now = _clock.elapsedMicroseconds;
    if (now - _lastPatchMicros < patchLogInterval.inMicroseconds) {
      _skippedPatches++;
      return;
    }
    _lastPatchMicros = now;
    final skipped = _skippedPatches;
    _skippedPatches = 0;
    final latUs = emitMicros > 0
        ? DateTime.now().microsecondsSinceEpoch - emitMicros
        : -1;
    log('patch', <String, Object?>{
      'seq': seq,
      'rows': dirty,
      'full': full ? 1 : 0,
      'cols': cols,
      'screen_rows': rows,
      'lat_us': latUs,
      'skip': skipped,
    });
  }

  /// @brief 补丁应用完、这一帧绘制完成的时刻（postFrameCallback）。
  static void patchFrame(int seq, int cols, int rows) {
    if (!diag) return;
    log('frame', <String, Object?>{'seq': seq, 'cols': cols, 'rows': rows});
  }

  /// @brief 返回键三段：`enter`（PopScope 进入）→ `dialog`（showDialog 已调用）
  /// → `first_frame`（对话框首帧）。
  static void back(String stage) {
    if (!diag) return;
    log('back', <String, Object?>{'at': stage});
  }

  /// @brief 字符码列表，逗号分隔（空串给 `-`）。
  static String codeList(String text) {
    if (text.isEmpty) return '-';
    final codes = <int>[for (final unit in text.codeUnits) unit];
    return codes.join(',');
  }
}
