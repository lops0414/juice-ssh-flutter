import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_input_receiver.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_screen_view.dart';
import 'package:juice_ssh_flutter/terminal/escape_characters.dart';
import 'package:juice_ssh_flutter/terminal/terminal_tab_guard.dart';
import 'package:juice_ssh_flutter/terminal/terminal_themes.dart';

/// Tab 键的回归护栏（真机两个缺陷，同一个根因）。
///
/// * 软键盘上按 Tab 弹不出 zsh 补全 —— Tab 从没变成 0x09 发出去；
/// * Hacker's Keyboard 按 Tab 整个终端冻结 —— Tab 落到 `WidgetsApp` 默认
///   `Shortcuts` 的 `NextFocusIntent`，焦点离开输入接收器，`_closeConnection()`
///   断开输入法连接、焦点在控件之间循环。
///
/// 三条不变量：
/// 1. 一次 Tab 按键**恰好**产生一个 `\t`（= 0x09），不管页面回调认不认；
/// 2. 焦点**永不**因为 Tab 离开输入接收器（否则就是遍历吃掉了）；
/// 3. 连按多次 Tab 之后输入法连接还在（冻结回归）。
void main() {
  late TerminalScreenController screen;
  late FocusNode focus;
  late FocusNode sibling;
  late List<String> sent;

  setUp(() {
    screen = TerminalScreenController();
    focus = FocusNode(debugLabel: 'tab-test-input');
    sibling = FocusNode(debugLabel: 'tab-test-sibling');
    sent = <String>[];
  });

  test('escapeForLogicalKey 把 Tab 翻成 0x09', () {
    expect(escapeForLogicalKey(LogicalKeyboardKey.tab), '\t');
    expect(escapeForLogicalKey(LogicalKeyboardKey.tab)!.codeUnits, <int>[9]);
  });

  /// @brief 按线上终端页的装配方式挂一棵树，并额外放一个可聚焦兄弟节点。
  ///
  /// 兄弟节点是"焦点遍历吃掉了 Tab"的观察窗：只要 Tab 落到默认 `Shortcuts`，
  /// 焦点就会从终端挪到它身上。
  Future<void> pumpSurface(
    WidgetTester tester, {
    required KeyEventResult Function(FocusNode node, KeyEvent event) onKeyEvent,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: <Widget>[
              Expanded(
                child: TerminalInputReceiver(
                  focusNode: focus,
                  tapToFocus: true,
                  onInsert: (String text) => sent.add(text.replaceAll('\n', '\r')),
                  onDelete: () => sent.add('\x7f'),
                  onAction: (TextInputAction action) {
                    if (action == TextInputAction.done) sent.add('\r');
                  },
                  onKeyEvent: onKeyEvent,
                  child: TerminalScreenView(
                    controller: screen,
                    theme: JuiceTerminalThemes.build(2),
                  ),
                ),
              ),
              TextField(focusNode: sibling),
            ],
          ),
        ),
      ),
    );
    await tester.tap(find.byType(TerminalScreenView));
    await tester.pump();
    expect(focus.hasFocus, isTrue, reason: '前置条件：点屏幕后终端拿到焦点');
  }

  TerminalInputReceiverState receiverState(WidgetTester tester) =>
      tester.state<TerminalInputReceiverState>(
        find.byType(TerminalInputReceiver),
      );

  testWidgets('页面回调不认 Tab 时，接收器兜底发出 0x09 并返回 handled', (tester) async {
    await pumpSurface(
      tester,
      onKeyEvent: (FocusNode node, KeyEvent event) => KeyEventResult.ignored,
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();

    expect(sent, <String>['\t'],
        reason: 'Tab 必须变成 0x09 进发送端（zsh 补全靠它）');
    expect(sent.single.codeUnits, <int>[9]);
  });

  testWidgets('Tab 不被焦点遍历吃掉：焦点仍留在输入接收器上', (tester) async {
    await pumpSurface(
      tester,
      onKeyEvent: (FocusNode node, KeyEvent event) => KeyEventResult.ignored,
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();

    expect(focus.hasFocus, isTrue,
        reason: '焦点离开接收器就会断输入法连接（真机表现为冻结）');
    expect(sibling.hasFocus, isFalse, reason: 'Tab 不能把焦点挪到下一个控件');
    expect(FocusManager.instance.primaryFocus, focus);
  });

  testWidgets('页面已映射 Tab 时不重复发（一次按键恰好一个 \\t）', (tester) async {
    // 线上 `_onEngineKeyEvent` 的形状：经 escapeForLogicalKey 翻成字节并 return handled。
    await pumpSurface(
      tester,
      onKeyEvent: (FocusNode node, KeyEvent event) {
        final String? bytes = escapeForLogicalKey(event.logicalKey);
        if (bytes == null || bytes.isEmpty) return KeyEventResult.ignored;
        sent.add(bytes);
        return KeyEventResult.handled;
      },
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();

    expect(sent, <String>['\t'], reason: '页面发过一次就不能再兜底补发');
    expect(focus.hasFocus, isTrue);
  });

  testWidgets('冻结回归：连按 30 次 Tab 后焦点与输入法连接都还在', (tester) async {
    await pumpSurface(
      tester,
      onKeyEvent: (FocusNode node, KeyEvent event) => KeyEventResult.ignored,
    );
    final state = receiverState(tester);
    expect(state.hasInputConnection, isTrue, reason: '前置条件：连接已建立');

    for (var i = 0; i < 30; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    }
    await tester.pump();

    expect(sent.length, 30, reason: '30 次按键 = 30 个 0x09，不多不少');
    expect(sent.every((String s) => s == '\t'), isTrue);
    expect(focus.hasFocus, isTrue, reason: '30 次 Tab 之后焦点不能漂走');
    expect(FocusManager.instance.primaryFocus, focus);
    expect(state.hasInputConnection, isTrue,
        reason: '连接不能因为焦点变化被 _closeConnection() 断开');
    expect(tester.takeException(), isNull);
  });

  // ------------------------------- 页面级守卫（真机真正的拦截层）------------
  //
  // 上一版的拦截点在输入接收器的 `Focus.onKeyEvent` 上，组件测试全绿、真机
  // 仍然冻结：焦点一旦不在接收器身上（键位条按钮 / 路由 FocusScope / 输入法
  // 收走再还回来），Tab 就直接冒到 `WidgetsApp` 的默认 `Shortcuts`
  // （Tab → `NextFocusIntent`），接收器的回调根本不会被调用。
  // 线上改成用 `TerminalTabGuard` 包住整个终端页 —— 只要焦点还在本页子树里，
  // 它就在焦点链上、比默认 Shortcuts 更近。

  /// @brief 按线上终端页的装配方式挂树：守卫**在外**，接收器与一个可聚焦兄弟在内。
  Future<void> pumpGuarded(
    WidgetTester tester, {
    required KeyEventResult Function(FocusNode node, KeyEvent event) onKeyEvent,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: TerminalTabGuard(
          onTab: () => sent.add('\t'),
          child: Scaffold(
            body: Column(
              children: <Widget>[
                Expanded(
                  child: TerminalInputReceiver(
                    focusNode: focus,
                    tapToFocus: true,
                    onInsert: (String text) =>
                        sent.add(text.replaceAll('\n', '\r')),
                    onDelete: () => sent.add('\x7f'),
                    onAction: (TextInputAction action) {
                      if (action == TextInputAction.done) sent.add('\r');
                    },
                    onKeyEvent: onKeyEvent,
                    child: TerminalScreenView(
                      controller: screen,
                      theme: JuiceTerminalThemes.build(2),
                    ),
                  ),
                ),
                Focus(
                  focusNode: sibling,
                  child: const SizedBox(width: 8, height: 8),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('焦点不在接收器上时 Tab 照样发 0x09，且不被焦点遍历搬走', (tester) async {
    await pumpGuarded(
      tester,
      onKeyEvent: (FocusNode node, KeyEvent event) => KeyEventResult.ignored,
    );
    sibling.requestFocus();
    await tester.pump();
    expect(FocusManager.instance.primaryFocus, sibling,
        reason: '前置条件：焦点在接收器之外的页面子控件上');
    expect(focus.hasFocus, isFalse);
    expect(sent, isEmpty);

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();

    expect(sent, <String>['\t'],
        reason: '页面级守卫必须在焦点遍历之前把 Tab 翻成 0x09');
    expect(FocusManager.instance.primaryFocus, sibling,
        reason: '焦点被搬走 = 落到了默认 NextFocusIntent，真机就会冻结');
    expect(sibling.hasFocus, isTrue);
    expect(focus.hasFocus, isFalse, reason: '守卫不能顺手把焦点塞回接收器');
  });

  testWidgets('焦点在接收器上时守卫不重复发（一次按键恰好一个 \\t）', (tester) async {
    await pumpGuarded(
      tester,
      onKeyEvent: (FocusNode node, KeyEvent event) {
        final String? bytes = escapeForLogicalKey(event.logicalKey);
        if (bytes == null || bytes.isEmpty) return KeyEventResult.ignored;
        sent.add(bytes);
        return KeyEventResult.handled;
      },
    );
    await tester.tap(find.byType(TerminalScreenView));
    await tester.pump();
    expect(focus.hasFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();

    expect(sent, <String>['\t'], reason: '接收器已发过，守卫不能再补一刀');
    expect(focus.hasFocus, isTrue);
  });
}
