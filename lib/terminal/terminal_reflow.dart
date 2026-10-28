import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:xterm/xterm.dart';

/// @brief 转屏"重排但不吞字"的终端：快照 → 改尺寸 → 按新宽度重建缓冲。
///
/// ## 为什么不能直接用 xterm 的 `reflowEnabled`
///
/// `Terminal.resize` → `Buffer.resize` 的流程有两处硬伤，都会丢历史内容：
///
/// 1. 高度收缩分支先 `lines.pop()` 再 reflow，而 `Buffer.reflow` **只重建行、
///    不重新定位光标**。转屏后光标会落在内容中间的行上，远端收到 `SIGWINCH`
///    重绘提示符时就把已有输出覆盖掉了。
/// 2. `Buffer.resize` 用 `IndexAwareCircularBuffer.replaceWith` 把 reflow 结果
///    装回缓冲；而 `replaceWith` 在缓冲已经绕过一圈（`_startIndex != 0`，也就是
///    scrollback 写满过一次）时会把元素写进相对 `_startIndex` 偏移的槽位，随后
///    再把 `_startIndex` 归零 —— 结果是整段行序错位；新长度比 `maxLength` 短时
///    更会留下空洞，`buffer.lines[i]` 直接取到 null。这就是历史 bug 里
///    "转屏吞行 / 旧内容消失"的真正来源。
///
/// 所以这里**关掉 xterm 的内部 reflow**，自己按三个步骤做，每一步都可测试：
///
///  * **快照**：在 xterm 动缓冲之前，把每行的有效内容和光标位置记下来；宽度变化
///    时用 `BufferLine.copyFrom` 把 cell（含颜色/字体属性）搬到新行，宽字符不会
///    被劈成两半。内容只此一份，退化成"要么全对、要么全错"，不存在"少了多少行"
///    这种不确定性；
///  * **改尺寸**：`super.resize` 只负责发 PTY 的 `window-change`、更新行列数、
///    复位滚屏边距；它顺手做的 pop / truncate 随后会被整体覆盖；
///  * **重建**：按新宽度重新装箱（折行 / 合并），用 `clear()` + `pushAll` 装回去
///    （**不用**有 bug 的 `replaceWith`），再用 CUP 序列把光标送回它原本所在的
///    内容位置，保证后续远端输出落在正确的地方。
///
/// 于是"字符零丢失"不依赖对抖动的预测：无论中间态如何、scrollback 是否写满、远端
/// 是否正在输出，行内容都来自同一份快照，行数只可能因 `maxLines` 正常回滚而减少。
///
/// ## 两状态模型
///
/// 用户要求："应该只有 2 种状态：尺寸调整中，尺寸调整完成"。转屏动画会连发约 30
/// 次 `Terminal.resize`（真机日志：`51x53 → 51x48 → … → 106x1 → 106x17 → …`）。
/// 每多一次 resize 就是多一个 `SIGWINCH`，远端 shell 就会重绘一次提示符 ——
/// 真机上看到的"重复提示符行、自动回车换行、内容整体位移"都是这么来的。
///
///  * **尺寸调整中**（[isResizing]）：布局回调**只记录目标尺寸**，不改网格、
///    不 reflow、不动缓冲区、不给 PTY 发 `window-change`；
///  * **尺寸调整完成**：只在稳定后的最终尺寸上真正 `super.resize` 一次 ——
///    一次转屏严格 1 次 resize / 1 个 `window-change` / 1 次重排
///    （[appliedResizeCount] 与 [requestedResizeCount] 可直接拿来断言）；
///  * 宽 < [minColumns] 或 高 < [minRows] 的退化尺寸（如 `106x1`）**直接忽略**，
///    连"调整中"都不进入，终端保持上一个完好尺寸；
///  * 首次布局同样走防抖：连接时也只发生一次 resize，不额外多发 window-change。
class ReflowOnSettleTerminal extends Terminal {
  ReflowOnSettleTerminal({
    super.maxLines,
    super.platform,
    super.onOutput,
    void Function(int, int, int, int)? onResize,
    super.onBell,
    super.onTitleChange,
    this.settleDelay = const Duration(milliseconds: 160),
    this.startupDelay = const Duration(milliseconds: 320),
    this.keyboardDelay = const Duration(milliseconds: 520),
    this.rotationDelay,
    this.rotationGrace = Duration.zero,
    this.minColumns = 20,
    this.minRows = 5,
  })  : _userOnResize = onResize,
        super(reflowEnabled: false) {
    // 远端 `window-change` 由我们自己决定什么时候发：xterm 的
    // `Terminal.resize` 每次都会回调，键盘动画期间会回调十几次，这里先接住，
    // 再由 [_notifyPtyNow] 在"落定"时统一通知一次。
    onResize = _handleRawResize;
  }

  /// 转屏（尺寸调整中）静默多久之后才真正生效。
  final Duration settleDelay;

  /// 启动阶段（刚进会话、键位条 + 软键盘还在弹）静默多久才算稳定。
  ///
  /// 比 [settleDelay] 长：IME 动画大约 250ms，期间 `viewInsets` 一直在变。
  final Duration startupDelay;

  /// 仅高度变化（软键盘 / 键位条起落）时的静默时长。
  ///
  /// 键位条先出现、软键盘随后再弹，两者可能相隔 400ms 以上；若沿用转屏的
  /// [settleDelay]，同一次键盘弹出会被结算两次（真机 3102 日志里 `applied #2`
  /// 与 `applied #3` 相隔 477ms 就是这个）。这里用更长的合并窗口，把
  /// "键位条 + IME 动画"当成同一个 settle 周期。
  final Duration keyboardDelay;

  /// 转屏的合并窗口：比 [settleDelay] 长，用来把"旋转 + 键盘高度变化"合并成
  /// **一个** settle —— 一次转屏只允许 1 个 window-change。
  ///
  /// 不传时按 [settleDelay] 的 3 倍算（默认 160ms → 480ms）；测试里把
  /// `settleDelay` 调小，这里自动跟着变小，不必逐处改。
  final Duration? rotationDelay;

  Duration get _rotationSettle => rotationDelay ?? settleDelay * 3;

  /// 转屏落地后的"并窗"宽限期：真机上键盘会在转屏落地后 ~500ms 才回弹，
  /// 这段时间里的高度变化并进同一次转屏（合计 1 个 window-change）。
  ///
  /// **默认 [Duration.zero]** = 不并窗（转屏落地立刻通知）。生产环境由终端页
  /// 显式传入 700ms；默认零是为了不影响不关心窗口的调用方/测试的时序。
  final Duration rotationGrace;

  /// 小于该列数视为旋转动画的中间态，直接忽略。
  final int minColumns;

  /// 小于该行数视为旋转动画的中间态，直接忽略。
  final int minRows;

  Timer? _settleTimer;
  int? _pendingWidth;
  int? _pendingHeight;

  /// 两状态模型的第二态"尺寸调整中"。为 true 时布局回调**只记录目标尺寸**：
  /// 不改网格、不 reflow、不给远端发 `window-change`。
  bool _resizing = false;

  /// `super.resize` 真正被调用过几次（一次 = 一个远端 `window-change`）。
  int _appliedResizeCount = 0;

  /// 布局层一共请求过多少次尺寸（转屏动画里约 30 次）。
  int _requestedResizeCount = 0;

  /// 启动阶段是否已经落定（第一次稳定布局已生效）。
  bool _startupDone = false;

  /// 启动阶段生效的 resize 次数（理想值 = 1，且发生在键盘动画之后）。
  int _startupResizeCount = 0;

  /// 用户（会话层）的 resize 回调。
  final void Function(int, int, int, int)? _userOnResize;

  /// 为 true 时吞掉 xterm 的回调：网格已经变了，但还不该通知远端 PTY。
  bool _mutePty = false;

  /// 真正改过几次网格（键盘动画期间每帧一次）。
  int _gridResizeCount = 0;

  /// @brief "键盘弹出窗口"是否开着。
  ///
  /// 用户的一次动作（连上终端就弹键盘 / 点键位条上的键盘键）会连续产生**两个**
  /// 高度变化：键位条出现、键盘弹起。它们是同一次动作，只允许 **1 个**
  /// `window-change` —— 窗口开着时高度变化只改网格、不结算 PTY，等键盘终值生效
  /// （[endKeyboardWindow]）再一次性通知。
  bool _keyboardWindow = false;

  /// 窗口的兜底上限：键盘因为任何原因没弹出来时，不能让 PTY 一直不结算。
  Timer? _keyboardWindowDeadline;

  int? _pixelWidth;
  int? _pixelHeight;

  /// 上一次真正通知给 PTY 的行列数（用于"尺寸没变就什么都不做"）。
  int? _lastNotifiedWidth;
  int? _lastNotifiedHeight;

  /// 告诉终端"远端 PTY 当前就是这个尺寸"（建 shell 时用预测尺寸创建后调用）。
  ///
  /// 这样首帧落定如果与预测一致，就不会再发一次 `window-change` —— 启动阶段
  /// 真正 0 次。
  void markPtySize(int columns, int rows) {
    if (columns < minColumns || rows < minRows) return;
    _lastNotifiedWidth = columns;
    _lastNotifiedHeight = rows;
  }

  /// xterm 每次 resize 都会调到这里；键盘动画期间只改网格、不发 PTY。
  void _handleRawResize(int width, int height, int pixelWidth, int pixelHeight) {
    if (_mutePty) return;
    _userOnResize?.call(width, height, pixelWidth, pixelHeight);
  }

  /// 把"落定时"的网格尺寸通知给远端：行列数直接取当前网格，
  /// 因此 `grid == pty` 恒成立（不存在 24 → 48 这种翻倍）。
  ///
  /// **尺寸没变就什么都不做**：键盘弹出又收起、或动画中途回到原尺寸时，最终网格
  /// 与上一次通知的一致 —— 再发 `window-change` 会让远端 zsh 白重绘一次
  /// （真机 3107：每次点击 `wc` +2 而 `grid` 与 `pty` 完全相同）。
  void _notifyPtyNow() {
    final width = viewWidth;
    final height = viewHeight;
    if (width == _lastNotifiedWidth && height == _lastNotifiedHeight) {
      if (kReflowDiag) {
        debugPrint('REFLOW skip-unchanged cols=$width rows=$height');
      }
      return;
    }
    _lastNotifiedWidth = width;
    _lastNotifiedHeight = height;
    _userOnResize?.call(width, height, _pixelWidth ?? 0, _pixelHeight ?? 0);
    if (kReflowDiag) {
      debugPrint('REFLOW pty-notify #$_appliedResizeCount '
          'grid=${width}x$height pty=${width}x$height');
    }
  }

  /// 首次落定：会话层正 `await waitForFirstSettle()`，好把 shell 通道直接按
  /// 这个尺寸建立。
  void _markStartupSettled() {
    if (_startupDone) return;
    _startupDone = true;
    _startupResizeCount = _appliedResizeCount;
    if (!_firstSettle.isCompleted) _firstSettle.complete();
  }

  /// 通知渲染层网格变了。
  ///
  /// `RenderTerminal` 是在 `performLayout()` 里调 `resize()` 的，此时同步
  /// `notifyListeners()` 会让渲染对象在自己的布局过程中被标脏 —— debug 下直接
  /// 断言失败（"A RenderTerminal was mutated in its own performLayout"），
  /// release 下这次标脏会被丢掉、多画一帧旧网格。推到微任务之后：那一帧的
  /// 布局/绘制已经结束。
  void _notifyAfterLayout() => scheduleMicrotask(notifyListeners);

  final Completer<void> _firstSettle = Completer<void>();

  /// 是否有等待生效的尺寸。
  bool get hasPendingResize => _pendingWidth != null;

  /// 当前是否处于"尺寸调整中"。
  bool get isResizing => _resizing;

  /// 真正生效过的 resize 次数，每次对应一个远端 `window-change`。
  int get appliedResizeCount => _appliedResizeCount;

  /// 网格真正改过几次（键盘/键位条动画期间每帧一次：网格跟着盒子走，
  /// 渲染层才不会自己贴底产生"抬升再回位"）。
  int get gridResizeCount => _gridResizeCount;

  /// 布局层请求过多少次尺寸。一次转屏应当只有最后一次真正生效。
  int get requestedResizeCount => _requestedResizeCount;

  /// 启动阶段（进会话、键盘弹起期间）真正生效了几次 resize。
  int get startupResizeCount => _startupResizeCount;

  /// 启动阶段是否已经稳定。
  bool get startupDone => _startupDone;

  /// 视口是否已经落定：既没有正在生效的尺寸，也没有待生效的尺寸。
  ///
  /// 页面在布局结束后据此决定要不要"重新贴底"：键盘动画期间网格还是旧的，
  /// 此时 `maxScrollExtent` 比真实值大，贴底会把内容整体抬起来、等 resize
  /// 落定后又刷回去 —— 用户看到的"抬升一次再回原位"就是它。
  bool get viewportSettled => !_resizing && !hasPendingResize;

  /// 等第一次"稳定后的尺寸"生效（启动阶段用）。
  ///
  /// 会话层在建立 shell 通道之前 await 它，就能把 PTY 直接按最终尺寸创建 ——
  /// 整个过程一个 `window-change` 都不发，远端 shell 不会多打提示符。
  /// 后台会话没有任何布局回调，超时后返回 false，调用方用当前尺寸兜底。
  Future<bool> waitForFirstSettle({
    Duration timeout = const Duration(milliseconds: 600),
  }) async {
    if (_startupDone) return true;
    try {
      await _firstSettle.future.timeout(timeout);
      return true;
    } on TimeoutException {
      return false;
    }
  }

  @override
  void resize(int newWidth, int newHeight, [int? pixelWidth, int? pixelHeight]) {
    // 退化尺寸（转屏动画里会出现 106x1 这种）不参与任何计算：终端保持上一个
    // 完好尺寸，既不重建也不打扰远端 PTY。
    if (newWidth < minColumns || newHeight < minRows) return;

    _requestedResizeCount++;
    if (kReflowDiag) {
      debugPrint('REFLOW request ${newWidth}x$newHeight '
          '(now ${viewWidth}x$viewHeight, resizing=$_resizing, '
          'startup=$_startupDone)');
    }

    // 目标就是当前尺寸：什么都不用做（动画最后常常回到原尺寸）。
    if (newWidth == viewWidth && newHeight == viewHeight) {
      _clearPending();
      _resizing = false;
      _markStartupSettled();
      return;
    }

    _pixelWidth = pixelWidth;
    _pixelHeight = pixelHeight;

    // 宽度还在等落地（转屏动画中）：只更新目标尺寸，别在**旧宽度**上白重排一次。
    // 键盘高度变化也走这里 → 和转屏合并进同一个 settle。
    if (_resizing) {
      _pendingWidth = newWidth;
      _pendingHeight = newHeight;
      // 防抖重来：只有"静下来"一个合并窗口之后才算转屏动画结束。
      _settleTimer?.cancel();
      _settleTimer = Timer(
        _startupDone ? _rotationSettle : startupDelay,
        _applyPendingResize,
      );
      return;
    }

    if (newWidth != viewWidth) {
      // 宽度变化（转屏）：要重新装箱，等动画停下再一次性做，避免 30 次 reflow。
      _resizing = true;
      _pendingWidth = newWidth;
      _pendingHeight = newHeight;
      // 又转了一次：已经攒下的通知不能丢 —— 继续攒（远端只需要最新尺寸），
      // 只把宽限期往后推，等真正安静下来用最终尺寸发 1 次。
      if (_deferredNotify) _restartGrace();
      _settleTimer?.cancel();
      // 转屏几乎总会连带键盘高度变化（横屏键盘更高、键位条也换位置）。用比平时
      // 更长的防抖，让那次高度变化也落进**同一个** settle —— 真机 3109 的
      // "每次转屏 2 个 window-change"就是两次结算各发了一次。
      _settleTimer = Timer(
        _startupDone ? _rotationSettle : startupDelay,
        _applyPendingResize,
      );
      return;
    }

    // 只有高度变化（软键盘 / 键位条）：**网格立刻跟随**。
    //
    // 必须立刻跟：视图盒子已经被 Scaffold 让出键盘高度，而网格还是旧行数，
    // xterm 的 `RenderTerminal` 会因 `buffer.height * cellHeight > 盒子高度` 自己
    // 贴底渲染 —— 内容先整体抬起；等我们落定后把网格改小、`maxScrollExtent`
    // 归零，内容又回到原位。真机上"抬升一次再刷回原位"就是这个双重效果，
    // 而 `scroll` 一直是 0，因为抬升发生在渲染层而不是滚动偏移。
    // 网格每帧跟随之后，盒子与网格始终一致，渲染层没有可滚动的余量。
    // 代价只是每帧一次"只改高度"的重建（宽度不变 → 行对象原样装回，不拷贝 cell）。
    _applyGridNow(newWidth, newHeight);
    _pendingWidth = newWidth;
    _pendingHeight = newHeight;
    _settleTimer?.cancel();
    _settleTimer = Timer(
      _startupDone ? keyboardDelay : startupDelay,
      _settleHeightOnly,
    );
  }

  /// @brief 打开"键盘弹出窗口"：这段时间里的高度变化合并成 1 个 window-change。
  void beginKeyboardWindow({
    Duration maxWait = const Duration(milliseconds: 2500),
  }) {
    _keyboardWindow = true;
    _keyboardWindowDeadline?.cancel();
    _keyboardWindowDeadline = Timer(maxWait, () {
      if (kReflowDiag) {
        debugPrint('REFLOW keyboard window timeout -> settle');
      }
      endKeyboardWindow();
    });
  }

  /// @brief 键盘终值已经生效（或兜底超时）：结算并关闭窗口。
  void endKeyboardWindow() {
    _keyboardWindowDeadline?.cancel();
    _keyboardWindowDeadline = null;
    if (!_keyboardWindow) return;
    _keyboardWindow = false;
    if (hasPendingResize) _settleHeightOnly();
  }

  /// 取消尚未生效的 resize（会话销毁时调用）。
  void cancelPendingResize() {
    _keyboardWindowDeadline?.cancel();
    _keyboardWindowDeadline = null;
    _keyboardWindow = false;
    _cancelGrace();
    _clearPending();
  }

  // ---------------------------------------------------------------------------
  // 转屏后的宽限期
  // ---------------------------------------------------------------------------

  /// 转屏落地后的一段"并窗"时间：期间的高度变化只应用网格，不单独发
  /// `window-change`（合并到转屏那一次里）。
  bool _inGrace = false;
  bool _deferredNotify = false;
  Timer? _graceTimer;

  void _startGrace() {
    _inGrace = true;
    _deferredNotify = false;
    _restartGrace();
  }

  void _restartGrace() {
    _graceTimer?.cancel();
    _graceTimer = Timer(rotationGrace, _endGrace);
  }

  void _endGrace() {
    _graceTimer?.cancel();
    _graceTimer = null;
    if (!_inGrace) return;
    _inGrace = false;
    if (!_deferredNotify) return;
    _deferredNotify = false;
    if (kReflowDiag) {
      debugPrint('REFLOW grace end -> notify '
          'grid=${viewWidth}x$viewHeight');
    }
    _notifyPtyNow();
  }

  void _cancelGrace() {
    _graceTimer?.cancel();
    _graceTimer = null;
    _inGrace = false;
    _deferredNotify = false;
  }

  /// 测试用：跳过等待，立即让待生效尺寸落定。
  @visibleForTesting
  void flushPendingResize() {
    if (hasPendingResize) {
      if (_pendingWidth == viewWidth && _pendingHeight == viewHeight) {
        _settleHeightOnly();
      } else {
        _applyPendingResize();
      }
    }
    // 测试里"跳过等待"要把整个窗口一起关掉（含转屏宽限期），否则通知会挂在
    // 定时器上；生产代码不会调用本方法。
    _endGrace();
  }

  void _clearPending() {
    _settleTimer?.cancel();
    _settleTimer = null;
    _pendingWidth = null;
    _pendingHeight = null;
  }

  /// 立刻把网格改成 [width] x [height]（只动本地，不发 PTY）。
  void _applyGridNow(int width, int height) {
    final rebuilt = _rebuildBuffer(width, height);
    if (kReflowDiag) _log('before');
    _mutePty = true;
    try {
      super.resize(width, height, _pixelWidth, _pixelHeight);
    } finally {
      _mutePty = false;
    }
    _gridResizeCount++;
    if (rebuilt != null) _installBuffer(rebuilt);
    _resizing = false;
    if (kReflowDiag) _log('after');
    _notifyAfterLayout();
  }

  /// 键盘 / 键位条合并窗口结束：只给远端发一次 `window-change`。
  void _settleHeightOnly() {
    _settleTimer?.cancel();
    _settleTimer = null;
    if (!hasPendingResize) return;
    if (_keyboardWindow) {
      // 键盘还在弹：网格已经跟上（`_applyGridNow`），但**先不通知 PTY**，
      // 把这次尺寸留到键盘终值到齐时一起结算 → 一次动作一个 window-change。
      if (kReflowDiag) {
        debugPrint('REFLOW settle deferred (keyboard window) '
            'grid=${viewWidth}x$viewHeight');
      }
      return;
    }
    if (_inGrace) {
      // 转屏后的键盘回弹（真机 3110：落地后约 520ms 键盘才回来）。网格已经跟随
      // （`_applyGridNow`），这里把这次尺寸并进**同一个**转屏窗口，宽限期结束时
      // 统一补一次 window-change → 一次转屏始终 1 个。
      _clearPending();
      _deferredNotify = true;
      _restartGrace();
      if (kReflowDiag) {
        debugPrint('REFLOW settle deferred (rotation grace) '
            'grid=${viewWidth}x$viewHeight');
      }
      return;
    }
    _clearPending();
    _appliedResizeCount++;
    _markStartupSettled();
    _notifyPtyNow();
  }

  /// 转屏动画结束：一次性重建 + 一次 `window-change`。
  void _applyPendingResize() {
    _settleTimer?.cancel();
    _settleTimer = null;

    final width = _pendingWidth;
    final height = _pendingHeight;
    if (width == null || height == null) return;
    _clearPending();

    if (width == viewWidth && height == viewHeight) {
      _resizing = false;
      _markStartupSettled();
      return;
    }

    // 1. 在缓冲还干净的时候，先算出"重建后的缓冲"（内容 + 光标位置）。
    final rebuilt = _rebuildBuffer(width, height);
    if (kReflowDiag) _log('before');

    // 2. 一次性 resize：PTY 此刻**不**通知（`_mutePty`），等缓冲重建完再通知，
    //    这样远端拿到的行列数永远等于最终网格。
    _mutePty = true;
    try {
      super.resize(width, height, _pixelWidth, _pixelHeight);
    } finally {
      _mutePty = false;
    }
    _gridResizeCount++;

    // 3. 用快照重建缓冲，并把光标送回内容所在的位置。
    if (rebuilt != null) _installBuffer(rebuilt);

    _resizing = false;
    _appliedResizeCount++;
    final wasStartup = !_startupDone;
    _markStartupSettled();
    if (wasStartup || rotationGrace <= Duration.zero) {
      // 启动必须零延迟、零额外通知；没配宽限期时转屏落地立刻通知。
      _notifyPtyNow();
    } else {
      // 转屏：先把通知压进宽限期（真机上键盘会在落地后 ~500ms 回弹，那次高度
      // 变化也算进同一个动作），宽限期结束用**最终**尺寸只发 1 个 window-change。
      _startGrace();
      _deferredNotify = true;
    }

    if (kReflowDiag) {
      _log('after');
      debugPrint('REFLOW applied #$_appliedResizeCount '
          '($_requestedResizeCount 次布局请求, gridResize=$_gridResizeCount)');
    }

    // `Terminal.resize` 自己不通知监听者（只有 write 会），少了这一下渲染层在
    // 远端不出声时会一直停在旧网格上。
    _notifyAfterLayout();
  }

  // ---------------------------------------------------------------------------
  // 重建缓冲
  // ---------------------------------------------------------------------------

  /// 按 [newWidth] / [newHeight] 重建缓冲区内容；备用屏幕返回 null（全屏应用
  /// 没有回滚缓冲，沿用 xterm 自己的行为）。
  _RebuiltBuffer? _rebuildBuffer(int newWidth, int newHeight) {
    final buffer = this.buffer;
    if (buffer.isAltBuffer) return null;

    final oldWidth = viewWidth;
    final lines = buffer.lines;
    final count = lines.length;
    if (count == 0) return null;

    final parts = List<_LinePart>.generate(count, (i) {
      final line = lines[i];
      return _LinePart(
        line,
        // 用旧宽度取有效内容：变窄时不能把已经折行的内容当成"到边就被裁掉"。
        line.getTrimmedLength(oldWidth),
        line.isWrapped,
      );
    });

    final cursorAbsolute = buffer.absoluteCursorY.clamp(0, count - 1);
    final cursorX = buffer.cursorX;

    final out = <BufferLine>[];
    var cursorIndex = -1;
    var cursorColumn = 0;

    if (newWidth == oldWidth) {
      // 宽度没变：行对象原样装回，不拷贝任何 cell。
      for (final part in parts) {
        out.add(part.line);
      }
      cursorIndex = cursorAbsolute;
      cursorColumn = cursorX;
    } else {
      var i = 0;
      while (i < count) {
        final groupStart = i;
        final members = <_LinePart>[parts[i]];
        // 逻辑行 = 首行 + 后续带 isWrapped 标记的续行。
        while (i + 1 < count && parts[i + 1].wrapped) {
          i++;
          members.add(parts[i]);
        }
        final groupEnd = i;
        i++;

        final chunkStart = out.length;
        final cursorMemberIndex =
            cursorAbsolute >= groupStart && cursorAbsolute <= groupEnd
                ? cursorAbsolute - groupStart
                : -1;
        var cursorOffset = -1;
        if (cursorMemberIndex >= 0) {
          var acc = 0;
          for (var k = 0; k < cursorMemberIndex; k++) {
            acc += members[k].trimmed;
          }
          cursorOffset = acc + cursorX;
        }

        var chunk = BufferLine(newWidth);
        var chunkLength = 0;
        for (final member in members) {
          var from = 0;
          while (from < member.trimmed) {
            var take = member.trimmed - from;
            final space = newWidth - chunkLength;
            if (take > space) take = space;
            // 不要把双宽字符劈成两半（与 xterm 自己的处理一致）。
            if (take > 0 && member.line.getWidth(from + take - 1) == 2) {
              take--;
            }
            if (take <= 0) {
              chunk.isWrapped = true;
              out.add(chunk);
              chunk = BufferLine(newWidth);
              chunkLength = 0;
              continue;
            }
            chunk.copyFrom(member.line, from, chunkLength, take);
            from += take;
            chunkLength += take;
            if (chunkLength == newWidth) {
              chunk.isWrapped = true;
              out.add(chunk);
              chunk = BufferLine(newWidth);
              chunkLength = 0;
            }
          }
        }

        final chunkCount = out.length - chunkStart;
        if (chunkLength > 0 || chunkCount == 0) {
          // 逻辑行到此结束：末段不再带折行标记。
          chunk.isWrapped = false;
          out.add(chunk);
        } else {
          // 内容正好填满：最后一个已入列的段才是逻辑行末尾。
          out[out.length - 1].isWrapped = false;
        }

        if (cursorOffset >= 0) {
          final groupChunks = out.length - chunkStart;
          final index = (cursorOffset ~/ newWidth).clamp(0, groupChunks - 1);
          cursorIndex = chunkStart + index;
          cursorColumn =
              (cursorOffset - index * newWidth).clamp(0, newWidth - 1);
        }
      }
    }

    if (cursorIndex < 0) {
      cursorIndex = out.length - 1;
      cursorColumn = 0;
    }

    // 每行都要铺满新宽度：`copyFrom` 只把行拉到内容长度，长度小于 viewWidth 的
    // 行会让远端随后的写入落在 `_length` 之外（`getTrimmedLength` 看不见）。
    for (final line in out) {
      if (line.length != newWidth) line.resize(newWidth);
    }

    // 光标以下的空行只是屏幕填充：转屏后留着它们会把内容顶出可视区。
    while (out.length - 1 > cursorIndex &&
        out.last.getTrimmedLength(newWidth) == 0) {
      out.removeLast();
    }

    // 缓冲至少要能铺满一屏。
    while (out.length < newHeight) {
      out.add(BufferLine(newWidth));
    }

    return _RebuiltBuffer(out, cursorIndex, cursorColumn);
  }

  void _installBuffer(_RebuiltBuffer rebuilt) {
    final buffer = this.buffer;
    final lines = buffer.lines;

    lines.clear();
    // pushAll 超出 maxLines 时丢掉最旧的行，符合回滚缓冲的语义。
    lines.pushAll(rebuilt.lines);

    final dropped = rebuilt.lines.length - lines.length;
    final absolute = (rebuilt.cursorIndex - dropped).clamp(0, lines.length - 1);
    final row = (absolute - (lines.length - viewHeight)).clamp(0, viewHeight - 1);
    final column = rebuilt.cursorColumn.clamp(0, viewWidth - 1);

    if (buffer.cursorY != row || buffer.cursorX != column) {
      // `Buffer` 没有公开的光标定位 API，用 CUP 序列把光标送回内容所在位置。
      // 此时 `super.resize` 已把滚屏边距复位成整屏，CUP 即绝对定位。
      write('\x1b[${row + 1};${column + 1}H');
    }
  }

  void _log(String tag) {
    final buffer = this.buffer;
    var nonEmpty = 0;
    var chars = 0;
    var hash = 0;
    for (var i = 0; i < buffer.lines.length; i++) {
      final line = buffer.lines[i];
      final length = line.getTrimmedLength(viewWidth);
      if (length > 0) {
        nonEmpty++;
        chars += length;
        for (var c = 0; c < length; c++) {
          hash = (hash + line.getCodePoint(c)) & 0x7fffffff;
        }
      }
    }
    debugPrint('REFLOW $tag ${viewWidth}x$viewHeight lines=${buffer.lines.length} '
        'nonEmpty=$nonEmpty chars=$chars hash=$hash '
        'cursor=(${buffer.cursorX},${buffer.cursorY}) '
        'abs=${buffer.absoluteCursorY} alt=${buffer.isAltBuffer}');
  }
}

/// 诊断日志开关：`flutter build --dart-define=REFLOW_DIAG=true`。
const bool kReflowDiag = bool.fromEnvironment('REFLOW_DIAG');

class _LinePart {
  const _LinePart(this.line, this.trimmed, this.wrapped);

  final BufferLine line;
  final int trimmed;
  final bool wrapped;
}

class _RebuiltBuffer {
  const _RebuiltBuffer(this.lines, this.cursorIndex, this.cursorColumn);

  final List<BufferLine> lines;

  /// 光标所在行在 [lines] 中的下标。
  final int cursorIndex;

  final int cursorColumn;
}