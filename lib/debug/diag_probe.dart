import 'dart:async';

import 'package:flutter/scheduler.dart';

import '../data/juice_database.dart';
import '../data/models.dart';

/// @brief 只在诊断构建（`--dart-define`）里生效的探针。
///
/// 正常发版不传任何 define，[enabled] 恒为 `false`：不打印、不改数据库、
/// 不启动任何定时器。真机排查时用：
///
/// ```
/// flutter build apk --release \
///   --dart-define=PERF_PROBE=true \
///   --dart-define=SEED_CONNECTION=juice@127.0.0.1:2222
/// ```
class DiagProbe {
  /// @brief 是否启用探针。
  static const bool enabled = bool.fromEnvironment('PERF_PROBE');

  /// @brief 预置连接的描述，形如 `user@host:port`。
  static const String seed = String.fromEnvironment('SEED_CONNECTION');

  /// @brief 预置身份用的密码。
  static const String seedPassword =
      String.fromEnvironment('SEED_PASSWORD', defaultValue: 'juice');

  /// @brief 启动后是否自动推进第一条连接的终端页（真机点击不可靠时用）。
  static const bool autoConnect = bool.fromEnvironment('AUTO_CONNECT');

  /// @brief 诊断构建不抢键盘焦点（OPPO 安全输入法会让截图全黑）。
  static const bool noKeyboardFocus = bool.fromEnvironment('NO_KEYBOARD_FOCUS');

  /// @brief 主线程心跳迟到超过这个值就记一条卡顿。
  static const Duration stallThreshold = Duration(milliseconds: 400);

  static const Duration _tick = Duration(milliseconds: 200);
  static Timer? _ticker;
  static final Stopwatch _clock = Stopwatch();

  /// @brief 打一条诊断日志。
  ///
  /// 用 `print` 而不是 `debugPrint`：release 下 `debugPrint` 会节流（1KB/s），
  /// 洪峰时日志会被丢掉，而我们要看的恰恰是洪峰期的数据。
  static void log(String message) {
    if (!enabled) return;
    // ignore: avoid_print
    print('[DIAG] $message');
  }

  /// @brief 启动主线程看门狗。
  ///
  /// 每 [_tick] 起一次心跳；心跳如果迟到，迟到时长就是主线程被同步占用的时长。
  /// 这是在没有 root、读不到 ANR trace 的情况下唯一能拿到"卡了多久"的手段。
  static void startWatchdog() {
    if (!enabled || _ticker != null) return;
    _clock.start();
    var last = Duration.zero;
    _ticker = Timer.periodic(_tick, (_) {
      final now = _clock.elapsed;
      final gap = now - last - _tick;
      if (gap > stallThreshold) {
        log('STALL ${gap.inMilliseconds}ms at t=${now.inMilliseconds}ms');
      }
      last = now;
    });
    log('watchdog started tick=${_tick.inMilliseconds}ms '
        'threshold=${stallThreshold.inMilliseconds}ms');
  }

  /// @brief 打一个带时间戳的阶段标记，用来把卡顿窗口对齐到具体代码段。
  static void mark(String label) {
    if (!enabled) return;
    log('mark $label t=${_clock.elapsedMilliseconds}ms');
  }

  /// @brief 记录一次终端写入的耗时（只记慢的，避免刷屏）。
  static void logFlush(int chars, Duration took) {
    if (!enabled) return;
    if (took < const Duration(milliseconds: 20)) return;
    log('flush ${chars}ch ${took.inMicroseconds}us');
  }

  /// @brief 记录异常慢的帧，把卡顿归因到 UI 线程（build）还是光栅线程（raster）。
  ///
  /// 看门狗只能说明"主线程被堵了多久"，这份数据能说明堵在**哪一侧**：
  /// `build` 是 UI 线程（Dart 侧布局/绘制录制），`raster` 是 GPU 侧。
  static void startFrameTimings() {
    if (!enabled) return;
    SchedulerBinding.instance.addTimingsCallback((List<FrameTiming> timings) {
      for (final timing in timings) {
        final build = timing.buildDuration;
        final raster = timing.rasterDuration;
        if (build < const Duration(milliseconds: 100) &&
            raster < const Duration(milliseconds: 100)) {
          continue;
        }
        log('frame build=${build.inMilliseconds}ms '
            'raster=${raster.inMilliseconds}ms '
            'total=${timing.totalSpan.inMilliseconds}ms');
      }
    });
    log('frame timings on');
  }

  /// @brief 按 [seed] 预置一条连接（已存在同名连接则跳过）。
  ///
  /// 真机上用 adb 往 Flutter 输入框里打字非常不可靠，诊断构建直接建好连接，
  /// 省掉这一步。
  static Future<void> seedConnection(JuiceDatabase db) async {
    if (!enabled || seed.isEmpty) return;
    final existing = await db.connections();
    if (existing.any((c) => c.nickname == 'diag')) {
      log('seed: 已存在 diag 连接，跳过');
      return;
    }

    final parts = seed.split('@');
    final user = parts.length > 1 ? parts.first : 'juice';
    final hostPort = (parts.length > 1 ? parts[1] : parts.first).split(':');
    final host = hostPort.first;
    final port = hostPort.length > 1 ? int.parse(hostPort[1]) : 22;

    final identityId = await db.saveIdentity(
      Identity(nickname: 'diag', username: user, password: seedPassword),
    );
    final connectionId = await db.saveConnection(
      Connection(nickname: 'diag', address: host, port: port),
    );
    await db.setConnectionIdentities(connectionId, <int>[identityId]);
    log('seed: 已建连接 diag -> $user@$host:$port (id=$connectionId)');
  }
}