import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:xterm/xterm.dart';

/// @brief 只在尺寸**稳定之后**重排一次的终端。
///
/// ## 为什么要这个类
///
/// xterm 的 `TerminalView` 在布局里直接调 `Terminal.resize`（`render.dart`
/// `_resizeTerminalIfNeeded`），而 `Buffer.resize` 在宽度变化时会 **reflow**
/// （合并被折行的逻辑行、再按新宽度重折）。转屏动画期间视口尺寸连续变化约 30 次
/// （真机 `resize_diag.log`：`51x53 → 51x48 → … → 106x1 → 106x17 → 51x48 → …`），
/// 于是每次变化都重排一次、并把每一次中间尺寸都发给远端 PTY：
///
///  * 中间尺寸里有 `106x1` 这种退化值：`Buffer.resize` 的高度收缩分支会
///    `lines.pop()` 掉底部行，内容真的被删；
///  * 三十次 `SIGWINCH` 让远端 shell 反复重绘提示符，本地网格又与远端对不齐，
///    历史行被后续输出覆盖。
///
/// 这两条正是历史上"转屏吞内容"的来源（见提交 `ab215e6` / `da2ff17`）。当时
/// 的修法是把 `reflowEnabled` 整个关掉 —— 吞字没有了，但代价是转屏后内容再也
/// 不按新宽度折行，与原版 JuiceSSH 不一致（原版转屏后会重排）。
///
/// ## 做法
///
/// 保留 `reflowEnabled: true`，只把"什么时候 resize"挪到尺寸稳定之后：
///
///  * 视图尺寸每次变化仍然会调进来（`TerminalView` 的自动 resize 不用改）；
///  * 宽 < [minColumns] 或 高 < [minRows] 的退化尺寸**直接忽略**，终端保持上一个
///    完好尺寸，中间尺寸不会把缓冲区搞坏；
///  * 其余尺寸记成"待生效"，[settleDelay] 内又来了新尺寸就继续等；
///    定时器到期才真正 `super.resize` —— 一次旋转因此**只发生一次 reflow**，
///    远端 PTY 也**只收到一次** `window-change`（`onResize` 由 `super.resize`
///    触发，网格与 PTY 天然一致）；
///  * 首帧（还没有过任何一次 resize）立即生效：连接画面里的横幅必须按真实行列
///    数写进缓冲区，晚了就会被按 80x24 写进去再重排。
///
/// 之所以不自己算滚动偏移、不 `buffer.lines.pop()`：历史上那样试过，导致
/// "不滚到最后一行"。这里只是把 resize 推迟到稳定尺寸，缓冲区语义完全由 xterm
/// 自己负责。
class ReflowOnSettleTerminal extends Terminal {
  /// @brief @param settleDelay 尺寸稳定多久之后才真正 resize。
  ///
  /// 转屏动画每帧都会改尺寸，取 160ms 足以跨过动画尾帧（动画本身约 300ms，
  /// 但最后一帧之后不会再有变化），又不会让用户感觉到延迟。
  ReflowOnSettleTerminal({
    super.maxLines,
    super.platform,
    super.onOutput,
    super.onResize,
    super.onBell,
    super.onTitleChange,
    this.settleDelay = const Duration(milliseconds: 160),
    this.minColumns = 20,
    this.minRows = 5,
  }) : super(
          // 要重排（用户实测：原版转屏后按新宽度重新折行）。
          reflowEnabled: true,
        );

  /// @brief 尺寸稳定多久之后才真正 resize。
  final Duration settleDelay;

  /// @brief 低于这个列数的尺寸视为转屏动画里的退化值，直接忽略。
  final int minColumns;

  /// @brief 低于这个行数的尺寸视为转屏动画里的退化值，直接忽略。
  final int minRows;

  /// @brief 待生效的目标尺寸；没有待生效尺寸时为 null。
  int? _pendingWidth;
  int? _pendingHeight;
  int? _pendingPixelWidth;
  int? _pendingPixelHeight;

  /// @brief 等待尺寸稳定的定时器。
  Timer? _settleTimer;

  /// @brief 是否已经真正 resize 过至少一次（首帧要立即生效）。
  bool _sizedOnce = false;

  /// @brief 是否有一个还没生效的 resize。
  bool get hasPendingResize => _pendingWidth != null;

  @override
  void resize(
    int newWidth,
    int newHeight, [
    int? pixelWidth,
    int? pixelHeight,
  ]) {
    // 退化尺寸（转屏动画里的 106x1、51x2 …）：保持上一个完好尺寸，
    // 既不重排也不通知远端，避免 `Buffer.resize` 的收缩分支 pop 掉内容。
    if (newWidth < minColumns || newHeight < minRows) {
      return;
    }

    // 和当前尺寸一模一样：不用重排，也别再给远端发一次 window-change。
    // （像素尺寸可能变了，但行列没变就没有重排的必要。）
    final sameAsCurrent = _sizedOnce &&
        newWidth == viewWidth &&
        newHeight == viewHeight;
    if (sameAsCurrent) {
      _pendingWidth = null;
      _pendingHeight = null;
      _pendingPixelWidth = null;
      _pendingPixelHeight = null;
      _settleTimer?.cancel();
      _settleTimer = null;
      return;
    }

    _pendingWidth = newWidth;
    _pendingHeight = newHeight;
    _pendingPixelWidth = pixelWidth;
    _pendingPixelHeight = pixelHeight;

    // 首帧：连接画面已经摆好、横幅马上要写进来，必须立刻拿到真实行列数。
    if (!_sizedOnce) {
      _applyPendingResize();
      return;
    }

    // 之后的每次变化都只是"候选尺寸"：等动画停下来再算数。
    _settleTimer?.cancel();
    _settleTimer = Timer(settleDelay, _applyPendingResize);
  }

  /// @brief 把待生效尺寸真正应用到终端（尺寸稳定、或首帧、或测试主动 flush）。
  @visibleForTesting
  void flushPendingResize() => _applyPendingResize();

  /// @brief 应用待生效尺寸；尺寸没变时什么都不做。
  void _applyPendingResize() {
    _settleTimer?.cancel();
    _settleTimer = null;

    final width = _pendingWidth;
    final height = _pendingHeight;
    if (width == null || height == null) return;

    final pixelWidth = _pendingPixelWidth;
    final pixelHeight = _pendingPixelHeight;
    _pendingWidth = null;
    _pendingHeight = null;
    _pendingPixelWidth = null;
    _pendingPixelHeight = null;

    if (_sizedOnce && width == viewWidth && height == viewHeight) return;

    _sizedOnce = true;
    super.resize(width, height, pixelWidth, pixelHeight);

    // `Terminal.resize` 自己不会通知监听者（只有 `write` 会），而
    // `RenderTerminal` 正是靠 `notifyListeners` 才重新布局/重绘。
    // 少了这一下，远端不出声时画面会一直停在旧网格上。
    notifyListeners();
  }

  /// @brief 取消尚未生效的 resize（xterm 的 `Terminal` 没有 `dispose`）。
  ///
  /// 会话销毁时调用：免得定时器在会话已经拆掉之后又把尺寸发给远端 PTY。
  void cancelPendingResize() {
    _settleTimer?.cancel();
    _settleTimer = null;
    _pendingWidth = null;
    _pendingHeight = null;
    _pendingPixelWidth = null;
    _pendingPixelHeight = null;
  }
}
