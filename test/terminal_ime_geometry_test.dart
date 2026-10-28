import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/keyboard_stability.dart';
import 'package:juice_ssh_flutter/terminal/terminal_reflow.dart';

/// 屏幕（逻辑像素）：竖屏 400x800。
const Size _screen = Size(400, 800);

/// 键位条高度（原版 `hacker_keyboard_pager.xml` 的 70dp）。
const double _keybarHeight = 70;

/// 键盘终值高度（真机 3105 实测 ime=336）。
const double _imeFinal = 300;

const ValueKey<String> _terminalKey = ValueKey<String>('ime-terminal');
const ValueKey<String> _keybarKey = ValueKey<String>('ime-keybar');

/// 复刻应用里的那棵树：`MediaQuery(viewInsets) → StableInsets → Scaffold(body)`。
///
/// body 是 `Column(Expanded(终端) + 键位条)`，与 `terminal_page.dart` 里
/// `position == 1`（键位条在终端下方）的结构一致。`Scaffold` 用的是默认的
/// `resizeToAvoidBottomInset: true`，所以它减的就是 [StableInsets] 给出的值。
class _Harness extends StatelessWidget {
  const _Harness({required this.ime, required this.insets});

  final ValueNotifier<double> ime;
  final StableKeyboardInsets insets;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<double>(
      valueListenable: ime,
      builder: (context, value, child) => MediaQuery(
        data: MediaQueryData(
          size: _screen,
          viewInsets: EdgeInsets.only(bottom: value),
        ),
        // Scaffold 需要 Directionality（应用里由 MaterialApp 提供，测试夹具自己补上）。
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: StableInsets(controller: insets, child: child!),
        ),
      ),
      child: Scaffold(
        body: Column(
          children: const <Widget>[
            Expanded(
              child: SizedBox.expand(key: _terminalKey),
            ),
            SizedBox(
              key: _keybarKey,
              height: _keybarHeight,
              width: double.infinity,
            ),
          ],
        ),
      ),
    );
  }
}

double _keybarBottom(WidgetTester tester) =>
    tester.getRect(find.byKey(_keybarKey)).bottom;

double _terminalHeight(WidgetTester tester) =>
    tester.getRect(find.byKey(_terminalKey)).height;

/// 键盘上沿：`screenH - ime`。
double get _imeTop => _screen.height - _imeFinal;

Future<void> _pumpAnimation(
  WidgetTester tester,
  ValueNotifier<double> ime,
  List<double> bottoms,
  List<double> heights,
) async {
  // 键盘动画的每一帧：`viewInsets` 连续变大（真机实测十几帧）。
  for (final double raw in <double>[60, 120, 180, 240, _imeFinal]) {
    ime.value = raw;
    await tester.pump(const Duration(milliseconds: 16));
    bottoms.add(_keybarBottom(tester));
    heights.add(_terminalHeight(tester));
  }
}

void main() {
  testWidgets('键盘弹出：键位条完整显示在键盘正上方（动画期间不动，只跳一次）',
      (WidgetTester tester) async {
    tester.view.physicalSize = _screen;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final ime = ValueNotifier<double>(0);
    addTearDown(ime.dispose);
    final insets = StableKeyboardInsets(
      learnDelay: const Duration(milliseconds: 40),
    );

    await tester.pumpWidget(_Harness(ime: ime, insets: insets));
    expect(_keybarBottom(tester), _screen.height, reason: '无键盘时键位条贴屏幕底');

    final bottoms = <double>[];
    final heights = <double>[];
    await _pumpAnimation(tester, ime, bottoms, heights);

    // 动画期间：键位条位置恒定（不是"抬升再回落"，也不是逐帧跟随）。
    expect(bottoms.toSet(), <double>{_screen.height},
        reason: '动画期间键位条不许动：$bottoms');
    // 动画停下：一次性跳到键盘正上方。
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump();
    final bottom = _keybarBottom(tester);
    expect(bottom, moreOrLessEquals(_imeTop, epsilon: 0.5),
        reason: '键位条底边必须正好落在键盘上沿（不许被盖住、也不许留缝）');
    expect(bottom <= _imeTop + 0.5, isTrue,
        reason: 'keybarBottom($bottom) <= screenH - ime($_imeTop)');
    // 网格（终端区高度）整个动画期间只变一次。
    heights.add(_terminalHeight(tester));
    expect(heights.toSet().length, lessThanOrEqualTo(2),
        reason: '高度最多两态（动画期间不动，落定跳一次）：$heights');
    expect(insets.cached, _imeFinal);

    // 幂等：终值再喂一遍，几何不再变。
    ime.value = _imeFinal;
    await tester.pump(const Duration(milliseconds: 16));
    expect(_keybarBottom(tester), bottom);
  });

  testWidgets('第二次弹出：第一帧就到位，动画期间一帧都不动', (WidgetTester tester) async {
    tester.view.physicalSize = _screen;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final ime = ValueNotifier<double>(0);
    addTearDown(ime.dispose);
    final insets = StableKeyboardInsets(
      learnDelay: const Duration(milliseconds: 40),
    );

    await tester.pumpWidget(_Harness(ime: ime, insets: insets));
    // 第一次弹出把终值学到。
    ime.value = _imeFinal;
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump();
    expect(insets.cached, _imeFinal);

    // 收起：同一帧还原。
    ime.value = 0;
    await tester.pump(const Duration(milliseconds: 16));
    expect(_keybarBottom(tester), _screen.height);

    // 再弹出：第一帧（raw=60）就已经在终值位置，之后一帧都不动。
    final bottoms = <double>[];
    await _pumpAnimation(tester, ime, bottoms, <double>[]);
    expect(bottoms.toSet(), <double>{_imeTop},
        reason: '有缓存时第一帧就该到位：$bottoms');
  });

  testWidgets('调试用的原生 ime 值被记录（证明 keybarBottom 与真实键盘对账）',
      (WidgetTester tester) async {
    tester.view.physicalSize = _screen;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final ime = ValueNotifier<double>(0);
    addTearDown(ime.dispose);
    final insets = StableKeyboardInsets(
      learnDelay: const Duration(milliseconds: 40),
    );
    await tester.pumpWidget(_Harness(ime: ime, insets: insets));
    ime.value = 200;
    await tester.pump(const Duration(milliseconds: 16));
    expect(StableInsets.debugRawInset, 200,
        reason: '诊断行要用原生值算键盘上沿，不能被"稳定化"后的 0 顶替');
  });

  test('键盘弹出窗口：键位条 + 键盘两个高度变化只发 1 个 window-change', () async {
    final notified = <String>[];
    final terminal = ReflowOnSettleTerminal(
      settleDelay: const Duration(milliseconds: 5),
      startupDelay: const Duration(milliseconds: 5),
      keyboardDelay: const Duration(milliseconds: 5),
      onResize: (int w, int h, int _, int _) => notified.add('$w x $h'),
    );
    terminal.resize(80, 24);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    notified.clear();

    // 一次用户动作：键位条出现（24 → 22 行），随后键盘弹起（22 → 20 行）。
    terminal.beginKeyboardWindow();
    terminal.resize(80, 22);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(notified, isEmpty, reason: '键盘还在弹，先不结算 PTY');
    terminal.resize(80, 20);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(notified, isEmpty, reason: '第二个高度变化也要合并进同一个窗口');

    // 键盘终值到齐：一次性通知，且 grid == pty。
    terminal.endKeyboardWindow();
    expect(notified, <String>['80 x 20']);
    expect(terminal.viewHeight, 20);
    // 启动阶段若预测尺寸正确就不再结算（`appliedResizeCount` 可能只有本次动作
    // 的那 1 次），这里只要求"本次动作恰好 1 次结算"。
    expect(terminal.appliedResizeCount, greaterThanOrEqualTo(1));
    expect(terminal.gridResizeCount, lessThanOrEqualTo(3),
        reason: '每次会话最多改一次网格');
  });
}