import 'dart:async';

import 'package:flutter/widgets.dart';

/// @brief 键盘弹出/收起时的可视区"稳定器"：让动画**第一帧就用终值跳到位**。
///
/// 用户要的语义（原话）："动画一开始就用终值一次性跳到位"。做法是缓存上一次
/// 稳定后的键盘高度（同一台设备基本恒定）：
///
///  * 键盘开始弹出（`viewInsets.bottom` 由 0 变成 > 0）的那一帧，直接用缓存值
///    算出终值并应用 —— 之后 `viewInsets` 再怎么动画，喂给布局的值都不变，
///    所以动画期间**没有任何**重布局/网格变化；
///  * 动画结束到达终值：与已应用值相同 → 什么都不做（幂等）；
///  * 收起同理：`viewInsets` 归 0 的那一帧立刻还原到无键盘布局；
///  * 本次会话第一次弹键盘时还没有缓存，只能先跟随动画，等它停下（[learnDelay]
///    内不再变化）后把终值记住，之后都走缓存。
class StableKeyboardInsets {
  StableKeyboardInsets({this.learnDelay = const Duration(milliseconds: 320)});

  /// 首次弹键盘时"动画停下"的判定时间。
  final Duration learnDelay;

  double _cache = 0;
  double _lastRaw = 0;
  Timer? _learnTimer;

  /// 上一次稳定后的键盘高度；0 表示还没学到。
  double get cached => _cache;

  /// 把系统给的 [raw]（`MediaQuery.viewInsets.bottom`）映射成本帧就该生效的高度。
  ///
  /// * 有缓存：`raw > 0` 的第一帧就返回终值，动画期间恒定；
  /// * 无缓存（本次会话第一次弹键盘）：动画期间**保持 0**（布局不动、网格一次都
  ///   不改），等它停下（[learnDelay] 内不再变化）后记住并回调 [onLearned]，
  ///   由调用方 `setState` 一次性跳到终值 —— 一次键盘弹出只产生 **1 次**网格变化，
  ///   而不是逐帧 11~12 次；
  /// * `raw <= 0`（收起）：同一帧返回 0。
  double resolve(double raw, {void Function()? onLearned}) {
    _learnTimer?.cancel();
    _learnTimer = null;

    if (raw <= 0) {
      // 收起：同一帧就还原，不跟动画。缓存保留，下次弹起第一帧就到终值。
      _lastRaw = 0;
      return 0;
    }

    _lastRaw = raw;
    // 动画停下那一刻校正一次缓存：
    //  * 有缓存且与终值相同 → 不回调（布局完全不动，幂等）；
    //  * 换了输入法 / 横竖屏导致键盘高度不同 → 补一次真实高度（否则键位条会
    //    错位：缓存偏小就被键盘盖住，偏大就在键位条下面留一条空隙）。
    _learnTimer = Timer(learnDelay, () {
      final value = _lastRaw;
      if (value <= 0) return;
      final changed = (value - _cache).abs() > 0.5;
      _cache = value;
      if (changed) onLearned?.call();
    });
    return _cache;
  }

  /// 会话结束/尺寸变化时丢弃缓存。
  void reset() {
    _learnTimer?.cancel();
    _learnTimer = null;
    _cache = 0;
    _lastRaw = 0;
  }
}

/// @brief 输入法"显示"去重：一次用户动作只允许 `TextInput.show` 一次。
///
/// 终端页原来的 `_showSoftKeyboard` 为了修"键盘弹着但打不进字"，在拿到焦点后
/// 又补了一次 `requestFocus()` + `TextInput.show`，两次相隔 600ms，真机上就是
/// 键盘"弹两次"（`mInputShown` false→true→false→true）。这里按时间窗 + 可见性
/// 去重，并记录真正 show 的次数用于诊断。
class KeyboardShowGuard {
  KeyboardShowGuard({this.suppress = const Duration(milliseconds: 1500)});

  /// 这段时间内的重复请求一律忽略（用户在键盘已弹出时再点输入法/键位条）。
  final Duration suppress;

  DateTime? _lastRequest;
  int _count = 0;

  /// 真正调用过 `TextInput.show` 的次数。
  int get count => _count;

  /// 本次请求是否应该执行。
  bool allow({bool alreadyVisible = false}) {
    if (alreadyVisible) return false;
    final last = _lastRequest;
    if (last != null && DateTime.now().difference(last) < suppress) {
      return false;
    }
    _lastRequest = DateTime.now();
    return true;
  }

  /// 记一次真正的 `TextInput.show`。
  void markShown() => _count++;

  void reset() {
    _lastRequest = null;
    _count = 0;
  }
}

/// @brief 启动时的网格预测：记住上一次稳定后的行列数，建 shell 时直接用。
///
/// 连接不再等"布局稳定"（那会让进终端明显变慢），而是拿上一次的稳定尺寸
/// 立刻建 PTY；真机上同一台设备同一方向的行列数基本不变，所以通常
/// **0 次** `window-change`；万一不同，首帧落定时补 1 次。
class StartupGridCache {
  /// 进程内共享：一次会话落定后，下一次连接直接用它预测。
  static final StartupGridCache instance = StartupGridCache();

  int columns = 80;
  int rows = 25;

  /// 是否已经有可信的历史尺寸（至少成功落定过一次）。
  bool primed = false;

  void remember(int cols, int rows) {
    if (cols < 20 || rows < 5) return;
    columns = cols;
    this.rows = rows;
    primed = true;
  }
}

/// @brief 全应用级的"稳定键盘可视区"包装：Scaffold 看到的是**终值**。
///
/// 键盘弹起/收起的动画期间，这里始终只给出"终值"（见 [StableKeyboardInsets]），
/// 所以 `Scaffold(resizeToAvoidBottomInset: true)` 会把 body 一次性缩到位：
/// body 里的键位条一起让到键盘正上方，网格也只变一次。
class StableInsets extends StatefulWidget {
  const StableInsets({super.key, required this.child, this.controller});

  final Widget child;

  /// 注入自己的实例（测试用）；不传则内部自建。
  final StableKeyboardInsets? controller;

  /// 诊断用：**原生**（未稳定化）的 `viewInsets.bottom`，供页面把
  /// "键位条底边 <= 键盘上沿（screenH - ime）"打进日志做证明。
  static double debugRawInset = 0;

  @override
  State<StableInsets> createState() => _StableInsetsState();
}

class _StableInsetsState extends State<StableInsets> {
  late final StableKeyboardInsets _insets =
      widget.controller ?? StableKeyboardInsets();

  Size? _lastSize;

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    // 尺寸（含横竖屏）变了：输入法高度会跟着变，旧缓存不可信，丢掉重新学。
    if (_lastSize != null && _lastSize != mq.size) _insets.reset();
    _lastSize = mq.size;
    final raw = mq.viewInsets.bottom;
    StableInsets.debugRawInset = raw;
    final effective = _insets.resolve(raw, onLearned: () {
      if (mounted) setState(() {});
    });
    // 注意：无论相等与否都包一层，避免树形变化导致子树重建。
    return MediaQuery(
      data: mq.copyWith(viewInsets: mq.viewInsets.copyWith(bottom: effective)),
      child: widget.child,
    );
  }

  @override
  void dispose() {
    // 别把"学习键盘高度"的定时器留到树被销毁之后（测试里会报挂起的定时器）。
    _insets.reset();
    super.dispose();
  }
}
