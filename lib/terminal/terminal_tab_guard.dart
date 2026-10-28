import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// @brief 「终端页要一个 Tab」的意图。占位类型，只在本页内被派发。
class TerminalTabIntent extends Intent {
  /// @brief 构造。
  const TerminalTabIntent();
}

/// @brief 把 [TerminalTabIntent] 翻成"给远端发一个 0x09"。
class SendTabAction extends Action<TerminalTabIntent> {
  /// @brief 构造。
  SendTabAction(this.onSend);

  /// @brief 真正把 `\t` 交给页面（线上是 `_sendInput('\t', ...)` → SSH）。
  final VoidCallback onSend;

  /// `Action.consumesKey` 默认 true：匹配到就返回 `handled`，键事件不再往上冒。
  @override
  Object? invoke(TerminalTabIntent intent) {
    onSend();
    return null;
  }
}

/// @brief 在**整页**这一层吃掉 Tab：发 0x09，绝不让它走到默认 `Shortcuts`。
///
/// ## 为什么不在输入接收器的 `Focus.onKeyEvent` 里认
///
/// 上一版就是这么做的（见 `terminal_input_receiver.dart` 的 `_onKeyEvent`），
/// 组件测试全绿、真机仍然冻结。原因是在真机上 **Tab 根本走不到那个节点**：
/// 接收器只有真的拿到 `primaryFocus` 时才在焦点链上；焦点一旦不在它身上
/// （键位条按钮、路由的 `FocusScope`、输入法收走按键后又还回来的那一刻），
/// 事件就直接冒到 `WidgetsApp` 的默认 `Shortcuts`（Tab → `NextFocusIntent`），
/// 焦点被焦点遍历搬走 —— 表现为 `\t` 一次都没发（zsh 补全弹不出来）、
/// 输入法连接被 `_closeConnection()` 断掉、整个终端冻结。
///
/// `Shortcuts` 展开成一个 `Focus(canRequestFocus: false)`，只要焦点还在**本页
/// 子树里**，它就一定在焦点链上，而且比 `WidgetsApp` 那层更靠近焦点、先拿到
/// 事件。所以这一层是"整页兜底"：无论焦点落在哪个子控件上，Tab 都变成 0x09。
///
/// ## 为什么不改 `MaterialApp.shortcuts`
///
/// `WidgetsApp` 写的是 `shortcuts: widget.shortcuts ?? WidgetsApp.defaultShortcuts`
/// （见 flutter/lib/src/widgets/app.dart:1820）——传进去的 map 会**整体替换**
/// 默认快捷键表，全应用的文本编辑快捷键（Ctrl+A/C/V 之类）都会跟着一起消失。
/// 作用域收到终端页这一棵子树，才能既拦住 Tab 又不影响别处。
class TerminalTabGuard extends StatelessWidget {
  /// @brief 构造。[onTab] 在 Tab 按下（含长按重复）时被调用一次。
  const TerminalTabGuard({
    super.key,
    required this.onTab,
    required this.child,
  });

  /// @brief Tab 被按下时要做什么（线上：给 SSH 发 `\t`）。
  final VoidCallback onTab;

  /// @brief 被保护的子树（终端页整棵）。
  final Widget child;

  /// Tab 与 Shift+Tab 都收：后者本复刻没有对应的 back-tab 序列，按用户口径
  /// 统一发 0x09，胜过让它去搬焦点。`SingleActivator` 默认要求未按修饰键，
  /// 所以 Shift+Tab 必须单列一条。
  static final Map<ShortcutActivator, Intent> _shortcuts =
      <ShortcutActivator, Intent>{
    const SingleActivator(LogicalKeyboardKey.tab): const TerminalTabIntent(),
    const SingleActivator(LogicalKeyboardKey.tab, shift: true):
        const TerminalTabIntent(),
  };

  @override
  Widget build(BuildContext context) {
    return Shortcuts(
      shortcuts: _shortcuts,
      child: Actions(
        actions: <Type, Action<Intent>>{
          TerminalTabIntent: SendTabAction(onTab),
        },
        child: child,
      ),
    );
  }
}
