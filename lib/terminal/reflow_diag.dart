import 'pty_trace.dart';

/// @brief 终端尺寸/reflow 的专用诊断开关。
///
/// 只在 `--dart-define=REFLOW_DIAG=true` 的构建里输出；正常发版 `enabled`
/// 恒为 false，所有调用点只多一次常量判断，不打印、不测时、不分配字符串。
///
/// 输出统一带 `REFLOW ` 前缀，抓日志用：
///
/// ```powershell
/// adb logcat -d -s flutter | Select-String REFLOW
/// ```
///
/// 时间基准是 [reset] 被调用的那一刻（本项目的口径：**点连接**），
/// 于是 `shell opened +232ms` 就是验收 1 的"启动体感"毫秒数。
class ReflowDiag {
  /// @brief 私有构造：只用静态成员。
  const ReflowDiag._();

  /// @brief 是否输出诊断（编译期常量，发版为 false）。
  static const bool enabled = bool.fromEnvironment('REFLOW_DIAG');

  /// @brief 与"点连接"对齐的秒表。
  static final Stopwatch _clock = Stopwatch()..start();

  /// @brief 把时间基准归零（点连接的那一刻调用）。
  static void reset() {
    if (!enabled) return;
    _clock
      ..reset()
      ..start();
  }

  /// @brief 从时间基准到现在的毫秒数。
  static int get elapsedMs => _clock.elapsedMilliseconds;

  /// @brief 打一行诊断。
  static void log(String message) {
    // `PTY_TRACE` 构建同样需要这些行（它在查 zsh 补全丢内容，判据一样是
    // chars/hash/行布局），所以两个开关任一开启都打印。
    if (!enabled && !PtyTrace.enabled) return;
    // 用 print 而不是 debugPrint：release 下 debugPrint 会节流丢日志，
    // 而这里要看的恰恰是密集的事件序列。
    // ignore: avoid_print
    print('REFLOW $message');
  }

  /// @brief 打一个带 `+NNNms` 的阶段标记。
  static void mark(String label) => log('$label +${elapsedMs}ms');

  /// @brief 去掉换行符后的字符序列哈希（FNV-1a，32 位正数）。
  ///
  /// 为什么必须去掉换行：宽度变化后同一个逻辑行会被折成不同数量的物理行，
  /// 含换行的哈希必然变化，无法作为"内容没丢"的判据。去掉之后，只要字符
  /// 序列（含空格）不变，哈希就相等 —— 这正是转屏 reflow 的不变量。
  static int nowrapHash(String text) {
    var hash = 0x811c9dc5;
    for (final unit in text.codeUnits) {
      if (unit == 0x0a || unit == 0x0d) continue;
      hash = ((hash ^ unit) * 0x01000193) & 0x7fffffff;
    }
    return hash;
  }

  /// @brief 去掉换行后的字符数（与 [nowrapHash] 同一口径）。
  static int nowrapChars(String text) {
    var count = 0;
    for (final unit in text.codeUnits) {
      if (unit == 0x0a || unit == 0x0d) continue;
      count++;
    }
    return count;
  }
}
