import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_input_receiver.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_screen_view.dart';
import 'package:juice_ssh_flutter/terminal/terminal_themes.dart';

/// 本次缺陷（真机：键盘弹着但打字完全没反应）的回归护栏。
///
/// M3c 把新引擎接进真实终端页之后，那一页不再有 xterm 的 `TerminalView`，
/// 旧路径的 `_terminalFocus` 也就没有可 attach 的输入客户端 ——
/// `dumpsys input_method` 里 `mServedInputConnection=null`，键盘照弹、字符无处投递。
/// 这组用例断言「轻点 → 抢焦点 → 真的建 TextInputConnection → 输入法回填的字符
/// 进到页面传下来的发送端（线上是 `controller.sendText` → SSH）」这条链路完整。
void main() {
  late TerminalScreenController screen;
  late FocusNode focus;
  late List<String> sent;

  setUp(() {
    screen = TerminalScreenController();
    focus = FocusNode(debugLabel: 'test-engine-input');
    sent = <String>[];
  });

  // 注意：不在这里 dispose focus —— widget 测试结束时 flutter_test 会先回收
  // FocusManager，那时的 dispose 会触发 "FocusManager was used after being disposed"。
  // 树由框架自己按测试拆除，State.dispose 里的 removeListener 仍然会执行。

  /// @brief 按线上页的装配方式挂一棵树：接收器在外、自绘屏幕在内。
  ///
  /// 发送端与 `terminal_page.dart` 里 `_buildEngineScreen()` 传的完全一致
  /// （换行统一成 `\r`、退格 `\x7f`、动作键当回车）。
  Future<void> pumpSurface(WidgetTester tester, {bool tapToFocus = true}) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalInputReceiver(
            focusNode: focus,
            tapToFocus: tapToFocus,
            onInsert: (String text) => sent.add(text.replaceAll('\n', '\r')),
            onDelete: () => sent.add('\x7f'),
            onAction: (TextInputAction action) {
              if (action == TextInputAction.done) sent.add('\r');
            },
            onKeyEvent: (FocusNode node, KeyEvent event) =>
                KeyEventResult.ignored,
            child: TerminalScreenView(
              controller: screen,
              theme: JuiceTerminalThemes.build(2),
            ),
          ),
        ),
      ),
    );
  }

  List<String> textInputCalls(WidgetTester tester) => tester.testTextInput.log
      .map((MethodCall call) => call.method)
      .toList();

  testWidgets('点击屏幕后输入客户端收到焦点并真的建立 TextInputConnection', (tester) async {
    await pumpSurface(tester);
    expect(focus.hasFocus, isFalse, reason: '进页面不该自动抢焦点（线上是连上后才弹）');
    expect(textInputCalls(tester), isNot(contains('TextInput.setClient')));

    await tester.tap(find.byType(TerminalScreenView));
    await tester.pump();

    expect(focus.hasFocus, isTrue, reason: '点屏幕必须抢到焦点，否则输入法无处投递');
    final calls = textInputCalls(tester);
    expect(calls, contains('TextInput.setClient'),
        reason: '必须真的建立连接，否则后续 TextInput.show 全是空转');
    expect(calls.indexOf('TextInput.setClient'), lessThan(calls.indexOf('TextInput.show')),
        reason: '顺序必须是先建客户端再请求显示');
    expect(calls, contains('TextInput.setEditableSizeAndTransform'),
        reason: '缺几何信息时部分输入法会拒绝显示');

    final state =
        tester.state<TerminalInputReceiverState>(find.byType(TerminalInputReceiver));
    expect(state.hasInputConnection, isTrue);
  });

  testWidgets('输入法回填的字符真的进入发送端（echo_hello → SSH）', (tester) async {
    await pumpSurface(tester);
    await tester.tap(find.byType(TerminalScreenView));
    await tester.pump();

    // 输入法整段回填：哨兵（两空格）+ 增量。
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '  echo_hello',
        selection: TextSelection.collapsed(offset: 12),
      ),
    );
    await tester.pump();

    expect(sent.join(), 'echo_hello', reason: '字符必须原样进 SSH 发送端');

    // 删一个字符走退格；动作键 done 当回车。
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: ' ',
        selection: TextSelection.collapsed(offset: 1),
      ),
    );
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(sent, <String>['echo_hello', '\x7f', '\r']);
  });

  testWidgets('中文 IME 组合态：拼音 composing 期间一个字都不发，上屏后只发最终文本', (tester) async {
    await pumpSurface(tester);
    await tester.tap(find.byType(TerminalScreenView));
    await tester.pump();

    // 拼音输入中：整段编辑值 = 两空格哨兵 + 拼音，composing 覆盖拼音那一段。
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '  ni',
        selection: TextSelection.collapsed(offset: 4),
        composing: TextRange(start: 2, end: 4),
      ),
    );
    await tester.pump();
    expect(sent, isEmpty, reason: 'composing 期间不能把拼音字母发进 SSH');

    // 继续敲：拼音变长，仍是组合态。
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '  nihao',
        selection: TextSelection.collapsed(offset: 7),
        composing: TextRange(start: 2, end: 7),
      ),
    );
    await tester.pump();
    expect(sent, isEmpty, reason: '组合态里每一次增量回填都必须被拦下');

    // 候选上屏：composing 结束，文本里换成最终汉字。
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '  你好',
        selection: TextSelection.collapsed(offset: 4),
        composing: TextRange.empty,
      ),
    );
    await tester.pump();
    expect(sent, <String>['你好'],
        reason: '组合结束只发最终文本，且只发一次（不能把拼音也补发一遍）');

    // 哨兵已复位：紧接着的普通输入仍然照常进发送端。
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '  a',
        selection: TextSelection.collapsed(offset: 3),
      ),
    );
    await tester.pump();
    expect(sent, <String>['你好', 'a']);
  });

  testWidgets('中文 IME 组合态：硬件键在 composing 期间被吞掉（不误发 Esc/方向键）',
      (tester) async {
    await pumpSurface(tester);
    await tester.tap(find.byType(TerminalScreenView));
    await tester.pump();

    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '  zhong',
        selection: TextSelection.collapsed(offset: 7),
        composing: TextRange(start: 2, end: 7),
      ),
    );
    await tester.pump();
    expect(sent, isEmpty);

    // 组合态里按方向键：应交给输入法选候选，不能变成 CSI 发进 SSH。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(focus.hasFocus, isTrue, reason: '方向键不能把焦点搬走');
    expect(sent, isEmpty, reason: 'composing 期间方向键不能被翻译成 \\x1b[B 发出去');
  });

  testWidgets('长按留给选区：不吃单击、也不顺带抢焦点', (tester) async {
    await pumpSurface(tester);

    await tester.longPress(find.byType(TerminalScreenView));
    await tester.pump();

    expect(focus.hasFocus, isFalse,
        reason: '长按是选区手势（TerminalScreenView.onLongPressStart），不能抢焦点弹键盘');
    expect(textInputCalls(tester), isNot(contains('TextInput.setClient')));
  });

  testWidgets('关闭 tapToFocus 时点屏幕不抢焦点（demo 页仍走自己那套）', (tester) async {
    await pumpSurface(tester, tapToFocus: false);

    await tester.tap(find.byType(TerminalScreenView));
    await tester.pump();

    expect(focus.hasFocus, isFalse);
    expect(textInputCalls(tester), isNot(contains('TextInput.setClient')));
  });
}