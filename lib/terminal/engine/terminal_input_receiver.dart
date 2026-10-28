import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../debug/input_diag.dart';

/// @brief 隐藏的文本输入接入口：自己持有 `TextInputConnection` 来顶出软键盘。
///
/// 这是**真实终端页（`terminal_page.dart` 的新引擎路径）与 demo 页共用**的输入层，
/// 逐条照抄旧路径 xterm `TerminalView` 内部的 `CustomTextEdit`
/// （`package:xterm/src/ui/custom_text_edit.dart`）：
///
/// * 焦点落到 [focusNode] 上时**自己**调 `TextInput.attach(this, config)` 建连，
///   而不是指望某个隐藏 `TextField` 会替我们建连；
/// * 建连之后先 `setEditableSizeAndTransform` / `setCaretRect` 把编辑框的几何位置
///   交给系统，再 `show()` —— 顺序反了、或者缺几何信息，部分输入法（本机是 OPPO
///   自带的搜狗安全输入法 `com.sohu.inputmethod.sogouoem`）会认为编辑框不可见而
///   直接忽略"显示"请求；
/// * 删字符靠"两空格哨兵"识别（Android 的输入法是整段回填文本，只比长度差），
///   与 xterm 的 `deleteDetection: true` 一致。
///
/// 为什么必须由它自己持有连接：M3c 把新引擎接进真实终端页之后，那一页**不再有**
/// `TerminalView`，旧路径的 `_terminalFocus` 也就没有可 attach 的输入客户端了。
/// 真机表现就是用户实测的「键盘弹出来了、打字完全没反应」—— `dumpsys input_method`
/// 里 `mServedInputConnection=null`，所有 `TextInput.show` 都是空转。
class TerminalInputReceiver extends StatefulWidget {
  /// @brief 构造。
  const TerminalInputReceiver({
    super.key,
    required this.focusNode,
    required this.child,
    required this.onInsert,
    required this.onDelete,
    required this.onAction,
    required this.onKeyEvent,
    this.autofocus = false,
    this.tapToFocus = false,
    this.inputType = TextInputType.text,
    this.inputAction = TextInputAction.done,
  });

  /// @brief 焦点节点（页面外面用 `requestFocus()` 抢焦点）。
  final FocusNode focusNode;

  /// @brief 包住整块内容的子控件（焦点挂在它上面，按键事件往下冒泡）。
  final Widget child;

  /// @brief 输入法提交了一段文本（组词结束后的整段增量）。
  final void Function(String text) onInsert;

  /// @brief 输入法删掉了一个字符（哨兵长度变短）。
  final void Function() onDelete;

  /// @brief 输入法按了动作键（回车/done）。
  final void Function(TextInputAction action) onAction;

  /// @brief 硬件键/软键盘按键事件。
  final KeyEventResult Function(FocusNode node, KeyEvent event) onKeyEvent;

  /// @brief 进页面是否自动抢焦点。
  final bool autofocus;

  /// @brief 是否把**轻点**也翻成「抢焦点 + 建连 + 弹键盘」。
  ///
  /// 线上终端页必须打开：旧路径里"点屏幕弹键盘"是 xterm `TerminalView` 内部的
  /// 轻点处理做的，新路径没有那一层，只能在这里补。手势层用
  /// `HitTestBehavior.translucent`：只把自己加进命中链、**不挡**子控件，
  /// 于是 `TerminalScreenView` 的长按选区 / 竖向拖动照旧参与手势竞技场；
  /// 竞技场里真正赢下来的那次**单击**才弹键盘（长按不会顺带抢焦点）。
  final bool tapToFocus;

  /// @brief 输入类型。
  final TextInputType inputType;

  /// @brief 动作键语义。
  final TextInputAction inputAction;

  @override
  State<TerminalInputReceiver> createState() => TerminalInputReceiverState();
}

/// @brief [TerminalInputReceiver] 的状态：真正持有 `TextInputConnection` 的那一层。
class TerminalInputReceiverState extends State<TerminalInputReceiver>
    with TextInputClient {
  /// @brief 当前文本输入连接（与系统输入法之间的那根管子）。
  TextInputConnection? _connection;

  /// @brief 最近一次从输入法收到的编辑值（组词状态判断用）。
  TextEditingValue _value = _sentinel;

  /// @brief 两空格哨兵：删除时长度变短，据此区分"删"和"写"。
  static const TextEditingValue _sentinel = TextEditingValue(
    text: '  ',
    selection: TextSelection.collapsed(offset: 2),
  );

  @override
  void initState() {
    super.initState();
    widget.focusNode.addListener(_onFocusChanged);
  }

  @override
  void didUpdateWidget(TerminalInputReceiver oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.focusNode != oldWidget.focusNode) {
      oldWidget.focusNode.removeListener(_onFocusChanged);
      widget.focusNode.addListener(_onFocusChanged);
    }
  }

  @override
  void dispose() {
    widget.focusNode.removeListener(_onFocusChanged);
    _closeConnection();
    super.dispose();
  }

  /// @brief 是否已经与输入法建连（`true` 才说明 `show()` 有意义）。
  bool get hasInputConnection => _connection?.attached ?? false;

  /// @brief 请求软键盘：还没焦点就先抢焦点，有焦点就直接建连 + 显示。
  void requestKeyboard() {
    if (widget.focusNode.hasFocus) {
      _openConnection();
    } else {
      widget.focusNode.requestFocus();
    }
  }

  /// @brief 直接要求输入法显示（连接已在的话只做 `show()`）。
  void showKeyboard() {
    _openConnection();
  }

  /// @brief 把编辑框的几何位置告诉系统（输入法据此决定要不要弹）。
  void setEditableRect(Rect rect, Rect caretRect) {
    final connection = _connection;
    if (connection == null || !connection.attached) return;
    connection.setEditableSizeAndTransform(
      rect.size,
      Matrix4.translationValues(rect.left, rect.top, 0),
    );
    connection.setCaretRect(caretRect);
  }

  /// @brief 焦点变化：有焦点就建连并显示，没焦点就断开。
  void _onFocusChanged() {
    if (widget.focusNode.hasFocus) {
      _openConnection();
    } else {
      _closeConnection();
    }
  }

  /// @brief 建连（必要时）并让输入法显示。
  void _openConnection() {
    final existing = _connection;
    if (existing != null && existing.attached) {
      // 已建连：只要求显示，并补一次几何信息。
      _pushEditableRect();
      existing.show();
      InputDiag.log('ime_show', <String, Object?>{'attached': 1});
      return;
    }
    final connection = TextInput.attach(
      this,
      TextInputConfiguration(
        inputType: widget.inputType,
        inputAction: widget.inputAction,
        autocorrect: false,
        enableSuggestions: false,
        enableIMEPersonalizedLearning: false,
      ),
    );
    _connection = connection;
    InputDiag.log('ime_attach', <String, Object?>{
      'focus': widget.focusNode.hasFocus ? 1 : 0,
    });
    // 顺序与 xterm 的 `CustomTextEdit._openInputConnection` 一致：
    // 先 show()，再补编辑状态与几何（两条消息都在同一条通道上按序送达）。
    connection.show();
    connection.setEditingState(_sentinel);
    _pushEditableRect();
  }

  /// @brief 断开与输入法的连接。
  void _closeConnection() {
    final connection = _connection;
    if (connection == null) return;
    if (connection.attached) connection.close();
    _connection = null;
  }

  /// @brief 用当前渲染尺寸补一次"编辑框在窗口里的哪个位置、多大"。
  ///
  /// 坐标必须是**窗口坐标**（与 `EditableText` 里 `setEditableSizeAndTransform`
  /// 的用法一致），所以用 `localToGlobal` 取左上角，而不是 (0,0)。
  void _pushEditableRect() {
    final box = context.findRenderObject();
    var origin = Offset.zero;
    var size = const Size(1, 1);
    if (box is RenderBox && box.hasSize && !box.size.isEmpty) {
      origin = box.localToGlobal(Offset.zero);
      size = box.size;
    }
    setEditableRect(
      origin & size,
      Rect.fromLTWH(origin.dx, origin.dy + size.height - 1, 1, 1),
    );
  }

  /// @brief 按键事件：组词过程中不抢键（交给输入法），否则交回页面。
  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    // Tab 必须在**焦点遍历之前**被吃掉，也不能交给下面的组词守卫。
    //
    // 真机上同一根因的两个缺陷（用户实测）：
    // * 软键盘上按 Tab 弹不出 zsh 补全 —— 事件一路 `ignored` 冒到 `WidgetsApp`
    //   的默认 `Shortcuts`（Tab → `NextFocusIntent`），`\t` 一次都没发出去；
    // * 用 Hacker's Keyboard 按 Tab 整个终端冻结 —— 焦点被遍历移走，本类的
    //   `_onFocusChanged` 立刻 `_closeConnection()`，键盘连接断开、焦点在页面
    //   控件之间循环。
    //
    // 所以这里先认 Tab，并且**无论页面回调认不认都返回 `handled`**：页面已处理
    // （线上 `_onEngineKeyEvent` 经 `escapeForLogicalKey` 把 Tab 翻成 `\t`，
    // 日志里记 `src=key`）就不再补发；页面没处理（demo 页 / 单测里回调恒为
    // `ignored`）就补发一个 0x09。一次按键恰好一个 0x09。
    if (event.logicalKey == LogicalKeyboardKey.tab) {
      if (event is! KeyUpEvent) {
        final KeyEventResult pageResult = widget.onKeyEvent(node, event);
        if (pageResult != KeyEventResult.handled) {
          widget.onInsert('\t');
        }
      }
      // 抬起事件也要吃掉：留给遍历只会在按下已经处理过之后再动一次焦点。
      return KeyEventResult.handled;
    }
    if (!_value.composing.isCollapsed) {
      // 埋点：组词状态下硬件键被吞掉。若日志里这条一直出现、后面又没有
      // `input`/`send`，就是"打字完全没反馈"的直接证据。
      InputDiag.log('key_swallowed', <String, Object?>{
        'key': event.logicalKey.keyLabel,
        'composing': _value.composing,
      });
      return KeyEventResult.skipRemainingHandlers;
    }
    return widget.onKeyEvent(node, event);
  }

  @override
  Widget build(BuildContext context) {
    final focused = Focus(
      focusNode: widget.focusNode,
      autofocus: widget.autofocus,
      onKeyEvent: _onKeyEvent,
      child: widget.child,
    );
    if (!widget.tapToFocus) return focused;
    return GestureDetector(
      // translucent：只把自己加进命中链，**不拦截**子控件（`TerminalScreenView`
      // 的长按选区 / 竖向拖动照旧在手势竞技场里），赢下单击时才弹键盘。
      behavior: HitTestBehavior.translucent,
      onTap: requestKeyboard,
      child: focused,
    );
  }

  @override
  TextEditingValue? get currentTextEditingValue => _value;

  @override
  AutofillScope? get currentAutofillScope => null;

  @override
  void updateEditingValue(TextEditingValue value) {
    _value = value;
    // 组词中（拼音还没选字）：先不往引擎送，等提交。
    if (!value.composing.isCollapsed) {
      InputDiag.inputDrop('composing', <String, Object?>{
        'len': value.text.length,
        'codes': InputDiag.codeList(value.text),
        'composing': value.composing.toString(),
      });
      return;
    }

    final text = value.text;
    if (text.length < _sentinel.text.length) {
      // 删除也算"按键进入接收器"：记 DEL 的字符码，和插入同一列口径。
      InputDiag.inputIn('ime-del', '\x7f');
      widget.onDelete();
    } else if (text.length > _sentinel.text.length) {
      final inserted = text.substring(_sentinel.text.length);
      if (inserted.isNotEmpty) {
        InputDiag.inputIn('ime', inserted);
        widget.onInsert(inserted);
      }
    } else if (text != _sentinel.text) {
      // 长度与哨兵相同、内容却不同：老的"只比长度"逻辑会**静默丢掉**这个字符。
      // 先只记录、不改行为 —— 日志里 `why=same-length` 反复出现才说明这是真凶。
      InputDiag.inputDrop('same-length', <String, Object?>{
        'len': text.length,
        'codes': InputDiag.codeList(text),
      });
    }
    // 输入法是"整段回填"的：送完立刻把哨兵写回去，下一段还能按长度差判断。
    if (text != _sentinel.text) {
      _value = _sentinel;
      _connection?.setEditingState(_sentinel);
      InputDiag.log('ime_reset', <String, Object?>{'len': text.length});
    }
  }

  @override
  void performAction(TextInputAction action) => widget.onAction(action);

  @override
  void connectionClosed() {
    _connection = null;
  }

  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {}

  @override
  void showAutocorrectionPromptRect(int start, int end) {}

  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {}

  @override
  void insertTextPlaceholder(Size size) {}

  @override
  void removeTextPlaceholder() {}

  @override
  void showToolbar() {}
}