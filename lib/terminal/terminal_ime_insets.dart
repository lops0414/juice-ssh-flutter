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
/// `viewInsets.bottom`（真机日志：`5.3 → 336`）。如果跟着它布局，键盘动画期间就会
/// 每帧变一次网格 —— 每变一次一个 `window-change`，远端 zsh 就把提示符重画一次。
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
/// 这里的处理是：等这次动画自己停下来（[coldSettleDelay] 内不再变化），把稳定值
/// 当作终值应用**并立刻持久化**。代价只是"第一次弹键盘"那一次键位条多遮 140ms
/// 左右；收益是它仍然只产生 **1 次** resize / **1 个** `window-change`
/// （比"先按首帧的 5.3dp 算一次、再按 336 改一次"更接近原版）。
///
/// 这段"等稳定"只作用于**冷启动那一次**，正常路径完全不经过它 —— 它不是
/// 尺寸防抖，网格从来不靠它。
class TerminalImeInsets {
  /// @brief 构造。
  ///
  /// [readCached] / [saveCached] 由页面注入（底层是 `config` 表），
  /// 这样这个类可以脱离 Flutter 单独测。
  TerminalImeInsets({
    required this.readCached,
    required this.saveCached,
  });

  /// @brief 读上一次稳定高度（逻辑像素），没有返回 null。
  final int? Function({required bool landscape}) readCached;

  /// @brief 持久化稳定高度（逻辑像素）。
  final void Function({required bool landscape, required int height}) saveCached;

  /// @brief 冷启动学到终值后回调（页面据此重排一次）。
  VoidCallback? onColdResolved;

  /// @brief 冷启动时等多久认为动画结束。
  static const Duration coldSettleDelay = Duration(milliseconds: 140);

  double _height = 0;
  bool _visible = false;
  bool _predicted = false;
  bool _cold = false;
  double _maxObserved = 0;
  double _lastRaw = 0;
  bool _landscape = false;
  int? _savedHeight;
  Timer? _coldTimer;

  /// @brief 用于几何的键盘终值高度（逻辑像素）；0 = 键盘收起。
  double get height => _height;

  /// @brief 键盘是否（曾经/即将）弹出。
  bool get keyboardUp => _visible || _predicted;

  /// @brief 最近一帧观测到的原始 `viewInsets.bottom`（诊断用）。
  double get lastRaw => _lastRaw;

  /// @brief 是否处于"没有缓存、正在等动画停下"的冷路径。
  bool get isCold => _cold;

  /// @brief 诊断用状态串。
  String get debugState => 'ime=${_height.toStringAsFixed(1)} '
      'raw=${_lastRaw.toStringAsFixed(1)} max=${_maxObserved.toStringAsFixed(1)} '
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
    _height = cached.toDouble();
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

    if (landscape != _landscape) {
      _landscape = landscape;
      if (_visible) {
        // 转屏时键盘还开着：新方向的输入法高度是另一个值，重新学一次。
        // 学之前先保持当前值，不要白跳一次 0。
        final cached = readCached(landscape: landscape);
        _maxObserved = raw > 0 ? raw : 0;
        if (cached != null && cached > 0) {
          _savedHeight = cached;
          _height = cached.toDouble();
          _cold = false;
          _cancelColdTimer();
        } else {
          _cold = true;
          _armColdTimer();
        }
      }
    }

    if (raw <= 0) {
      if (_visible) {
        // 键盘收起：把这次学到的终值落盘，然后几何回到"无键盘"。
        final learned = _maxObserved;
        _visible = false;
        _cold = false;
        _cancelColdTimer();
        _maxObserved = 0;
        _save(learned);
        if (_height != 0) _height = 0;
        return _height;
      }
      // 键盘还没弹：**保留预测占位**，不要在这里清成 0。
      // 进终端的第一帧 insets 一定是 0（键盘本来就没弹）；若在这里撤掉预测，
      // 启动就会"先按无键盘建 shell、弹键盘时再改一次"，正好多一个 window-change。
      // 预测真落空由 `cancelPrediction()`（页面 2.5s 兜底）负责。
      return _height;
    }

    if (!_visible) {
      // 键盘从 0 变正：**这一帧就用终值**。
      _visible = true;
      _predicted = false;
      _maxObserved = raw;
      final cached = readCached(landscape: landscape);
      if (cached != null && cached > 0) {
        _cold = false;
        _savedHeight = cached;
        _height = cached.toDouble();
      } else {
        // 没有缓存：只能等动画停下（只此一次）。
        _cold = true;
        _armColdTimer();
      }
      return _height;
    }

    // 已经在"键盘弹出"状态：中间帧一律不参与几何。
    if (raw > _maxObserved) _maxObserved = raw;
    if (_cold) _armColdTimer();
    return _height;
  }

  /// @brief 页面销毁时取消待触发的定时器。
  void dispose() {
    _cancelColdTimer();
    onColdResolved = null;
  }

  /// @brief 键盘收起/页面销毁时把峰值落盘（正常路径的持久化点之一）。
  void persistObserved() {
    final value = (_maxObserved > 0 ? _maxObserved : _height);
    _save(value);
  }

  void _save(double value) {
    final rounded = value.round();
    if (rounded <= 0) return;
    if ((_savedHeight ?? 0) == rounded) return;
    _savedHeight = rounded;
    saveCached(landscape: _landscape, height: rounded);
  }

  void _armColdTimer() {
    _coldTimer?.cancel();
    _coldTimer = Timer(coldSettleDelay, _resolveCold);
  }

  void _cancelColdTimer() {
    _coldTimer?.cancel();
    _coldTimer = null;
  }

  /// @brief 冷路径：动画停下后把峰值当终值应用 + 持久化。
  void _resolveCold() {
    _coldTimer = null;
    if (!_cold || !_visible || _maxObserved <= 0) return;
    _cold = false;
    final value = _maxObserved;
    _save(value);
    if (_height != value) {
      _height = value;
      onColdResolved?.call();
    }
  }
}