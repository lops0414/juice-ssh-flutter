import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_engine_demo_page.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_screen_view.dart';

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
  });

  testWidgets('demo 页有隐藏输入接收器，且进入即自动抢焦点', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: TerminalEngineDemoPage()),
    );
    await tester.pump();

    final receiver = find.byKey(TerminalEngineDemoPage.inputReceiverKey);
    expect(receiver, findsOneWidget);
    expect(tester.widget<TextField>(receiver).autofocus, isTrue);
  });

  testWidgets('打字/退格/回车都被翻译成终端字节流', (tester) async {
    final inputs = <String>[];
    await tester.pumpWidget(
      MaterialApp(home: TerminalEngineDemoPage(inputSink: inputs.add)),
    );
    await tester.pump();

    final receiver = find.byKey(TerminalEngineDemoPage.inputReceiverKey);

    // 普通字符 → 原样写入。
    await tester.enterText(receiver, 'x');
    await tester.pump();
    expect(inputs, <String>['x']);

    // 退格：隐藏框里的零宽空格哨兵被删掉 → DEL（\x7f）。
    tester.testTextInput.updateEditingValue(const TextEditingValue(text: ''));
    await tester.pump();
    expect(inputs, <String>['x', '\x7f']);

    // 回车（软键盘的「完成」→ onSubmitted）→ CR。
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(inputs, <String>['x', '\x7f', '\r']);
  });
}
