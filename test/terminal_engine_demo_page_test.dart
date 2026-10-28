import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_engine_demo_page.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_screen_view.dart';

/// 把页面推到「隐藏接收器已就绪」的时刻（`_showKeyboard` 里有两段延迟 + 600ms 补弹）。
Future<void> _pumpReady(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 1200));
}

/// [tester.testTextInput.log] 里出现过的输入法通道方法名（按调用顺序）。
List<String> _textInputCalls(WidgetTester tester) {
  return tester.testTextInput.log
      .map((MethodCall call) => call.method)
      .toList();
}

void main() {
  testWidgets('终端引擎 demo 页能构建并渲染 TerminalScreenView', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: TerminalEngineDemoPage()),
    );

    // 标题与按钮存在。
    expect(find.text('新终端引擎（实验）'), findsOneWidget);
    expect(find.text('灌 200KB'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('demo-flood')), findsOneWidget);

    // 自绘屏幕已挂上（引擎 isolate 是异步启动的，view 先渲染空屏）。
    expect(find.byType(TerminalScreenView), findsOneWidget);

    // 让 engine 启动/首帧补丁有机会跑到（isolate 结果不保证在本测试内到达）。
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byType(TerminalScreenView), findsOneWidget);
    await _pumpReady(tester);
  });

  // 本次缺陷回归：M3b 重排 Stack 后「灌 200KB」留在 AppBar actions 里，
  // 宽屏 widget 测试（800×600）照样找得到，可窄屏真机上它被标题 + 「键盘」
  // 挤到屏幕外 —— 用户实测"按钮丢了"。这里按真机尺寸（411×891）断言它整块
  // 在屏幕内并且命中得到，而不是"存在于 widget 树、肉眼看不见"。
  testWidgets('「灌 200KB」按钮在真机尺寸下完整可见、可点', (tester) async {
    tester.view.physicalSize = const Size(411, 891);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      const MaterialApp(home: TerminalEngineDemoPage()),
    );
    await _pumpReady(tester);

    final flood = find.byKey(const ValueKey<String>('demo-flood'));
    expect(flood, findsOneWidget);

    final rect = tester.getRect(flood);
    expect(rect.left, greaterThanOrEqualTo(0));
    expect(rect.top, greaterThanOrEqualTo(0));
    expect(rect.right, lessThanOrEqualTo(411),
        reason: '按钮右边缘不能超出屏幕（旧版就是被挤出右边）');
    expect(rect.bottom, lessThanOrEqualTo(891));
    expect(rect.width, greaterThan(40));
    expect(rect.height, greaterThan(20));

    // 中心点必须能被它自己命中：没被抢焦点层或角标层盖住。
    expect(flood.hitTestable(), findsOneWidget);

    // 并且不能再挂回 AppBar actions（那里正是被挤掉的地方）。
    expect(
      find.descendant(of: find.byType(AppBar), matching: find.text('灌 200KB')),
      findsNothing,
    );
  });


  // 于是隐藏的 1×1 TextField **在真机上根本没建立 TextInputConnection**
  // 这个用例是本次缺陷的回归护栏：上一版只断言"接收器存在且 autofocus"，
  // （`dumpsys input_method` 里 `mServedInputConnection=null`）、键盘压根没弹出，
  // 测试却全绿。这里直接断言平台通道上真的发生了"建客户端 + 请求显示"。
  testWidgets('进页面真的向输入法请求显示（setClient + show）', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: TerminalEngineDemoPage()),
    );
    await _pumpReady(tester);

    final calls = _textInputCalls(tester);
    expect(calls, contains('TextInput.setClient'),
        reason: '必须真的建立 TextInputConnection，否则 show 是空转');
    expect(calls, contains('TextInput.show'),
        reason: '必须真的向输入法请求显示');

    // 顺序：先建客户端，再请求显示。
    final setClientAt = calls.indexOf('TextInput.setClient');
    final firstShowAt = calls.indexOf('TextInput.show');
    expect(setClientAt, lessThan(firstShowAt));

    // 建连时把真实几何位置交给系统（输入法据此判断编辑框可见）。
    expect(calls, contains('TextInput.setEditableSizeAndTransform'));

    // 隐藏接收器持有焦点（软键盘的输入要能落到它身上）。
    final receiver = tester.widget<DemoTextInput>(
      find.byType(DemoTextInput),
    );
    expect(receiver.focusNode.hasFocus, isTrue);

    // 方向键等按键走 `Focus.onKeyEvent`，不应抛异常。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pump();
    expect(find.byType(TerminalScreenView), findsOneWidget);
  });

  testWidgets('「键盘」按钮兜底：点了必定向输入法请求显示', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: TerminalEngineDemoPage()),
    );
    await _pumpReady(tester);

    final before = _textInputCalls(tester)
        .where((String m) => m == 'TextInput.show')
        .length;

    final button = find.byKey(const ValueKey<String>('engine-demo-keyboard'));
    expect(button, findsOneWidget);
    await tester.tap(button);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1200));

    final after = _textInputCalls(tester)
        .where((String m) => m == 'TextInput.show')
        .length;
    expect(after, greaterThan(before),
        reason: '兜底按钮点下去必须重新请求输入法显示');
  });

  testWidgets('输入法文本送进接收器：整段增量交给引擎', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: TerminalEngineDemoPage()),
    );
    await _pumpReady(tester);

    final state = tester.state<DemoTextInputState>(find.byType(DemoTextInput));
    expect(state.hasInputConnection, isTrue,
        reason: '连接必须在进页面时就建好');

    // 输入法是"整段回填"的：哨兵（两空格）+ 增量。
    state.updateEditingValue(
      const TextEditingValue(
        text: '  ls -l',
        selection: TextSelection.collapsed(offset: 7),
      ),
    );
    await tester.pump();
    // 送完立刻把哨兵写回去，下一段还能按长度差判断。
    expect(state.currentTextEditingValue?.text, '  ');

    // 删一个字符走退格分支，不应抛异常。
    state.updateEditingValue(
      const TextEditingValue(
        text: ' ',
        selection: TextSelection.collapsed(offset: 1),
      ),
    );
    await tester.pump();
    expect(find.byType(TerminalScreenView), findsOneWidget);
  });

  // 本次缺陷的回归护栏：上一版角标（Material+InkWell）和"点屏幕抢焦点"的
  // 外层 GestureDetector 是父子关系，两次点击进同一个手势竞技场；真机上点
  // 角标只弹出键盘、画面仍停在"已上翻 N 行"。这里把页面实际用的两层
  // （DemoTapToFocus 在下、DemoBackToBottomChip 在上）摆成同一个 Stack，
  // 断言：角标必须赢，外层抢焦点的 onTap 一次都不能触发。
  testWidgets('「回到底部」角标：点击必须生效且不触发外层抢焦点', (tester) async {
    var focusTaps = 0;
    var backTaps = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox.expand(
            child: Stack(
              children: <Widget>[
                Positioned.fill(
                  child: DemoTapToFocus(
                    onTap: () => focusTaps++,
                    child: const SizedBox.expand(),
                  ),
                ),
                Positioned(
                  left: 8,
                  top: 8,
                  child: DemoBackToBottomChip(
                    offset: 12,
                    onTap: () => backTaps++,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('demo-back-to-bottom')),
    );
    await tester.pump();

    expect(backTaps, 1, reason: '点角标必须真的回到底部（发 scrollToBottom）');
    expect(focusTaps, 0, reason: '点角标不能顺带触发外层"抢焦点弹键盘"的 onTap');
  });

  // 回到底部后角标必须消失：显示与否只看 scrollOffset，避免"点了但角标还在"。
  testWidgets('「回到底部」角标：只在真的上翻后显示', (tester) async {
    Future<void> pumpAt(int offset) => tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: DemoBackToBottomChip(offset: offset, onTap: () {}),
              ),
            ),
          ),
        );

    await pumpAt(0);
    expect(
      find.byKey(const ValueKey<String>('demo-back-to-bottom')),
      findsNothing,
      reason: '在底部（scrollOffset == 0）时不该出现角标',
    );

    await pumpAt(12);
    expect(
      find.byKey(const ValueKey<String>('demo-back-to-bottom')),
      findsOneWidget,
    );
    expect(find.text('↑ 已上翻 12 行 · 回到底部'), findsOneWidget);
  });

  test('DemoTerminalInput：可打印字符原样转发', () {
    final sent = <String>[];
    final input = DemoTerminalInput(sink: sent.add);

    input.sendText('a');
    input.sendText('中文');
    input.sendText('');

    expect(sent, <String>['a', '中文']);
  });

  test('DemoTerminalInput：功能键翻成约定的转义序列', () {
    final sent = <String>[];
    final input = DemoTerminalInput(sink: sent.add);

    expect(input.handleKey(LogicalKeyboardKey.enter), isTrue);
    expect(input.handleKey(LogicalKeyboardKey.backspace), isTrue);
    expect(input.handleKey(LogicalKeyboardKey.arrowUp), isTrue);
    expect(input.handleKey(LogicalKeyboardKey.arrowDown), isTrue);
    expect(input.handleKey(LogicalKeyboardKey.arrowRight), isTrue);
    expect(input.handleKey(LogicalKeyboardKey.arrowLeft), isTrue);
    expect(input.handleKey(LogicalKeyboardKey.home), isTrue);
    expect(input.handleKey(LogicalKeyboardKey.end), isTrue);
    // 普通字符不归按键通道管（交给输入法文本通道）。
    expect(input.handleKey(LogicalKeyboardKey.keyA), isFalse);

    expect(sent, <String>[
      '\r',
      '\x7f',
      '\x1b[A',
      '\x1b[B',
      '\x1b[C',
      '\x1b[D',
      '\x1b[H',
      '\x1b[F',
    ]);
    expect(escapeForLogicalKey(LogicalKeyboardKey.tab), isNull);
  });
}
