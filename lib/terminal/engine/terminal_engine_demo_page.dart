import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import '../../app/settings_controller.dart';
import '../../app/system_ui.dart';
import '../terminal_themes.dart';
import 'terminal_engine.dart';
import 'terminal_screen_view.dart';
import 'terminal_selection.dart';

/// @brief 把一次「逻辑按键」翻译成要写给引擎的转义序列。
///
/// 返回 `null` 表示这个键不归这里管（可打印字符由输入法文本通道送来）。
String? escapeForLogicalKey(LogicalKeyboardKey key) {
  if (key == LogicalKeyboardKey.enter ||
      key == LogicalKeyboardKey.numpadEnter) {
    return '\r';
  }
  if (key == LogicalKeyboardKey.backspace) {
    return '\x7f';
  }
  if (key == LogicalKeyboardKey.arrowUp) {
    return '\x1b[A';
  }
  if (key == LogicalKeyboardKey.arrowDown) {
    return '\x1b[B';
  }
  if (key == LogicalKeyboardKey.arrowRight) {
    return '\x1b[C';
  }
  if (key == LogicalKeyboardKey.arrowLeft) {
    return '\x1b[D';
  }
  if (key == LogicalKeyboardKey.home) {
    return '\x1b[H';
  }
  if (key == LogicalKeyboardKey.end) {
    return '\x1b[F';
  }
  return null;
}

/// @brief demo 页的输入翻译器：按键 / 输入法文本 → 直接给引擎的字节串。
///
/// 单独抽出来是为了**不启动 isolate 就能测**映射关系（widget test 里引擎是
/// 异步启动的，断言不到 `write` 的载荷）。
class DemoTerminalInput {
  /// @brief 用给定的字节出口构造（真机上是 `engine.write`）。
  DemoTerminalInput({required this.sink});

  /// @brief 字节出口。
  final void Function(String bytes) sink;

  /// @brief 输入法送上来的字符（可能一次多个）原样转给引擎。
  void sendText(String text) {
    if (text.isEmpty) return;
    sink(text);
  }

  /// @brief 处理一个逻辑按键；返回 true 表示已消费。
  bool handleKey(LogicalKeyboardKey key) {
    final bytes = escapeForLogicalKey(key);
    if (bytes == null) return false;
    sink(bytes);
    return true;
  }
}

/// @brief 隐藏的文本输入接入口：自己持有 `TextInputConnection` 来顶出软键盘。
///
/// **这是线上终端页的做法**，逐条照抄过来的（那一页用的是 xterm 的
/// `TerminalView(focusNode: ...)`，它内部就是 `CustomTextEdit` 这一套：
/// `package:xterm/src/ui/custom_text_edit.dart`）：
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
/// 上一版用的是 `SizedBox(1×1) + Opacity(0) + TextField`：设备实测
/// `dumpsys input_method` 里 `mServedInputConnection=null`、`mImeWindowVis=0`、
/// `mInputShown=false` —— 那个隐藏 `TextField` **从未真正建立 TextInputConnection**
/// （1×1 零可见区域的接收器在真机上没拿到输入连接），于是后续所有
/// `TextInput.show` 都是空转，键盘当然不弹。
class DemoTextInput extends StatefulWidget {
  /// @brief 构造。
  const DemoTextInput({
    super.key,
    required this.focusNode,
    required this.child,
    required this.onInsert,
    required this.onDelete,
    required this.onAction,
    required this.onKeyEvent,
    this.autofocus = false,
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

  /// @brief 输入类型。
  final TextInputType inputType;

  /// @brief 动作键语义。
  final TextInputAction inputAction;

  @override
  State<DemoTextInput> createState() => DemoTextInputState();
}

/// @brief [DemoTextInput] 的状态：真正持有 `TextInputConnection` 的那一层。
class DemoTextInputState extends State<DemoTextInput> with TextInputClient {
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
  void didUpdateWidget(DemoTextInput oldWidget) {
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
    if (!_value.composing.isCollapsed) {
      return KeyEventResult.skipRemainingHandlers;
    }
    return widget.onKeyEvent(node, event);
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      focusNode: widget.focusNode,
      autofocus: widget.autofocus,
      onKeyEvent: _onKeyEvent,
      child: widget.child,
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
    if (!value.composing.isCollapsed) return;

    final text = value.text;
    if (text.length < _sentinel.text.length) {
      widget.onDelete();
    } else if (text.length > _sentinel.text.length) {
      final inserted = text.substring(_sentinel.text.length);
      if (inserted.isNotEmpty) widget.onInsert(inserted);
    }
    // 输入法是"整段回填"的：送完立刻把哨兵写回去，下一段还能按长度差判断。
    if (text != _sentinel.text) {
      _value = _sentinel;
      _connection?.setEditingState(_sentinel);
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

/// @brief 新渲染引擎（isolate 解析 + 自绘 painter）的可视化验证页。
///
/// 目的：不接 SSH 也能在真机上**肉眼**确认这条链路是活的：
/// `TerminalEngine.start()` → `engine.write(script)` → `engine.patches` →
/// `TerminalScreenController.applyPatch()` → `TerminalScreenView`（自绘）。
///
/// M3a 起加上键盘输入闭环：隐藏输入接收器把字符/功能键翻成字节交给
/// `engine.write()`，于是「键入 → isolate 解析 → 补丁 → 重绘」整条链路可验。
///
/// 若设置页入口没接上，可临时在 `main.dart` 里 push：
/// ```dart
/// Navigator.of(context).push(MaterialPageRoute<void>(
///   builder: (_) => const TerminalEngineDemoPage(),
/// ));
/// ```
class TerminalEngineDemoPage extends StatefulWidget {
  /// @brief 构造。
  const TerminalEngineDemoPage({super.key});

  @override
  State<TerminalEngineDemoPage> createState() => _TerminalEngineDemoPageState();
}

class _TerminalEngineDemoPageState extends State<TerminalEngineDemoPage> {
  /// @brief 引擎 isolate 宿主；启动完成前为 null。
  TerminalEngine? _engine;

  /// @brief 自绘屏幕的状态源（只吃引擎补丁，UI 侧零解析）。
  final TerminalScreenController _controller = TerminalScreenController();

  /// @brief 补丁订阅。
  StreamSubscription<ScreenPatch>? _sub;

  /// @brief 启动失败时的错误（用于显示，而不是白屏）。
  Object? _error;

  /// @brief 隐藏输入接收器的焦点（键盘/输入法都挂在它上面）。
  final FocusNode _inputFocus = FocusNode(debugLabel: 'engine-demo-input');

  /// @brief 隐藏输入接收器本身：自己持有 `TextInputConnection` 的那一层。
  ///
  /// 页面里的 `_showKeyboard()` 需要直接调它 `showKeyboard()`，所以用 GlobalKey
  /// 拿到 State（xterm 的 `TerminalView` 内部也是这么干的）。
  final GlobalKey<DemoTextInputState> _inputKey =
      GlobalKey<DemoTextInputState>();

  /// @brief 「灌 200KB」的计时器：点击 → 第一帧补丁到达。
  Stopwatch? _floodWatch;

  /// @brief 等待首帧补丁的完成器；非 null 表示正在测洪峰响应。
  Completer<int>? _floodWaiter;

  /// @brief 洪峰中那次 `write('x')` 的计时器。
  Stopwatch? _inputWatch;

  /// @brief 等待洪峰中输入补丁的完成器。
  Completer<int>? _inputWaiter;

  /// @brief 输入翻译器（把按键/文本变成引擎字节）。
  late final DemoTerminalInput _input = DemoTerminalInput(sink: _sendToEngine);

  /// @brief 当前选区（绝对行号坐标，见 [TerminalSelection]）；null = 没选。
  TerminalSelection? _selection;

  /// @brief 最近一次复制出来的文本（非 null 时界面上显示"已复制"角标）。
  String? _lastCopied;

  /// @brief 滚动请求的**目标起始行**（绝对行号）。
  ///
  /// 为什么不直接用 `_controller.firstLine`：拖动会连续发好几条请求，
  /// 补丁还没回来时 controller 里还是旧值，拿旧值当基准会**丢步**
  /// （连着拖三格只滚一格）。这里记住"用户想要的位置"，每次都从它累加。
  int? _pendingStart;

  /// @brief 引擎会话事件订阅（title / bell / mouseMode / 备用屏）。
  StreamSubscription<EngineEvent>? _eventSub;

  /// @brief 诊断条上的四个值（AVD 截图就是这几个字，见 [ _eventStrip ]）。
  String _evTitle = '';
  int _evBells = 0;
  String _evMouse = 'none';
  bool _evAlt = false;

  /// @brief 当前终端配色（与线上会话同一份主题构建逻辑）。
  ///
  /// 设置未初始化时（widget test / 独立调试入口）退回默认索引 2，
  /// 与 `settings_controller.dart` 里 `terminal:theme` 的 fallback 一致。
  TerminalTheme get _theme {
    var index = 2;
    try {
      index = SettingsController.instance.terminalThemeIndex;
    } on StateError {
      index = 2;
    }
    return JuiceTerminalThemes.build(
      index,
      surfaceOverlay: JuiceTerminalThemes.surfaceOverlay,
    );
  }

  @override
  void initState() {
    super.initState();
    unawaited(_boot());
    // 进页面就聚焦并顶出软键盘，但**必须在首帧之后**：`initState` 里焦点节点还没
    // 挂到焦点树上，那时 `requestFocus()` 会被静默丢弃（真机表现就是"进页面没键盘、
    // 点一下才有"）。这是排查过的坑之一，与线上终端页一致（那边是连上之后才弹，
    // 天然在首帧之后）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_showKeyboard());
    });
  }

  /// @brief 启动引擎、订阅补丁，然后灌入固定脚本。
  Future<void> _boot() async {
    try {
      final engine = await TerminalEngine.start(cols: 51, rows: 24);
      if (!mounted) {
        engine.dispose();
        return;
      }
      _engine = engine;
      _sub = engine.patches.listen(_onPatch);
      // 会话事件（清单 5.1–5.4）：引擎侧解析 OSC/BEL/鼠标模式/备用屏后经端口发来。
      _eventSub = engine.events.listen(_onEvent);
      engine.write(_script());
      setState(() {});
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = error);
    }
  }

  /// @brief 把字节交给引擎（引擎还没起来就丢掉，避免空指针）。
  void _sendToEngine(String bytes) {
    if (bytes.isEmpty) return;
    _engine?.write(bytes);
  }

  /// @brief 引擎会话事件 → 诊断条（title / 响铃次数 / 鼠标模式 / 备用屏）。
  ///
  /// 引擎侧只在**值变化**时发 title / mouseMode / 备用屏，所以这里不需要再去重；
  /// 响铃是"发生"而非"值"，每响一次计数 +1（与用户看到的通知次数一致）。
  void _onEvent(EngineEvent event) {
    debugPrint('[m3c] event $event');
    if (!mounted) return;
    setState(() {
      switch (event.kind) {
        case EngineEvent.kindTitle:
          _evTitle = event.text;
        case EngineEvent.kindBell:
          _evBells++;
        case EngineEvent.kindMouseMode:
          _evMouse = event.mouseMode.name;
        case EngineEvent.kindInteractiveProgram:
          _evAlt = event.interactive;
      }
    });
  }

  /// @brief 输入法提交的文本：换行统一翻成终端的 `\r`，再交给引擎。
  void _onInsertText(String text) {
    if (text.isEmpty) return;
    _input.sendText(text.replaceAll('\n', '\r'));
  }

  /// @brief 输入法要删一个字符（哨兵长度变短）：走退格转义序列。
  void _onDeleteText() {
    _sendToEngine('\x7f');
  }

  /// @brief 输入法的动作键：`done` 当回车用（与线上终端键栏一致）。
  void _onInputAction(TextInputAction action) {
    if (action == TextInputAction.done) _sendToEngine('\r');
  }

  /// @brief 隐藏接收器上的按键：只认按下/连发，翻译成转义序列。
  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    return _input.handleKey(event.logicalKey)
        ? KeyEventResult.handled
        : KeyEventResult.ignored;
  }

  /// @brief 聚焦隐藏接收器并请求系统弹出软键盘。
  ///
  /// **逐行照抄 `terminal_page.dart` 的 `_showSoftKeyboard()`**（那一页用户天天用，
  /// 是唯一可信的参照）：先抢焦点 → 80ms → `unfocus()` → 60ms → 再抢焦点
  /// （强制走一次文本输入客户端 attach，否则"键盘弹着但打字没反应"）→ 120ms →
  /// `TextInput.show` → 600ms → 再抢一次焦点 + 再 show 一次（补上"弹出输入法"与
  /// "客户端真正挂上"之间的时序差）。
  ///
  /// 与线上页唯一的差别是"谁持有连接"：线上是 xterm 的 `TerminalView`，这里是
  /// [DemoTextInput]；两处都在焦点到达时自己 `TextInput.attach`，所以这里的
  /// `TextInput.show` 不是空转。
  Future<void> _showKeyboard() async {
    _inputFocus.requestFocus();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    if (!mounted) return;
    _inputFocus.unfocus();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    if (!mounted) return;
    _inputFocus.requestFocus();
    await Future<void>.delayed(const Duration(milliseconds: 120));
    if (!mounted) return;
    _inputKey.currentState?.showKeyboard();
    await SystemChannels.textInput.invokeMethod<void>('TextInput.show');
    await Future<void>.delayed(const Duration(milliseconds: 600));
    if (!mounted) return;
    _inputFocus.requestFocus();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    if (!mounted) return;
    _inputKey.currentState?.showKeyboard();
    await SystemChannels.textInput.invokeMethod<void>('TextInput.show');
  }

  /// @brief 软键盘显隐切换：行为与线上终端键栏的 `Toggle Keyboard` 一致。
  ///
  /// 真实显隐状态**从原生侧查**（`WindowInsets.isVisible(ime())`），不自己记账：
  /// 用户用系统手势把键盘划下去之后，Dart 侧的记账会与真实状态失配，表现就是
  /// "这个键点了没反应"。查不到（非 Android / 通道未注册）时**总是弹**，
  /// 保证它作为兜底按钮一定能把键盘叫出来。
  Future<void> _toggleKeyboard() async {
    final visible = await JuiceSystemUi.isImeVisible();
    if (visible == true) {
      _inputFocus.unfocus();
      await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
      return;
    }
    await _showKeyboard();
  }

  /// @brief 每份补丁都先进 controller；测量中的话顺便结算延迟。
  void _onPatch(ScreenPatch patch) {
    _controller.applyPatch(patch);
    final floodWaiter = _floodWaiter;
    if (floodWaiter != null && !floodWaiter.isCompleted) {
      _floodWaiter = null;
      _floodWatch?.stop();
      floodWaiter.complete(_floodWatch?.elapsedMilliseconds ?? 0);
      return;
    }
    final inputWaiter = _inputWaiter;
    if (inputWaiter != null && !inputWaiter.isCompleted) {
      _inputWaiter = null;
      _inputWatch?.stop();
      inputWaiter.complete(_inputWatch?.elapsedMilliseconds ?? 0);
    }
  }

  /// @brief 洪峰写入：约 200KB（200B × 1000 行），再测洪峰中的输入延迟。
  ///
  /// 两段计时：
  /// 1. 点击 → 第一帧补丁到达（洪峰首帧）；
  /// 2. 灌完之后立刻 `write('x')` → 下一个补丁到达（洪峰中输入延迟）。
  ///    这段才是用户真正能感觉到的「键入到看见回显」的耗时——输入排在
  ///    200KB 背后，队列排空之前它的回显是进不来的。
  Future<void> _flood() async {
    final engine = _engine;
    if (engine == null || _floodWaiter != null) return;

    final floodWaiter = Completer<int>();
    final inputWaiter = Completer<int>();
    _floodWaiter = floodWaiter;
    _inputWaiter = inputWaiter;
    _floodWatch = Stopwatch()..start();
    final chunk = '${'a' * 200}\r\n';
    for (var i = 0; i < 1000; i++) {
      engine.write(chunk);
    }
    // 队列已塞满：紧接着写一个字节，计时从这次写入到下一个补丁到达。
    _inputWatch = Stopwatch()..start();
    engine.write('x');

    final floodMs = await floodWaiter.future;
    final inputMs = await inputWaiter.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => -1,
    );
    _floodWaiter = null;
    _inputWaiter = null;
    if (!mounted) return;
    final inputText = inputMs < 0 ? '5s 内无补丁' : '${inputMs}ms';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        // 两个毫秒数是这个按钮存在的理由，必须留在屏幕上足够久（截图取证）。
        content: Text('灌 200KB：首帧补丁 ${floodMs}ms；洪峰中输入延迟 $inputText'),
        duration: const Duration(seconds: 6),
      ),
    );
  }

  /// @brief 竖直拖动 → 引擎滚动请求。
  ///
  /// [lines] 由 [TerminalScreenView] 按格子高度换算好：正数向底部（新内容），
  /// 负数向历史。请求是"绝对行号"的，所以连续拖动不会累积误差；
  /// 翻过实时位置就转成 `scrollToBottom()`（回到自动跟随）。
  void _scrollBy(int lines) {
    final engine = _engine;
    if (engine == null || lines == 0) return;
    final maxStart = _controller.historyLines;
    final base = _pendingStart ?? _controller.firstLine;
    final target = (base + lines).clamp(0, maxStart);
    _pendingStart = target;
    if (target >= maxStart) {
      engine.scrollToBottom();
      return;
    }
    engine.scrollTo(fromLine: target, count: _controller.rowsCount);
  }

  /// @brief 回到实时跟随（底部）。
  void _backToBottom() {
    _pendingStart = null;
    _engine?.scrollToBottom();
    setState(() => _selection = null);
  }

  /// @brief 选区变化（长按按下 / 拖动中）：只更新画面，不发请求。
  void _onSelectionChanged(TerminalSelection selection) {
    setState(() => _selection = selection);
  }

  /// @brief 松手：把选区里的 cell 还原成文本并写进系统剪贴板。
  ///
  /// 还原规则见 [selectionToText]（宽字符整字、跳过占位格、裁行尾空白）。
  /// 剪贴板写成功后给两个反馈：界面上的"已复制"角标（截图能抓到）
  /// 与一条 SnackBar；另外打一行日志，方便在 AVD 上用 `logcat` 核对内容
  /// （新版 Android 的 `dumpsys clipboard` 不一定打印文本）。
  Future<void> _copySelection() async {
    final selection = _selection;
    if (selection == null) return;
    final text = selectionToText(
      cellRows: _controller.cellRows,
      firstLine: _controller.firstLine,
      cols: _controller.cols,
      selection: selection,
    );
    if (text.isEmpty) return;
    await writeClipboard(text);
    debugPrint(
      '[m3b] copied ${text.length} chars: '
      '${text.replaceAll('\n', r'\n')}',
    );
    if (!mounted) return;
    setState(() => _lastCopied = text);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已复制 ${text.length} 字符'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    unawaited(_eventSub?.cancel());
    _engine?.dispose();
    _controller.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  /// @brief 左上角"已上翻 N 行 · 回到底部"角标；没上翻时不显示。
  ///
  /// 这里同时是"回到实时"的唯一入口：点它 → `scrollToBottom()`，
  /// 引擎把窗口推回底部并恢复自动跟随。手势细节见 [DemoBackToBottomChip]。
  Widget _scrollChip(int offset) =>
      DemoBackToBottomChip(offset: offset, onTap: _backToBottom);

  /// @brief 右上角"已复制"角标：复制成功后出现，点一下消失。
  ///
  /// 为什么不用纯 SnackBar：SnackBar 两秒就走了，`adb shell screencap`
  /// 抓不到；角标会留到下一次复制/点击，截图才算证据。
  Widget _copiedChip() {
    final copied = _lastCopied;
    if (copied == null) return const SizedBox.shrink();
    return Material(
      color: const Color(0xCC2E7D32),
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        key: const ValueKey<String>('demo-copied'),
        borderRadius: BorderRadius.circular(16),
        onTap: () => setState(() => _lastCopied = null),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Text(
            '已复制 ${copied.length} 字符',
            style: const TextStyle(color: Colors.white, fontSize: 12),
          ),
        ),
      ),
    );
  }

  /// @brief 会话事件诊断条 + 三个灌入按钮（AVD 实测 5.1–5.4 的证据来源）。
  ///
  /// 每项只在**值变化**时才动（引擎侧去重）：连点「BEL」次数会涨，但 title=/mouse=
  /// 不会重复变化 —— 截图能同时证明"值变了有事件"与"重复值不再发"（后者另有单测）。
  Widget _eventStrip() {
    return Container(
      key: const ValueKey<String>('demo-events'),
      color: const Color(0xFF202020),
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              'title=$_evTitle bell=$_evBells mouse=$_evMouse alt=$_evAlt',
              style: const TextStyle(color: Colors.white, fontSize: 11),
            ),
          ),
          TextButton(
            key: const ValueKey<String>('demo-inject-title'),
            onPressed: _engine == null
                ? null
                : () => _sendToEngine('\x1b]0;MYTITLE\x07'),
            child: const Text('OSC标题'),
          ),
          TextButton(
            key: const ValueKey<String>('demo-inject-bell'),
            onPressed: _engine == null ? null : () => _sendToEngine('\x07'),
            child: const Text('BEL'),
          ),
          TextButton(
            key: const ValueKey<String>('demo-inject-mouse'),
            onPressed: _engine == null
                ? null
                : () => _sendToEngine('\x1b[?1000h'),
            child: const Text('鼠标'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('新终端引擎（实验）'),
        actions: <Widget>[
          // 兜底：软键盘怎么都唤不起来时，这个键必须能把它叫出来
          // （行为与线上终端键栏的 `Toggle Keyboard` 一致：可见就收起，不可见就弹）。
          TextButton(
            key: const ValueKey<String>('engine-demo-keyboard'),
            onPressed: () => unawaited(_toggleKeyboard()),
            child: const Text('键盘'),
          ),
          // 「灌 200KB」不再放 AppBar：M3b 重排 Stack 时它被留在标题右侧，
          // 窄屏上被常驻的「键盘」按钮挤掉，真机上肉眼直接看不见。
          // 现在挪到画面右下角独立一层（`demo-flood`），见下面的 Stack。
        ],
      ),
      body: _error != null
          ? Center(child: Text('引擎启动失败：$_error'))
          : SizedBox.expand(
              child: Stack(
                children: <Widget>[
                  // "点一下屏幕抢焦点、弹软键盘"只铺在这一层（与线上终端页一致）。
                  //
                  // 关键：角标**不在**这棵子树里。`Stack` 的命中测试从上往下找，
                  // 只有**最上面**命中的那个子节点进 HitTestResult —— 点中角标
                  // 时外层这个 GestureDetector 连命中路径都进不去，所以
                  // `onTap`（抢焦点弹键盘）不会被顺带触发，更不会"赢"走这次点击。
                  // 这正是上一版"点角标没反应、键盘反而弹出来"的根因：
                  // 当时角标在 GestureDetector 的子树里，和外层 `onTap` 一起
                  // 进手势竞技场，靠"内层先入竞技场"的默认仲裁碰运气。
                  Positioned.fill(
                    child: DemoTapToFocus(
                      onTap: () => unawaited(_showKeyboard()),
                      // 隐藏输入接收器**包住整块内容**：它自己持有 TextInputConnection，
                      // 焦点的几何位置就是这一整块可见区域 —— 这样输入法不会因为
                      // "编辑框不可见/尺寸为零"而忽略显示请求。
                      child: DemoTextInput(
                        key: _inputKey,
                        focusNode: _inputFocus,
                        autofocus: true,
                        onInsert: _onInsertText,
                        onDelete: _onDeleteText,
                        onAction: _onInputAction,
                        onKeyEvent: _onKeyEvent,
                        child: Column(
                          children: <Widget>[
                            _eventStrip(),
                            Expanded(
                              child: TerminalScreenView(
                                controller: _controller,
                                theme: _theme,
                                padding: const EdgeInsets.all(4),
                                selection: _selection,
                                onScrollLines: _scrollBy,
                                onSelectionChanged: _onSelectionChanged,
                                onSelectionEnd: () =>
                                    unawaited(_copySelection()),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  // 角标层：在抢焦点区域**之上**，独立命中。
                  // 回看位置角标 + "回到底部"：只在真的上翻了才出现，
                  // 依赖 controller 的滚动状态，所以要跟着它重建。
                  Positioned(
                    left: 8,
                    top: 8,
                    child: AnimatedBuilder(
                      animation: _controller,
                      builder: (context, _) =>
                          _scrollChip(_controller.scrollOffset),
                    ),
                  ),
                  Positioned(right: 8, top: 8, child: _copiedChip()),
                  // 「灌 200KB」：M3b 重排 Stack 时被漏在 AppBar 里（窄屏上被
                  // 标题/「键盘」挤没），用户实测"按钮不见了"。挪到右下角独立
                  // 一层，命中区与角标同样独立，点击不会顺带抢焦点弹键盘。
                  Positioned(
                    right: 8,
                    bottom: 8,
                    child: DemoFloodButton(
                      key: const ValueKey<String>('demo-flood'),
                      enabled: _engine != null,
                      onPressed: () => unawaited(_flood()),
                    ),
                  ),
                ],
              ),
            ),
    );
  }
}

/// @brief 铺满整屏的"点一下抢焦点、弹软键盘"区域。
///
/// 单独抽成 widget 是为了让它和角标层能被**分开测试**：这一层必须铺满屏幕，
/// 但绝不能把角标的手势吃掉（见 [DemoBackToBottomChip]）。
class DemoTapToFocus extends StatelessWidget {
  const DemoTapToFocus({super.key, required this.onTap, required this.child});

  /// 点空白处：重新聚焦隐藏接收器并请求输入法显示。
  final VoidCallback onTap;

  /// 被这层手势包住的内容（终端画面 + 隐藏输入接收器）。
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      // `opaque`：整块矩形都是命中区（否则空隙会落到下层/无人处理）。
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: child,
    );
  }
}

/// @brief 左上角"已上翻 N 行 · 回到底部"角标。
///
/// 点它 = 回到实时跟随（引擎 `scrollToBottom()`）。这个角标是回到底部的
/// **唯一入口**，所以它的可点性是硬要求，靠两条保证：
///
/// 1. **位置**：它在页面 [Stack] 里是独立的兄弟层，不在 [DemoTapToFocus]
///    的子树内 —— 点中它时外层的 `onTap` 根本不参与命中测试，
///    所以不会顺带抢焦点弹键盘；
/// 2. **命中面积**：自身套一层 `GestureDetector(behavior: opaque)`，
///    整个角标矩形（含圆角外的四个角）都算命中，小角标也不怕点偏。
///
/// 之前的实现是"Material + InkWell"直接放在抢焦点区域的子树里：两次点击
/// 都进了同一个手势竞技场，靠默认仲裁碰运气，真机上表现为"点了没反应"。
class DemoBackToBottomChip extends StatelessWidget {
  const DemoBackToBottomChip({
    super.key,
    required this.offset,
    required this.onTap,
  });

  /// 已上翻的行数；`<= 0`（已在底部）时不显示 —— 回到底部后角标必须消失。
  final int offset;

  /// 点一下：滚回底部。
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    if (offset <= 0) return const SizedBox.shrink();
    return GestureDetector(
      key: const ValueKey<String>('demo-back-to-bottom'),
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Material(
        color: const Color(0xCC000000),
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Text(
              '↑ 已上翻 $offset 行 · 回到底部',
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
          ),
        ),
      ),
    );
  }
}

/// @brief 右下角的「灌 200KB」按钮（洪峰首帧 / 洪峰中输入延迟的唯一入口）。
///
/// 为什么搬出 AppBar：M3b 重排 [Stack] 之后，标题「新终端引擎（实验）」加上
/// 常驻的「键盘」按钮已经吃满横排宽度，窄屏真机上这个按钮被挤出屏幕 ——
/// 用户实测"按钮不见了"，而 widget 测试用的 800×600 画布却仍然测得到。
/// 现在它是 [Stack] 的兄弟层：位置固定、命中区固定，截图里永远可见，
/// 也不会和"点屏幕抢焦点"的外层手势打架。
class DemoFloodButton extends StatelessWidget {
  /// @brief 构造。
  const DemoFloodButton({
    super.key,
    required this.onPressed,
    this.enabled = true,
  });

  /// @brief 点一下：灌 200KB 并开始计时。
  final VoidCallback onPressed;

  /// @brief 引擎没起来时置灰（与原来 AppBar 里 `_engine == null` 的禁用一致）。
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: enabled ? const Color(0xCC1565C0) : const Color(0x66888888),
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: enabled ? onPressed : null,
        child: const Padding(
          padding: EdgeInsets.symmetric(horizontal: 16, vertical: 9),
          child: Text(
            '灌 200KB',
            style: TextStyle(color: Colors.white, fontSize: 13),
          ),
        ),
      ),
    );
  }
}

/// @brief 固定演示脚本：覆盖颜色/属性/中文/树形输出，方便一眼看出 painter 是否生效。
String _script() {
  final b = StringBuffer();
  b.write('新终端引擎演示 isolate + 自绘 painter\r\n');
  b.write('普通文本 normal text 0123456789\r\n');
  b.write('\x1b[31m红色 red\x1b[0m\r\n');
  b.write('\x1b[1;32m粗体绿 bold green\x1b[0m\r\n');
  b.write('\x1b[4m下划线 underline\x1b[0m\r\n');
  b.write('\x1b[7m反显 reverse\x1b[0m\r\n');
  b.write('\x1b[38;5;196m256 色红 color 196\x1b[0m\r\n');
  b.write('中文测试 中文测试\r\n');
  b.write('project/\r\n');
  const entries = <String>[
    'src/main.dart',
    'src/app.dart',
    'src/terminal/engine/terminal_engine.dart',
    'src/terminal/engine/terminal_screen_view.dart',
    'test/types/rows/001/row',
    'test/types/rows/002/row',
    'a/b/c/d/e/f/g.txt',
    'aaaaaaaaaaaaaaaaaaaaaaaa/bbbbbbbbbbbbbbbbbbbb',
  ];
  for (var i = 0; i < 20; i++) {
    b.write('├── ${entries[i % entries.length]}\r\n');
  }
  // 回看验证用的历史行：24 行的窗口装不下，初始只看到最后几条，
  // 上翻（手指下滑）就能看到前面的 —— 滚动是否真的生效，肉眼与截图都能判。
  for (var i = 0; i < 40; i++) {
    b.write('历史行 ${i.toString().padLeft(2, '0')} · 回看验证\r\n');
  }
  b.write('\x1b[32m演示结束\x1b[0m\r\n');
  return b.toString();
}
