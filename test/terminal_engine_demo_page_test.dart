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
}
