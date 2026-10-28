import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/terminal_reflow.dart';

/// 记录真正发给远端 PTY 的 `window-change`。
///
/// 只有 shell 通道建立之后才计：会话层在 [ReflowOnSettleTerminal.waitForFirstSettle]
/// 之后才建 shell，所以启动阶段那次落定直接用作 PTY 的初始尺寸。
class _PtyRecorder {
  bool shellStarted = false;
  final List<List<int>> calls = <List<int>>[];

  void record(int width, int height, int pixelWidth, int pixelHeight) {
    if (!shellStarted) return;
    calls.add(<int>[width, height, pixelWidth, pixelHeight]);
  }
}

/// 启动阶段用短延时，避免测试真等 320ms。
const _startup = Duration(milliseconds: 40);
const _settle = Duration(milliseconds: 20);

void main() {
  test('进会话：键位条 + 软键盘三次尺寸变化 → 启动阶段 0 个 window-change', () async {
    final pty = _PtyRecorder();
    final terminal = ReflowOnSettleTerminal(
      startupDelay: _startup,
      settleDelay: _settle,
      keyboardDelay: _settle,
      onResize: pty.record,
    );

    // 会话层在建 shell 之前先等一次"稳定后的尺寸"。
    final ready = terminal.waitForFirstSettle(
      timeout: const Duration(milliseconds: 500),
    );

    // 进会话时的三次布局：全屏 → Hacker's Keyboard 键位条 → 手机软键盘。
    terminal.resize(51, 53);
    terminal.resize(51, 40);
    terminal.resize(51, 33);
    expect(terminal.appliedResizeCount, 0, reason: '键盘动画期间不许 resize');

    final settled = await ready;
    expect(settled, isTrue);
    expect(terminal.startupResizeCount, 1, reason: '启动阶段只该落定一次');
    expect(terminal.startupDone, isTrue);
    // 落定的是最后一个（最终）尺寸。
    expect(terminal.viewWidth, 51);
    expect(terminal.viewHeight, 33);
    // 启动全过程没有给远端发过 window-change。
    expect(pty.calls, isEmpty, reason: '启动阶段不该有 window-change');

    // 用最终尺寸建 shell，此后才允许发 window-change。
    pty.shellStarted = true;

    // 之后一次转屏仍然只有 1 次 resize / 1 个 window-change。
    terminal.resize(106, 17);
    terminal.flushPendingResize();
    expect(terminal.appliedResizeCount, 2);
    expect(terminal.startupResizeCount, 1);
    expect(pty.calls.length, 1);
    expect(pty.calls.single[0], 106);
    expect(pty.calls.single[1], 17);
  });

  test('启动阶段键盘继续抖动：只认最后一次尺寸，仍然只落定一次', () async {
    final pty = _PtyRecorder();
    final terminal = ReflowOnSettleTerminal(
      startupDelay: _startup,
      settleDelay: _settle,
      keyboardDelay: _settle,
      onResize: pty.record,
    );
    terminal.resize(51, 53);
    await Future<void>.delayed(const Duration(milliseconds: 15));
    terminal.resize(51, 44); // 键位条
    terminal.resize(51, 39); // 键位条 + 状态栏
    terminal.resize(51, 30); // 软键盘
    final settled = await terminal.waitForFirstSettle(
      timeout: const Duration(milliseconds: 500),
    );
    expect(settled, isTrue);
    expect(terminal.startupResizeCount, 1);
    expect(terminal.viewHeight, 30);
    expect(pty.calls, isEmpty);
  });

  test('后台会话没有布局回调：超时兜底返回 false，不卡住建连', () async {
    final terminal = ReflowOnSettleTerminal(
      startupDelay: _startup,
      settleDelay: _settle,
      keyboardDelay: _settle,
    );
    final settled = await terminal.waitForFirstSettle(
      timeout: const Duration(milliseconds: 40),
    );
    expect(settled, isFalse, reason: '没有布局时必须超时返回，不能一直等');
    expect(terminal.startupResizeCount, 0);
    expect(terminal.startupDone, isFalse);
  });

  test('键盘弹出：insets 连续变化只应用 1 次尺寸，内容锚点不变', () {
    final terminal = ReflowOnSettleTerminal(
      startupDelay: _startup,
      settleDelay: _settle,
      keyboardDelay: _settle,
    );
    terminal.resize(51, 20);
    terminal.flushPendingResize(); // 启动阶段落定
    for (var i = 0; i < 12; i++) {
      terminal.write('row$i ${'k' * 20}\r\n');
    }
    terminal.write('prompt\$ ');

    String units() {
      final buffer = terminal.buffer;
      final out = StringBuffer();
      for (var i = 0; i < buffer.lines.length; i++) {
        final length = buffer.lines[i].getTrimmedLength(terminal.viewWidth);
        if (length > 0) out.write(buffer.lines[i].getText(0, length));
      }
      return out.toString();
    }

    final before = units();
    final cursorBefore = terminal.buffer.absoluteCursorY;
    final appliedBefore = terminal.appliedResizeCount;

    // viewInsets 0 → 300 的动画：可视区连续变矮（每帧一次布局）。
    for (final inset in [60, 120, 180, 240, 300]) {
      terminal.resize(51, 20 - inset ~/ 30);
      // 尺寸调整中：页面不该贴底、缓冲区一字不动、PTY 不多发。
      expect(terminal.viewportSettled, isFalse, reason: 'inset=$inset');
      expect(terminal.appliedResizeCount, appliedBefore);
      expect(units(), before, reason: 'inset=$inset 时内容被动过');
    }

    // 动画结束：只应用一次，内容与光标锚点都保持。
    terminal.flushPendingResize();
    expect(terminal.appliedResizeCount, appliedBefore + 1,
        reason: '键盘弹出只该有 1 次 resize');
    expect(terminal.viewportSettled, isTrue);
    expect(units(), before, reason: '键盘弹出后内容丢了字符');
    expect(terminal.buffer.absoluteCursorY, cursorBefore,
        reason: '光标锚点被重置了（会表现为画面抬升/回位）');
    expect(terminal.viewHeight, lessThan(20), reason: '可视行数必须让出键盘');
  });

  test('发给 PTY 的行列数与网格严格一致（grid == pty）', () {
    final calls = <List<int>>[];
    final terminal = ReflowOnSettleTerminal(
      startupDelay: _startup,
      settleDelay: _settle,
      keyboardDelay: _settle,
      onResize: (w, h, pw, ph) => calls.add(<int>[w, h]),
    );

    terminal.resize(51, 24);
    terminal.flushPendingResize();
    // 回调参数就是新的网格尺寸（xterm 先调 onResize 再写 _viewHeight）。
    expect(calls.last, <int>[terminal.viewWidth, terminal.viewHeight]);
    expect(calls.last, <int>[51, 24]);

    terminal.resize(51, 18); // 键盘弹出
    terminal.flushPendingResize();
    expect(calls.last, <int>[terminal.viewWidth, terminal.viewHeight]);
    expect(calls.last, <int>[51, 18]);

    terminal.resize(106, 12); // 转屏
    terminal.flushPendingResize();
    expect(calls.last, <int>[terminal.viewWidth, terminal.viewHeight]);
    expect(calls.last, <int>[106, 12]);

    // 每一次都严格等于当次应用后的网格，没有 24→48 这种翻倍。
    expect(calls.length, 3);
  });

  test('键盘弹出：键位条与软键盘相隔一段时间，也只结算 1 次', () async {
    final terminal = ReflowOnSettleTerminal(
      startupDelay: const Duration(milliseconds: 30),
      settleDelay: const Duration(milliseconds: 20),
      keyboardDelay: const Duration(milliseconds: 150),
    );
    terminal.resize(51, 30);
    terminal.flushPendingResize();
    expect(terminal.appliedResizeCount, 1);

    // 键位条出现。
    terminal.resize(51, 28);
    await Future<void>.delayed(const Duration(milliseconds: 70));
    // 已经超过转屏用的 20ms，但仍在键盘合并窗口内：不结算。
    expect(terminal.appliedResizeCount, 1, reason: '键位条不该单独结算');

    // 软键盘随后弹出（真机 3102 里两者相隔 477ms）。
    terminal.resize(51, 20);
    await Future<void>.delayed(const Duration(milliseconds: 70));
    expect(terminal.appliedResizeCount, 1, reason: '软键盘不该立刻结算');

    // 合并窗口过后：一次结算，落在最终尺寸。
    await Future<void>.delayed(const Duration(milliseconds: 160));
    expect(terminal.appliedResizeCount, 2, reason: '一次键盘弹出只该 1 次 resize');
    expect(terminal.viewHeight, 20);
    expect(terminal.viewportSettled, isTrue);
  });

  test('尺寸没变就什么都不做：不发 window-change', () {
    final pty = _PtyRecorder()..shellStarted = true;
    final terminal = ReflowOnSettleTerminal(
      startupDelay: _startup,
      settleDelay: _settle,
      keyboardDelay: _settle,
      onResize: pty.record,
    );
    terminal.resize(51, 20);
    terminal.flushPendingResize();
    expect(pty.calls.length, 1);

    // 键盘弹出又收起（同一个合并窗口内）：网格先变两次，最终尺寸与已通知的一致。
    terminal.resize(51, 16);
    terminal.resize(51, 20);
    terminal.flushPendingResize();
    expect(pty.calls.length, 1, reason: '尺寸回到原值不该再发 window-change');
    expect(terminal.viewHeight, 20);
  });

  test('启动：shell 按预测尺寸建好后，首帧落定不再发 window-change', () {
    final pty = _PtyRecorder()..shellStarted = true;
    final terminal = ReflowOnSettleTerminal(
      startupDelay: _startup,
      settleDelay: _settle,
      keyboardDelay: _settle,
      onResize: pty.record,
    );
    // 会话层：shell 已经按 40x12 建好（预测值）。
    terminal.markPtySize(40, 12);
    terminal.resize(40, 12);
    terminal.flushPendingResize();
    expect(pty.calls, isEmpty, reason: '启动阶段应当 0 次 window-change');

    // 之后真的变了才通知。
    terminal.resize(40, 10);
    terminal.flushPendingResize();
    expect(pty.calls.length, 1);
    expect(pty.calls.last.sublist(0, 2), <int>[40, 10]);
  });

  test('转屏 + 键盘高度变化合并成 1 个 window-change', () {
    final pty = _PtyRecorder()..shellStarted = true;
    final terminal = ReflowOnSettleTerminal(
      startupDelay: _startup,
      settleDelay: _settle,
      keyboardDelay: _settle,
      onResize: pty.record,
    );
    terminal.resize(51, 53);
    terminal.flushPendingResize();
    expect(pty.calls.length, 1);
    pty.calls.clear();

    // 转横屏：宽度变了 → 进合并窗口（不落地）。
    terminal.resize(106, 22);
    // 键盘跟着变高（横屏）：转屏还没落地，这次高度变化合并进同一个待生效尺寸。
    terminal.resize(106, 5);
    expect(pty.calls, isEmpty, reason: '合并窗口内不该结算 window-change');

    // 窗口结束（兜底/落定）。
    terminal.flushPendingResize();
    expect(pty.calls.length, 1, reason: '一次转屏只许 1 个 window-change');
    expect(pty.calls.last.sublist(0, 2), <int>[106, 5]);
    expect(terminal.viewWidth, 106);
    expect(terminal.viewHeight, 5);
  });

  test('启动落定之后就不再等：waitForFirstSettle 立即返回 true', () async {
    final terminal = ReflowOnSettleTerminal(
      startupDelay: _startup,
      settleDelay: _settle,
      keyboardDelay: _settle,
    );
    terminal.resize(51, 40);
    terminal.flushPendingResize();
    expect(terminal.startupDone, isTrue);
    final settled = await terminal.waitForFirstSettle(
      timeout: const Duration(milliseconds: 500),
    );
    expect(settled, isTrue);
  });

  test('转屏落地后键盘回弹：window-change 合计仍只有 1 个', () async {
    final pty = _PtyRecorder()..shellStarted = true;
    final terminal = ReflowOnSettleTerminal(
      startupDelay: _startup,
      settleDelay: _settle,
      keyboardDelay: _settle,
      rotationGrace: const Duration(milliseconds: 150),
      onResize: pty.record,
    );
    terminal.resize(51, 53);
    terminal.flushPendingResize();
    expect(pty.calls.length, 1);
    pty.calls.clear();

    // 转横屏：等它真落地（不走 flush，模拟真机时序）。
    terminal.resize(106, 22);
    await Future<void>.delayed(_settle * 4);
    expect(pty.calls, isEmpty, reason: '转屏通知应压在宽限期里');

    // 落地后键盘回弹（只有高度变）：网格立刻跟上，通知仍压在宽限期。
    terminal.resize(106, 5);
    expect(terminal.viewHeight, 5, reason: '网格必须立刻等于新高度');
    expect(pty.calls, isEmpty, reason: '回弹不该单独发 window-change');

    // 宽限期结束：用最终尺寸补 1 次。
    await Future<void>.delayed(const Duration(milliseconds: 260));
    expect(pty.calls.length, 1, reason: '一次转屏合计 1 个 window-change');
    expect(pty.calls.last.sublist(0, 2), <int>[106, 5]);
    expect(terminal.viewHeight, 5);
  });
}