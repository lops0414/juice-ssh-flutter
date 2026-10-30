import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

import 'package:juice_ssh_flutter/terminal/terminal_body_layout.dart';
import 'package:juice_ssh_flutter/terminal/terminal_grid_binding.dart';
import 'package:juice_ssh_flutter/terminal/terminal_grid_resize.dart';
import 'package:juice_ssh_flutter/terminal/terminal_ime_insets.dart';
import 'package:juice_ssh_flutter/terminal/terminal_metrics.dart';

/// 真机（OnePlus 12）竖屏的一组实际数值。
const Size _screen = Size(360, 792);
const double _topInset = 40;
const double _keyBarHeight = 70;
const double _margin = 2;

/// 键盘落定后的高度（缓存值 / 终值）。
const double _imeSettled = 336;

const ValueKey<String> _keyBarKey = ValueKey<String>('test-keybar');

/// 把测试窗口钉成 360×792dp（真机竖屏）。
void _usePhoneWindow(WidgetTester tester) {
  tester.view.physicalSize = const Size(1080, 2376);
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// 只有盒子的最小宿主：`Scaffold(resizeToAvoidBottomInset: true)` 决定 body 高度。
Widget _app({
  required double ime,
  required bool keyBarAbove,
  required Widget terminal,
}) {
  return MaterialApp(
    home: MediaQuery(
      data: const MediaQueryData(
        size: _screen,
        padding: EdgeInsets.only(top: _topInset),
      ).copyWith(
        viewInsets: EdgeInsets.only(bottom: ime),
        viewPadding: const EdgeInsets.only(top: _topInset),
      ),
      child: Scaffold(
        resizeToAvoidBottomInset: true,
        body: TerminalBodyLayout(
          topInset: _topInset,
          keyBarAbove: keyBarAbove,
          keyBar: const SizedBox(key: _keyBarKey, height: _keyBarHeight),
          terminal: terminal,
        ),
      ),
    ),
  );
}

/// 与页面同构的宿主：Scaffold + `TerminalBodyLayout` + 真 `TerminalView`。
class _Harness extends StatefulWidget {
  const _Harness({
    required this.terminal,
    required this.controller,
    required this.scrollController,
    required this.grid,
    required this.ime,
  });

  final Terminal terminal;
  final TerminalController controller;
  final ScrollController scrollController;
  final TerminalGridBinding grid;
  final double ime;

  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness> {
  /// 与 `TerminalView` 完全同一个 style —— 单测里必须用**真实**字宽算单元格，
  /// 否则"内容高度 vs 盒子高度"对不上，滚动位置会假性变化。
  static const TerminalStyle _style = TerminalStyle();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 与 `TerminalPage._syncGeometry` 完全同一条路径：几何只认终值，
    // 逐帧实测的 `viewInsets` 只当输入喂给终值模型。
    final media = MediaQuery.of(context);
    widget.grid.sync(
      screen: media.size,
      topInset: media.viewPadding.top,
      landscape: media.size.width > media.size.height,
      rawIme: media.viewInsets.bottom,
      keyBarHeight: _keyBarHeight,
      keyBarAbove: false,
      cell: terminalCellSize(_style, media.textScaler),
      margin: _margin,
    );
  }

  @override
  Widget build(BuildContext context) {
    final geometry = widget.grid.geometry;
    return Scaffold(
      // 盒子跟着键盘动画逐帧走（用户要的平滑动画）：Scaffold 的默认行为。
      resizeToAvoidBottomInset: true,
      body: TerminalBodyLayout(
        topInset: _topInset,
        keyBarAbove: false,
        keyBar: const SizedBox(key: _keyBarKey, height: _keyBarHeight),
        // 与页面一致：内容按终值高度钉住，盒子跟着键盘动画走。
        terminalHeight: geometry?.terminalArea.height,
        terminal: TerminalView(
          widget.terminal,
          controller: widget.controller,
          scrollController: widget.scrollController,
          textStyle: _style,
          // 尺寸由 `TerminalGridBinding` 显式驱动，xterm 不许在布局里自己 resize。
          autoResize: false,
          padding: geometry?.viewPadding,
        ),
      ),
    );
  }
}

Widget _harness({
  required Terminal terminal,
  required TerminalController controller,
  required ScrollController scroll,
  required TerminalGridBinding grid,
  required double ime,
}) {
  return MaterialApp(
    home: MediaQuery(
      data: const MediaQueryData(
        size: _screen,
        padding: EdgeInsets.only(top: _topInset),
      ).copyWith(
        viewInsets: EdgeInsets.only(bottom: ime),
        viewPadding: const EdgeInsets.only(top: _topInset),
      ),
      child: _Harness(
        terminal: terminal,
        controller: controller,
        scrollController: scroll,
        grid: grid,
        ime: ime,
      ),
    ),
  );
}

void main() {
  test('预测在"首帧 insets 还是 0"时不被清掉，只有落空才由 cancelPrediction 撤掉', () {
    final model = TerminalImeInsets(
      readCached: ({required bool landscape}) => _imeSettled,
      saveCached: ({required bool landscape, required double height}) {},
    );
    addTearDown(model.dispose);

    model.predict(landscape: false);
    expect(model.height, _imeSettled);
    expect(model.keyboardUp, isTrue);

    // 进终端的第一帧：键盘还没弹（insets=0）→ 预测必须留住，
    // 否则就会"先按无键盘建 shell、弹键盘时再改一次"。
    expect(model.observe(landscape: false, raw: 0), _imeSettled);
    expect(model.keyboardUp, isTrue);

    // 键盘真弹起来：还是同一个终值（0 次变化）。
    expect(model.observe(landscape: false, raw: 27.7), _imeSettled);
    expect(model.observe(landscape: false, raw: 336), _imeSettled);

    // 收起：回到 0（学到的终值与缓存相同，不重复落盘）。
    expect(model.observe(landscape: false, raw: 0), 0);

    // 预测落空（键盘一直没弹）：由 cancelPrediction 撤掉占位。
    model.predict(landscape: false);
    expect(model.height, _imeSettled);
    expect(model.cancelPrediction(), isTrue);
    expect(model.height, 0);
    expect(model.observe(landscape: false, raw: 0), 0);
  });

  testWidgets('键位条在两种状态下都紧贴 body 底边（bottom == 屏幕高 − 真实 ime）', (tester) async {
    _usePhoneWindow(tester);

    // (a) 只有键位条、软键盘没弹。
    await tester.pumpWidget(
      _app(ime: 0, keyBarAbove: false, terminal: const SizedBox.expand()),
    );
    final noIme = tester.getRect(find.byKey(_keyBarKey));
    expect(noIme.height, closeTo(_keyBarHeight, 0.01));
    expect(noIme.bottom, closeTo(_screen.height, 0.5));

    // (b) 软键盘弹了：键位条仍然紧贴 body 底边 = 键盘顶端，中间不留空。
    await tester.pumpWidget(
      _app(
        ime: _imeSettled,
        keyBarAbove: false,
        terminal: const SizedBox.expand(),
      ),
    );
    final withIme = tester.getRect(find.byKey(_keyBarKey));
    expect(withIme.bottom, closeTo(_screen.height - _imeSettled, 0.5));
    expect(withIme.height, closeTo(_keyBarHeight, 0.01));

    // (c) 键位条上置时贴着状态栏，与键盘无关。
    await tester.pumpWidget(
      _app(
        ime: _imeSettled,
        keyBarAbove: true,
        terminal: const SizedBox.expand(),
      ),
    );
    final above = tester.getRect(find.byKey(_keyBarKey));
    expect(above.top, closeTo(_topInset, 0.5));
    expect(above.bottom, closeTo(_topInset + _keyBarHeight, 0.5));
  });

  testWidgets('键位条跟着键盘动画逐帧上移（每一帧都贴 body 底边、无回弹）', (tester) async {
    _usePhoneWindow(tester);
    // Android 真机喂进来的插值序列。
    const frames = <double>[0, 27.7, 122, 191, 235, 286.3, 336];
    final bottoms = <double>[];
    for (final ime in frames) {
      await tester.pumpWidget(
        _app(ime: ime, keyBarAbove: false, terminal: const SizedBox.expand()),
      );
      final rect = tester.getRect(find.byKey(_keyBarKey));
      bottoms.add(rect.bottom);
      expect(
        rect.bottom,
        closeTo(_screen.height - ime, 0.5),
        reason: 'ime=$ime 时键位条必须贴在 body 底边',
      );
    }
    for (var i = 1; i < bottoms.length; i++) {
      expect(bottoms[i], lessThanOrEqualTo(bottoms[i - 1] + 0.01));
    }
  });

  testWidgets('键盘动画 6 帧：网格不增、cols/rows 不变、scrollOffset 不变，末帧 grid == pty',
      (tester) async {
    _usePhoneWindow(tester);
    var ptyColumns = 0;
    var ptyRows = 0;
    final records = <String>[];
    final terminal = Terminal(
      maxLines: 200,
      onResize: (int width, int height, int pixelWidth, int pixelHeight) {
        ptyColumns = width;
        ptyRows = height;
        records.add('${width}x$height');
      },
    );
    final controller = TerminalController();
    final scroll = ScrollController();
    final imeModel = TerminalImeInsets(
      // 缓存命中：终值已知（上一次稳定高度）。
      readCached: ({required bool landscape}) => _imeSettled,
      saveCached: ({required bool landscape, required double height}) {},
    );
    final grid = TerminalGridBinding(terminal: terminal, ime: imeModel);
    addTearDown(() {
      scroll.dispose();
      controller.dispose();
      imeModel.dispose();
    });

    final staticBefore = TerminalGridResize.appliedCount;

    // 首帧 + 预测（与页面 `_predictImeOnFirstSync` 一致）。
    imeModel.predict(landscape: false);
    await tester.pumpWidget(
      _harness(
        terminal: terminal,
        controller: controller,
        scroll: scroll,
        grid: grid,
        ime: 0,
      ),
    );
    await tester.pump();
    final initialApplies = grid.appliedCount;
    final gridWhileUp = '${terminal.viewWidth}x${terminal.viewHeight}';
    expect(initialApplies, 1, reason: 'resize 序列=$records');
    expect(gridWhileUp, '${grid.geometry!.columns}x${grid.geometry!.rows}');
    // 基线：xterm 的滚动位置在首帧就是这个值（内边距导致的小偏移），
    // 断言的是"动画期间**不变**"，不是"等于 0"。
    final offsetBase = scroll.offset;

    // 键盘动画：逐帧改变的 insets。
    const frames = <double>[27.7, 122, 191, 235, 286.3, 336];
    for (final ime in frames) {
      await tester.pumpWidget(
        _harness(
          terminal: terminal,
          controller: controller,
          scroll: scroll,
          grid: grid,
          ime: ime,
        ),
      );
      await tester.pump();
      expect(grid.appliedCount, initialApplies, reason: '动画中间帧 ime=$ime 不许 resize');
      expect(
        '${terminal.viewWidth}x${terminal.viewHeight}',
        gridWhileUp,
        reason: '动画中间帧 ime=$ime 不许改网格',
      );
      expect(
        scroll.offset,
        offsetBase,
        reason: '动画中间帧 ime=$ime 内容必须锚在原地（不贴底滚动）',
      );
    }
    // 终值幂等：动画走完也没有多出来的 resize。
    expect(grid.appliedCount, initialApplies);
    expect(TerminalGridResize.appliedCount - staticBefore, initialApplies);

    // 末帧：网格 == 终值几何，且 grid == pty。
    expect(terminal.viewWidth, grid.geometry!.columns);
    expect(terminal.viewHeight, grid.geometry!.rows);
    expect(ptyColumns, terminal.viewWidth);
    expect(ptyRows, terminal.viewHeight);
    // 终值几何里的键盘高度是持久化终值，不是逐帧实测值。
    expect(grid.geometry!.imeHeight, _imeSettled);
    // 终值模型在"动画停下"的结算里会挂一个 140ms 定时器（热路径自愈用），
    // 测试必须在 body 结束前释放它，否则 `_verifyInvariants` 报 pending timer。
    imeModel.dispose();
  });

  testWidgets('没有预测时：只在键盘出现的那一帧改一次，之后 5 帧不动', (tester) async {
    _usePhoneWindow(tester);
    var ptyColumns = 0;
    var ptyRows = 0;
    final terminal = Terminal(
      maxLines: 200,
      onResize: (int width, int height, int pixelWidth, int pixelHeight) {
        ptyColumns = width;
        ptyRows = height;
      },
    );
    final controller = TerminalController();
    final scroll = ScrollController();
    final imeModel = TerminalImeInsets(
      readCached: ({required bool landscape}) => _imeSettled,
      saveCached: ({required bool landscape, required double height}) {},
    );
    final grid = TerminalGridBinding(terminal: terminal, ime: imeModel);
    addTearDown(() {
      scroll.dispose();
      controller.dispose();
      imeModel.dispose();
    });

    // 键盘收起状态先布局一次（网格 = 无键盘终值）。
    await tester.pumpWidget(
      _harness(
        terminal: terminal,
        controller: controller,
        scroll: scroll,
        grid: grid,
        ime: 0,
      ),
    );
    await tester.pump();
    final withoutKeyboard = '${terminal.viewWidth}x${terminal.viewHeight}';
    final appliedBefore = grid.appliedCount;
    expect(appliedBefore, 1);
    final offsetBase = scroll.offset;

    // 第一帧正 insets（真实高度远未到位）→ 终值模型直接给缓存值 → 只改一次。
    await tester.pumpWidget(
      _harness(
        terminal: terminal,
        controller: controller,
        scroll: scroll,
        grid: grid,
        ime: 27.7,
      ),
    );
    await tester.pump();
    expect(grid.appliedCount, appliedBefore + 1);
    final withKeyboard = '${terminal.viewWidth}x${terminal.viewHeight}';
    expect(withKeyboard, isNot(withoutKeyboard));

    // 后续插值帧一律不动。
    for (final ime in <double>[122, 191, 235, 286.3, 336]) {
      await tester.pumpWidget(
        _harness(
          terminal: terminal,
          controller: controller,
          scroll: scroll,
          grid: grid,
          ime: ime,
        ),
      );
      await tester.pump();
      expect(grid.appliedCount, appliedBefore + 1, reason: 'ime=$ime');
      expect('${terminal.viewWidth}x${terminal.viewHeight}', withKeyboard);
      expect(scroll.offset, offsetBase, reason: 'ime=$ime 内容必须锚在原地');
    }
    expect(ptyColumns, terminal.viewWidth);
    expect(ptyRows, terminal.viewHeight);
    imeModel.dispose();
  });
}
