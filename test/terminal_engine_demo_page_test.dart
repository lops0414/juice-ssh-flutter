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

    // 自绘屏幕已挂上（引擎 isolate 是异步启动的，view 先渲染空屏）。
    expect(find.byType(TerminalScreenView), findsOneWidget);

    // 让 engine 启动/首帧补丁有机会跑到（isolate 结果不保证在本测试内到达）。
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byType(TerminalScreenView), findsOneWidget);
    await _pumpReady(tester);
  });

  // 这个用例是本次缺陷的回归护栏：上一版只断言"接收器存在且 autofocus"，
  // 于是隐藏的 1×1 TextField **在真机上根本没建立 TextInputConnection**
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
