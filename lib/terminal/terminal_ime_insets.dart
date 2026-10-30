import 'dart:async';

import 'package:flutter/foundation.dart';

/// @brief "键盘终值高度"模型 —— v2 的核心语义：**永远只用终值，绝不处理中间帧**。
///
/// ## 背景
///
/// 原版 `com.sonelli.juicessh` 的 `TerminalEmulatorActivity` 是
/// `windowSoftInputMode="adjustResize"` + `targetSdk=29`，Android 给它的键盘 inset
/// 是 **legacy 语义：一次到位**，所以它的 `TerminalView.onSizeChanged` 只被调用
/// 一次，PTY 只收到一个 `window-change`。
///
/// 我们这个 Flutter 宿主（同样 `targetSdk=29`）拿到的却是**逐帧插值**的
/// `viewInsets.bottom`（实测 `0.4 → 252.6 → 310.1 → 334.1 → 312.4`）。如果跟着它
/// 布局，键盘动画期间就会每帧变一次网格 —— 每变一次一个 `window-change`，远端 zsh
/// 就把提示符重画一次。
///
/// 所以这里把"键盘高度"变成一个**只在跃迁时改变的量**：
///
/// * 键盘从 `0` 变正的那一帧 → 直接用**终值**（缓存的上一次稳定高度）算几何，
///   之后动画期间无论 `viewInsets` 是 40 还是 300，几何**恒定**；
/// * 键盘收起（回到 `0`）→ 几何回到"无键盘"，一次；
/// * 终值从哪来：`config` 表里持久化的上一次稳定高度（按横竖屏分开存）——
///   横竖屏的输入法高度差很多，共用一个值会让每次转屏都错一次。
///
/// ## 没有缓存时（全新安装的第一次弹键盘）
///
/// 此时**没有任何信号**能提前知道这个输入法有多高（Android 只给插值中的 insets）。
/// 这里的处理是：等这次动画自己停下来（[coldSettleDelay] 内不再变化），把那个时刻的
/// **raw**（= 动画终点）当作终值应用**并立刻持久化**。代价只是"第一次弹键盘"那一次
/// 键位条多遮 140ms 左右；收益是它仍然只产生 **1 次** resize / **1 个**
/// `window-change`（比"先按首帧的 5.3dp 算一次、再按 336 改一次"更接近原版）。
///
/// 这段"等稳定"只作用于**冷启动那一次**，正常路径完全不经过它 —— 它不是
/// 尺寸防抖，网格从来不靠它。
///
/// ## 为什么不能用"峰值"（第 361 轮修掉的 bug）
///
/// 实测序列 `raw=14.5 → 144.8 → … → **336.0（峰值）** → **312.4（稳定）**`：
/// Android 的 IME 动画会先冲过头再回落。旧实现把 `_maxObserved`（336.0）当终值，
/// 于是几何按 336 算 `grid=87x38`，比真实可用高度（`890.3 − 70 − 312.4 = 507.9`）
/// 少了 23.6dp —— 用户看到的就是"键盘上方多出一条空白"。
/// **峰值不是终值**：动画停下那一刻的 raw 才是。
class TerminalImeInsets {
  /// @brief 构造。
  ///
  /// [readCached] / [saveCached] 由页面注入（底层是 `config` 表），
  /// 这样这个类可以脱离 Flutter 单独测。
  TerminalImeInsets({
    required this.readCached,
    required this.saveCached,
    this.probeImeVisible,
  });

  /// @brief 读上一次稳定高度（逻辑像素，含 0.1 精度），没有返回 null。
  final double? Function({required bool landscape}) readCached;

  /// @brief 持久化稳定高度（逻辑像素，含 0.1 精度）。
  final void Function({required bool landscape, required double height}) saveCached;

  /// @brief 探针："输入法**此刻**真的可见吗"（= `dumpsys input_method` 的 `mInputShown`）。
  ///
  /// `viewInsets` 在过渡期不可信：实测进入终端那一刻会抖成
  /// `336.4 → 262.5 → 14.5 → 193.9 → 288.4 → 336.0 → 312.4`。
  /// 那个 `14.5` 如果被当成"键盘收起"，几何就会先改成无键盘、下一帧又改回来
  /// —— 一次进终端白改两次网格（= 两个多余 `window-change`，重复提示符）。
  /// 所以"收起"这个动作必须问系统，而不是看 insets。null = 通道不可用（按收起处理）。
  final Future<bool?> Function()? probeImeVisible;

  /// @brief 学到/校正终值后回调（页面据此重排一次）。
  VoidCallback? onColdResolved;

  /// @brief 冷启动时等多久认为动画结束。
  static const Duration coldSettleDelay = Duration(milliseconds: 140);

  /// @brief 认为"键盘确实弹出"的最小 insets（逻辑像素）。
  ///
  /// 实测启动日志里有一帧 `viewInsets.bottom = 7.2`（随后 4.2、0.0），键盘其实
  /// 还没弹。任何 `raw > 0` 都当成"键盘从 0 变正"的话，就会先用缓存算一次网格、
  /// 下一帧 raw 回 0 又按"收起"改回无键盘网格，还把这个假终值落盘。
  ///
  /// 20dp 以下只可能是系统栏抖动/动画残帧（真实输入法都在 180dp 以上）。
  /// 更"像真的"那种抖动（实测 14.5，接着 75ms 又变回 193.9）由
  /// [probeImeVisible] 兜：几何只认"系统说可见"，不认 insets 归零。
  static const double kImeVisibleMin = 20;

  /// @brief 最近几帧非零 raw，只用于诊断（证明"峰值 ≠ 稳定值"）。
  final List<double> _recent = <double>[];
  static const int _recentCapacity = 4;

  double _height = 0;
  bool _visible = false;
  bool _predicted = false;
  bool _cold = false;

  /// @brief 峰值：**只**进诊断行，绝不参与几何、绝不落盘。
  double _maxObserved = 0;

  /// @brief 上一次确认过的稳定高度（落盘/离开页面时用它）。
  double _settled = 0;
  double _lastRaw = 0;
  bool _landscape = false;

  /// @brief 上一次落盘的高度（0.1dp 精度，用于去重写入）。
  double? _savedHeight;
  Timer? _coldTimer;

  /// @brief 正在向系统确认"输入法是不是真的收起了"（避免重复发起）。
  bool _hideProbePending = false;

  /// @brief 用于几何的键盘终值高度（逻辑像素）；0 = 键盘收起。
  double get height => _height;

  /// @brief 键盘是否（曾经/即将）弹出。
  bool get keyboardUp => _visible || _predicted;

  /// @brief 最近一帧观测到的原始 `viewInsets.bottom`（诊断用）。
  double get lastRaw => _lastRaw;

  /// @brief 是否还在等这次动画停下（诊断用）。
  bool get isCold => _cold;

  /// @brief 诊断用状态串。
  String get debugState => 'ime=${_height.toStringAsFixed(1)} '
      'raw=${_lastRaw.toStringAsFixed(1)} peak=${_maxObserved.toStringAsFixed(1)} '
      'settled=${_settled.toStringAsFixed(1)} '
      'recent=${_recent.map((v) => v.toStringAsFixed(0)).join(',')} '
      'hideProbe=$_hideProbePending '
      'visible=$_visible predicted=$_predicted cold=$_cold';

  /// @brief 进终端时会自动弹键盘，先用缓存值占住位置（预测）。
  ///
  /// 这样建 shell 时用的 `cols/rows` 与首帧真实布局**本来就一致**：启动阶段
  /// 0 个 `window-change`，而不是"先按无键盘建、弹键盘时再改一次"。
  /// 没有缓存时什么都不做（只能等真实 insets）。
  ///
  /// 用途**仅限**网格终值（`cols/rows`、PTY 尺寸）；键位条与终端区的盒子由
  /// `Scaffold(resizeToAvoidBottomInset: true)` 按逐帧实测 insets 摆放，与预测无关。
  /// 首帧 `viewInsets == 0` 时**不要**撤掉预测（键盘还没弹而已），落空由
  /// [cancelPrediction] 负责。
  void predict({required bool landscape}) {
    _landscape = landscape;
    final cached = readCached(landscape: landscape);
    if (cached == null || cached <= 0) return;
    _savedHeight = cached;
    _height = cached;
    _settled = _height;
    _predicted = true;
  }

  /// @brief 预测落空（键盘一直没弹出）：撤掉占位，让终值回到 0。
  ///
  /// 返回是否真的变了（变了才需要重排）。
  bool cancelPrediction() {
    if (!_predicted || _visible) return false;
    _predicted = false;
    if (_height == 0) return false;
    _height = 0;
    return true;
  }

  /// @brief 观测一帧 `viewInsets.bottom`，返回几何应该使用的键盘终值高度。
  ///
  /// **纯函数语义**：同样的输入序列只会得到"跃迁时变化"的输出，动画中间帧
  /// 全都返回同一个值。
  double observe({required bool landscape, required double raw}) {
    _lastRaw = raw;
    // 动画残帧（< kImeVisibleMin）一律按"没弹"处理，避免"弹出→收起"的假跃迁。
    if (raw > 0 && raw < kImeVisibleMin) raw = 0;

    if (landscape != _landscape) {
      _landscape = landscape;
      _recent.clear();
      if (_visible) {
        // 转屏时键盘还开着：新方向的输入法高度是另一个值，重新学一次。
        // 学之前先保持当前值，不要白跳一次 0。
        final cached = readCached(landscape: landscape);
        _maxObserved = raw > 0 ? raw : 0;
        if (cached != null && cached > 0) {
          _savedHeight = cached;
          _height = cached;
          _settled = _height;
          _cold = false;
          _cancelColdTimer();
        } else {
          _cold = true;
          _armColdTimer();
        }
      }
    }

    if (raw <= 0) {
      // insets 消失时先把结算定时器掐掉：否则它可能在"真收起"的确认过程中
      // 用最后一帧残值（14.5）当终值。
      _cancelColdTimer();
      if (_visible) {
        // 键盘**看起来**收起了 —— 但 insets 在过渡期会说谎（实测 14.5 之后 75ms
        // 又变回 193.9，键盘一直开着）。先问系统"输入法现在可见吗"：
        // * 可见 → 刚才那帧是抖动，几何保持键盘终值（什么都不做）；
        // * 不可见 / 通道不可用 → 真收起，走 `_collapse()`。
        final probe = probeImeVisible;
        if (probe != null && !_hideProbePending) {
          _hideProbePending = true;
          unawaited(probe().then((visible) {
            _hideProbePending = false;
            if (!_visible) return;
            if (visible == true) return;
            if (_lastRaw > 0) return; // 期间又弹起来了
            _collapse(notify: true);
          }, onError: (Object _) {
            _hideProbePending = false;
            if (!_visible) return;
            _collapse(notify: true);
          }));
          return _height;
        }
        return _collapse();
      }
      // 键盘还没弹：**保留预测占位**，不要在这里清成 0。
      // 进终端的第一帧 insets 一定是 0（键盘本来就没弹）；若在这里撤掉预测，
      // 启动就会"先按无键盘建 shell、弹键盘时再改一次"，正好多一个 window-change。
      // 预测真落空由 `cancelPrediction()`（页面 2.5s 兜底）负责。
      return _height;
    }

    _recent.add(raw);
    if (_recent.length > _recentCapacity) _recent.removeAt(0);
    if (raw > _maxObserved) _maxObserved = raw;

    // "还停在顶部附近"才挂结算定时器；掉得太多就取消。
    //
    // 两个真实反例决定了这条：
    // * 进入终端那一刻的抖动 `336.4 → 262.5`（掉到 84%）：若不取消，定时器会在
    //   这个停顿处把 262.5 当终值写进缓存 → 下一次启动按 262 预测，又错一次；
    // * 收起动画：raw 从 312 一路往下，中途停顿同样会把 200 写成终值。
    // 反过来"峰值回落"（`336.0 → 312.4`，掉到 93%）必须仍然被接受 —— 那正是
    // bug1 要修的"峰值不是终值"。
    final reference = _height > 0 ? _height : (_maxObserved > 0 ? _maxObserved : raw);
    final atTop = _height <= 0 || raw >= reference * _settleBand;
    if (atTop) {
      _armColdTimer();
    } else {
      _cancelColdTimer();
    }

    if (!_visible) {
      // 键盘从 0 变正：**这一帧就用终值**。
      _visible = true;
      _predicted = false;
      final cached = readCached(landscape: landscape);
      if (cached != null && cached > 0) {
        _cold = false;
        _savedHeight = cached;
        _height = cached;
        _settled = _height;
      } else {
        // 没有缓存：只能等动画停下（只此一次）。
        _cold = true;
      }
      // 两条路径都要等动画停下：有缓存时用它**校正**缓存（输入法换过/旧版本
      // 落盘过峰值的情况），没有缓存时用它**学习**。
      if (atTop || _cold) _armColdTimer();
      return _height;
    }

    // 已经在"键盘弹出"状态：中间帧一律不参与几何。
    return _height;
  }

  /// @brief 真正的"键盘收起"：几何回到无键盘，并把**稳定值**落盘。
  double _collapse({bool notify = false}) {
    final learned = _settled > 0 ? _settled : _stable();
    _visible = false;
    _cold = false;
    _cancelColdTimer();
    _maxObserved = 0;
    _recent.clear();
    _save(learned);
    final changed = _height != 0;
    if (changed) _height = 0;
    if (notify && changed) onColdResolved?.call();
    return _height;
  }

  /// @brief 页面销毁时取消待触发的定时器。
  void dispose() {
    _cancelColdTimer();
    onColdResolved = null;
  }

  /// @brief 键盘收起/页面销毁时把**稳定值**落盘（正常路径的持久化点之一）。
  ///
  /// 旧实现落的是峰值（`_maxObserved`），于是"峰值 336"被写进 `config` 表、
  /// 下一次启动按 336 预测 —— bug 自我延续。现在只落 `_settled`。
  void persistObserved() {
    final value = _settled > 0 ? _settled : (_height > 0 ? _height : _stable());
    _save(value);
  }

  /// @brief 落盘（按 0.1dp 去重）。
  ///
  /// 旧实现 `value.round()` 存整数 dp：实测终值 312.4 被存成 312，下一次启动
  /// `imeTop = 890.3 - 312 = 578.3`，而键位条真实下沿是 577.9 —— 差 0.4dp
  /// （1px）的"键位条没贴住键盘"就是这么来的。
  void _save(double value) {
    if (value <= 0) return;
    final tenths = (value * 10).round();
    if (_savedHeight != null && (_savedHeight! * 10).round() == tenths) return;
    _savedHeight = tenths / 10.0;
    saveCached(landscape: _landscape, height: _savedHeight!);
  }

  void _armColdTimer() {
    _coldTimer?.cancel();
    _coldTimer = Timer(coldSettleDelay, _resolveCold);
  }

  void _cancelColdTimer() {
    _coldTimer?.cancel();
    _coldTimer = null;
  }

  /// @brief 结算允许的"回落带宽"：终值不低于当前高度（或峰值）的 85%。
  ///
  /// 见 `observe()` 里 `atTop` 的注释：83%（262.5/312）是抖动，93%（312.4/336）
  /// 是真正的"峰值回落到稳定值"。
  static const double _settleBand = 0.85;

  /// @brief 动画停下时的"稳定值"：最后一帧 raw。
  ///
  /// 定时器是"140ms 内没有新帧"才触发的，所以此刻 [lastRaw] 就是动画终点
  /// （实测 `336.0 → 312.4`，终点是 312.4）。退路是最近几帧的中位数。
  double _stable() {
    if (_lastRaw > 0) return _lastRaw;
    if (_recent.isEmpty) return _settled;
    final sorted = List<double>.from(_recent)..sort();
    return sorted[sorted.length ~/ 2];
  }

  /// @brief 动画停下后把**稳定值**应用 + 持久化（冷路径学习 / 热路径校正）。
  void _resolveCold() {
    _coldTimer = null;
    if (!_visible) return;
    final value = _stable();
    // 残帧不许当终值：`< kImeVisibleMin` 一律丢弃（否则会把 14 写进缓存）；
    // 掉到当前高度 85% 以下的值也不接受（那是收起动画的中间帧）。
    if (value < kImeVisibleMin) return;
    if (_height > 0 && value < _height * _settleBand) return;
    _cold = false;
    _settled = value;
    _save(value);
    // 0.05dp 阈值：终值必须**精确**进几何。实测缓存是整数 312（旧编码）而终值是
    // 312.4，差 0.4dp 会让 `imeTop` 比键盘真实上沿多 0.4dp（键位条与键盘之间
    // 露 1px，`keybarReal bottom == imeTop` 就永远不成立）。行数不变时这次修正
    // 不会发 window-change（`TerminalGridBinding` 只按 cols/rows 判变化）。
    if ((_height - value).abs() >= 0.05) {
      _height = value;
      onColdResolved?.call();
    }
  }
}
