import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_engine_demo_page.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_screen_view.dart';

/// 把页面推到「隐藏接收器已就绪」的时刻（`_showKeyboard` 里有两段延迟）。
Future<void> _pumpReady(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 300));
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

  testWidgets('隐藏输入接收器存在并自动获得焦点', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: TerminalEngineDemoPage()),
    );
    await _pumpReady(tester);

    final finder = find.byKey(const ValueKey<String>('engine-demo-input'));
    expect(finder, findsOneWidget);

    final field = tester.widget<TextField>(finder);
    expect(field.focusNode, isNotNull);
    expect(field.focusNode!.hasFocus, isTrue);

    // 方向键等按键走 `Focus.onKeyEvent`，不应抛异常。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pump();
    expect(find.byType(TerminalScreenView), findsOneWidget);
  });

  testWidgets('输入法文本送进接收器后立刻清空缓冲', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: TerminalEngineDemoPage()),
    );
    await _pumpReady(tester);

    final finder = find.byKey(const ValueKey<String>('engine-demo-input'));
    await tester.enterText(finder, 'ls -l');
    await tester.pump();

    // 缓冲清空 → 内容不会在页面上重复堆积。
    expect(tester.widget<TextField>(finder).controller!.text, isEmpty);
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
