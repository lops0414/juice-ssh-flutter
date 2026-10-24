import 'package:flutter/scheduler.dart';

/// @file terminal_output_pump.dart
/// @brief 远端输出 → 终端的**按帧合并 + 限量排空**泵。
///
/// 远端灌大流量时（`tree`、`yes`、`cat` 一个大文件、`dmesg`），SSH 的 stdout
/// 往往在几十毫秒里推来几十个数据块。原来的做法是**每块**都
/// `terminal.write(data)` 并自增一次通知值，于是主 isolate 被拆成上千次
/// 重建/布局/paint 的小任务，帧预算被吃光 —— 真机上的表现就是"卡住"
/// （ANR 记录：`Input dispatching timed out ... Waited 5000ms for MotionEvent`，
/// 主线程 `state=R` 且累计 CPU 时间很高，栈落在 AOT 的 `libapp.so` 里）。
///
/// 这里做两件事：
/// 1. **合并**：把同一帧内到达的所有块拼成一个字符串，只写一次、只通知一次；
/// 2. **限量**：单次最多写 [maxBytesPerFlush] 个 UTF-16 单元，剩下的留到下一帧
///    继续排空。这样任何一帧的工作量都有上界，远端再快也不会把主线程一次性
///    堵死 —— 也就是把"背压"落在渲染侧而不是丢数据。
class TerminalOutputPump {
  /// @brief 构造泵。
  ///
  /// [onWrite] 真正把文本写进终端；[onChanged] 通知页面重绘（每帧最多一次）。
  /// [scheduler] 决定"下一次排空"挂在哪个时机上，默认是下一帧 —— 测试可以
  /// 注入同步/手动的调度器，从而完全无头地验证合并、顺序与限量行为。
  TerminalOutputPump({
    required this.onWrite,
    required this.onChanged,
    this.maxBytesPerFlush = 256 * 1024,
    this.minBytesPerFlush = 4 * 1024,
    this.targetFlushDuration = const Duration(milliseconds: 8),
    void Function(void Function() flush)? scheduler,
  })  : assert(minBytesPerFlush > 0),
        assert(maxBytesPerFlush >= minBytesPerFlush),
        _sliceLength = maxBytesPerFlush,
        _scheduler = scheduler ?? _scheduleNextFrame;

  /// @brief 把一段文本交给终端（每帧最多调用一次）。
  final void Function(String text) onWrite;

  /// @brief 通知界面刷新（与 [onWrite] 成对，每帧最多一次）。
  final void Function() onChanged;

  /// @brief 单帧最多写多少个 UTF-16 单元（硬上限），超出部分留到下一帧。
  ///
  /// 真正每次用多少由 [targetFlushDuration] 自适应决定，这里只是天花板。
  final int maxBytesPerFlush;

  /// @brief 单帧最小切片：再慢的设备也要保证每次至少推进这么多，避免永远排不空。
  final int minBytesPerFlush;

  /// @brief 单次写入的目标耗时。
  ///
  /// 慢设备（或超长行、大回滚缓冲）上 `terminal.write` 会变贵，固定字节数会让
  /// 每帧耗时爆掉；这里改成按**实测耗时**调节下一次的切片大小 —— 一帧最多花
  /// 约 [targetFlushDuration]，剩下的下一帧再排（背压，不丢数据）。
  final Duration targetFlushDuration;

  /// @brief 当前自适应切片长度（UTF-16 单元）。
  int get currentSliceLength => _sliceLength;
  int _sliceLength;

  /// @brief 排空调度器。
  final void Function(void Function() flush) _scheduler;

  /// @brief 待写缓冲。用 [StringBuffer] 累积，避免大量小块反复拼接。
  final StringBuffer _pending = StringBuffer();

  /// @brief 是否已经挂了一次排空（同一帧内只挂一次）。
  bool _scheduled = false;

  /// @brief 累计真正写出终端了多少次（等于 [onChanged] 次数）。
  int get flushCount => _flushCount;
  int _flushCount = 0;

  /// @brief 单次写出的最大长度，用于回归断言"没有一次性写爆一帧"。
  int get maxFlushLength => _maxFlushLength;
  int _maxFlushLength = 0;

  /// @brief 还积压着多少字符没写出去。
  int get pendingLength => _pending.length;

  /// @brief 是否既没有积压也没有待执行的排空。
  bool get isIdle => _pending.isEmpty && !_scheduled;

  /// @brief 追加一段远端输出。
  ///
  /// 只登记 + 挂一次排空，不做任何渲染工作：调用方（SSH 流监听）因此可以
  /// 全速消费网络数据，不会被渲染拖慢。
  void add(String data) {
    if (data.isEmpty) return;
    _pending.write(data);
    if (_scheduled) return;
    _scheduled = true;
    _scheduler(_drain);
  }

  /// @brief 立即同步排空（用于会话结束/dispose 前把尾巴写完）。
  void flushNow() {
    _scheduled = false;
    while (_pending.isNotEmpty) {
      _drain();
    }
  }

  /// @brief 丢弃积压（会话失败、不再需要渲染时用）。
  void clear() {
    _pending.clear();
    _scheduled = false;
  }

  /// @brief 一次排空：最多取 [maxBytesPerFlush]，写完再继续挂下一帧。
  void _drain() {
    _scheduled = false;
    if (_pending.isEmpty) return;

    final text = _pending.toString();
    _pending.clear();

    var cut = text.length <= _sliceLength ? text.length : _sliceLength;
    // 不允许把代理对砍成两半：切点落在高代理之后就把切点往前挪一位。
    if (cut < text.length && cut > 0) {
      final unit = text.codeUnitAt(cut - 1);
      if (unit >= 0xD800 && unit <= 0xDBFF) cut -= 1;
    }
    if (cut <= 0) {
      // 容量小到切不下一个完整字符（只会出现在极端配置里）：整段写出，
      // 既不丢字符，也不会自递归卡死。
      cut = text.length;
    }

    final slice = text.substring(0, cut);
    if (cut < text.length) _pending.write(text.substring(cut));

    if (slice.length > _maxFlushLength) _maxFlushLength = slice.length;
    final watch = Stopwatch()..start();
    onWrite(slice);
    onChanged();
    watch.stop();
    _flushCount++;
    _adaptSlice(watch.elapsed);

    if (_pending.isNotEmpty) {
      _scheduled = true;
      _scheduler(_drain);
    }
  }

  /// @brief 根据上一次写入的实际耗时调节下一次的切片大小。
  ///
  /// 超预算 → 减半（不低于 [minBytesPerFlush]）；只用掉预算的一半以内 → 放大
  /// 50%（不超过 [maxBytesPerFlush]）。这样"每帧工作量"会自动贴着设备能力，
  /// 慢机不会一帧卡几百毫秒，快机也不会被切得过碎。
  void _adaptSlice(Duration took) {
    if (took > targetFlushDuration) {
      final next = _sliceLength ~/ 2;
      _sliceLength = next < minBytesPerFlush ? minBytesPerFlush : next;
      return;
    }
    if (took * 2 < targetFlushDuration) {
      final next = (_sliceLength * 3) ~/ 2;
      _sliceLength = next > maxBytesPerFlush ? maxBytesPerFlush : next;
    }
  }

  /// @brief 默认调度：下一帧（Flutter 的 post-frame 回调，并主动请求一帧）。
  static void _scheduleNextFrame(void Function() flush) {
    final binding = SchedulerBinding.instance;
    binding.addPostFrameCallback((_) => flush());
    binding.scheduleFrame();
  }
}
