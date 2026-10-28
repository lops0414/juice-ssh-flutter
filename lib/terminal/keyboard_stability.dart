import 'dart:async';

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
  double resolve(double raw) {
    _learnTimer?.cancel();
    _learnTimer = null;

    if (raw <= 0) {
      // 收起：同一帧就还原，不跟动画。
      _lastRaw = 0;
      return 0;
    }

    _lastRaw = raw;
    if (_cache <= 0) {
      // 首次弹键盘：还没有终值可跳，先跟随动画，停下后记住。
      _learnTimer = Timer(learnDelay, () => _cache = _lastRaw);
      return raw;
    }
    // 有缓存：第一帧就跳到终值，动画期间不再变化。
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
