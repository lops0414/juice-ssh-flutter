import 'dart:async';
import 'dart:math' as math;

import '../app/settings_controller.dart';
import 'reflow_diag.dart';

/// @brief 软键盘的**终值高度**几何（横竖屏分开、0.1dp 落盘）。
///
/// 为什么需要这个类：Flutter 即使 `targetSdk=29` 也会把 `viewInsets.bottom`
/// **逐帧插值**（实测 `14.5 → 144.8 → … → 336.0 → 312.4`），而原版是
/// `adjustResize + targetSdk=29`，系统只给一次终值。若每帧都按 insets 重算几何，
/// 一次键盘弹出就会产生十几次 `Terminal.resize`，远端 shell 收到十几次
/// `SIGWINCH`，于是提示符被重画十几次 —— 这就是用户看到的"多出来几行提示符"。
///
/// 所以这里的策略是：
/// * **布局只用终值**：有缓存时第一帧就直接用缓存值，键盘动画期间几何恒定；
/// * **动画中间帧只记录不参与几何**：`update` 只在"0 ↔ 正"跃迁或转屏时改终值；
/// * **无缓存时允许一次性稳定补偿**：第一帧用当时的 insets，等相邻两帧不再变化
///   （动画结束）再补一次，并落盘。只补一次，绝不逐帧跟随；
/// * **视觉跟手**：见 [visualShift]，键位条/终端盒子整体随当前 insets 位移，
///   布局本身不动 —— 于是既有"只有 1 次 resize"，又不会瞬移。
class ImeGeometry {
  /// @brief 私有构造。
  const ImeGeometry._();

  /// @brief 竖屏键盘终值（0.1dp）的持久化键。
  static const String keyPortrait = 'terminal:ime_height_x10_portrait';

  /// @brief 横屏键盘终值（0.1dp）的持久化键。
  static const String keyLandscape = 'terminal:ime_height_x10_landscape';

  /// @brief 相邻两帧差值小于它就算"动画已停"（逻辑像素）。
  static const double stableEpsilon = 0.05;

  /// @brief 终值与实际高度的容差；超过它才值得为纠错再 resize 一次。
  static const double _correctionTolerance = 1.0;

  /// @brief 当前布局使用的键盘终值（逻辑像素）。
  static double _active = 0;

  /// @brief `_active` 对应的方向。
  static bool _activeLandscape = false;

  /// @brief 上一帧的原始 insets。
  static double _lastRaw = 0;

  /// @brief 上一帧 insets 是否为正（用于识别 `0 → 正` 跃迁）。
  static bool _positive = false;

  /// @brief 本次会话是否**曾经**见过正 insets（= 键盘真的出现过）。
  ///
  /// 用来区分两件长得一样的事：
  /// * 启动第一帧 `insets == 0`、但从没见键盘 → 应当**预测**缓存值；
  /// * 键盘显示中用户按返回键/手势收起 → `insets == 0` 且见过键盘 → 应当
  ///   把几何**清零**。少这个标志时，第二种情况会继续预留一整块键盘高度的
  ///   空白（用户报的"键位条下面有空条"，实测高度 237.3dp）。
  static bool _seenPositive = false;

  /// @brief 连续多少帧原始 insets 保持不变（结算判据，≥3 才允许补偿）。
  static int _stableFrames = 0;

  /// @brief 本次"键盘显示"阶段已经补偿过几次（上限 1）。
  static int _corrections = 0;

  /// @brief 是否还需要下一帧再检查一次（键盘动画尚未结算）。
  ///
  /// 为什么需要它：Flutter 的 insets 动画在引擎侧逐帧推进，**动画结束的那一刻
  /// 不一定还会再触发一次 build**。没有这个标志的话，"相邻两帧相同"这个稳定
  /// 判据可能永远等不到那一帧，无缓存时就永远结算不了（实测正是如此：键盘
  /// 真实高度 451dp，布局却停在第一帧的 191dp，键位条被键盘整个盖住）。
  ///
  /// 页面在 build 里看到它为 true 就排一个 post-frame 的 `setState`，
  /// 于是每一帧都重新读一次 insets，直到结算完成。这不是"等一会儿"：
  /// 它跟帧推进、不设任何时长，结算完立刻停。
  static bool needsFollowUp = false;

  /// @brief 读某方向的缓存终值；没有缓存返回 0。
  static double cached({required bool landscape}) {
    final x10 = _readX10(landscape);
    return x10 <= 0 ? 0 : x10 / 10.0;
  }

  /// @brief 当前布局使用的终值（上一个 [update] 的结果）。
  static double get active => _active;

  /// @brief 读持久化值（0.1dp 整数）；读不到当 0。
  static int _readX10(bool landscape) {
    try {
      return SettingsController.instance.intOf(
        landscape ? keyLandscape : keyPortrait,
        fallback: 0,
      );
    } catch (_) {
      // SettingsController 尚未初始化（单测/极端启动路径）：当作没有缓存。
      return 0;
    }
  }

  /// @brief 把某方向的终值按 0.1dp 落盘（异步，不阻塞任何东西）。
  static void _writeX10(bool landscape, double value) {
    final x10 = (value * 10).round();
    if (x10 <= 0) return;
    if (_readX10(landscape) == x10) return;
    try {
      unawaited(
        SettingsController.instance.setInt(
          landscape ? keyLandscape : keyPortrait,
          x10,
        ),
      );
    } catch (_) {
      // 落盘失败不影响本次会话的几何。
    }
  }

  /// @brief 每帧调用一次：喂入原始 insets，返回**布局应当使用的终值**。
  ///
  /// [raw] 是 `MediaQuery.viewInsets.bottom`（逐帧动画值）；
  /// [landscape] 是当前方向；[keyboardExpected] 表示"这个会话预计会弹软键盘"
  /// （已连接/连接中）。启动时 insets 还是 0，但只要有缓存值就按缓存布局，
  /// 于是键盘真正弹出时**不需要再改几何**（0 次额外 window-change）。
  static double update({
    required double raw,
    required bool landscape,
    required bool keyboardExpected,
  }) {
    final cachedValue = cached(landscape: landscape);
    final positive = raw > 1.0;

    // 键盘不在显示：布局用 0（终端占满可用高度）。缓存保留，供下次弹出预测。
    if (!positive) {
      // **转屏瞬间的 insets 归零不是"用户收起键盘"**：Android 在配置变化时
      // 会先收掉 IME、转屏完成后再弹回来（实测竖→横：insets 归零 → 1.3s 后
      // 又回到 237dp）。若这时把几何归零，就会多出一次 resize（行数 29→5），
      // 用户看到的是"键盘闪一下 + 多一个提示符"。
      //
      // 判据：方向变了、且上一帧键盘是显示着的 → 保持键盘显示态，几何用
      // 新方向的缓存。**新方向没有缓存时用 0（满屏），绝不沿用旧方向的值**：
      // 竖屏 312.4 放到横屏里（411.4dp 高）会把终端压成 4 行 —— 那是退化网格。
      if (landscape != _activeLandscape && _positive) {
        _activeLandscape = landscape;
        _active = cachedValue;
        _lastRaw = raw;
        _corrections = 0;
        _stableFrames = 0;
        needsFollowUp = cachedValue <= 0;
        ReflowDiag.log(
          'ime[rotate] cached=${cachedValue.toStringAsFixed(1)} '
          'hold=${_active.toStringAsFixed(1)}',
        );
        return _active;
      }
      final predicted =
          (keyboardExpected && !_seenPositive) ? cachedValue : 0.0;
      if (predicted != _active || landscape != _activeLandscape) {
        _active = predicted;
        _activeLandscape = landscape;
        _lastRaw = raw;
        _positive = false;
        _corrections = 0;
        _stableFrames = 0;
        ReflowDiag.log(
          'ime[hidden] cached=${cachedValue.toStringAsFixed(1)} '
          'predicted=${predicted.toStringAsFixed(1)}',
        );
      }
      needsFollowUp = false;
      return _active;
    }

    // 到这里说明这一帧的 insets 确实是正的：从此 insets 归零一律按"键盘收起"处理。
    _seenPositive = true;

    // 0 → 正跃迁，或方向变了：**第一帧就跳到终值**。
    if (!_positive || landscape != _activeLandscape) {
      _positive = true;
      _activeLandscape = landscape;
      // 有缓存就用缓存（第一帧即终值，键盘弹出时不需要再改几何）；
      // 没缓存就**先按 0**（不猜中间帧的值：拿 191dp 当终值会让键位条下面
      // 空出一条 260dp 的空白），等动画停下再一次性补到真实高度。
      _active = cachedValue;
      _lastRaw = raw;
      _corrections = 0;
      _stableFrames = 0;
      needsFollowUp = true;
      ReflowDiag.log(
        'ime[rise] raw=${raw.toStringAsFixed(1)} '
        'cached=${cachedValue.toStringAsFixed(1)} '
        'target=${_active.toStringAsFixed(1)}',
      );
      return _active;
    }

    // 动画已停才结算：中间帧一律不参与几何。
    //
    // 判据是**连续 3 帧取值相同**，不是"相邻两帧相同"。原因：Hacker's Keyboard
    // 收起前会先过冲到 336.4dp 并停留 2 帧（真实终值是 312.4dp），两帧判据会把
    // 这个过冲当成终值补偿一次 —— 实测于是多出一个 `window-change grid=87x43`
    // （45-2 行），还把 336.4 写进了持久化缓存。三帧判据能滤掉这种瞬时过冲。
    final stable = (raw - _lastRaw).abs() < stableEpsilon;
    _stableFrames = stable ? _stableFrames + 1 : 0;
    if (_stableFrames >= 3 &&
        _corrections == 0 &&
        (raw - _active).abs() > _correctionTolerance) {
      // 缓存缺失，或缓存与真实高度不符：这里是**唯一**允许补一次的地方。
      ReflowDiag.log(
        'ime[settle] raw=${raw.toStringAsFixed(1)} '
        'target=${_active.toStringAsFixed(1)} frames=$_stableFrames -> correct',
      );
      _active = raw;
      _corrections = 1;
      _writeX10(landscape, raw);
      needsFollowUp = false;
    } else {
      needsFollowUp = _corrections == 0 && _stableFrames < 3;
    }
    _lastRaw = raw;
    return _active;
  }

  /// @brief 视觉位移量：让盒子底边贴住**当前**键盘上沿。
  ///
  /// 布局按终值（[active]）算，静止时位移为 0；键盘动画期间 `raw < 终值`，
  /// 盒子整体下移 `终值 - raw`，于是键位条始终贴在键盘上沿 —— 平滑跟手，
  /// 而网格/缓冲一次都没动过。
  static double visualShift(double raw) {
    if (_active <= 0 || raw <= 0) return 0;
    return math.max(0, _active - raw);
  }

  /// @brief 测试/诊断用：把内部状态清空（等同于"刚进终端"）。
  static void reset() {
    _active = 0;
    _activeLandscape = false;
    _lastRaw = 0;
    _positive = false;
    _seenPositive = false;
    _corrections = 0;
    _stableFrames = 0;
    needsFollowUp = false;
  }
}
