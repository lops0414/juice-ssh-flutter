import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import '../../app/settings_controller.dart';
import '../terminal_themes.dart';
import 'terminal_engine.dart';
import 'terminal_screen_view.dart';

/// @brief 把一次「逻辑按键」翻译成要写给引擎的转义序列。
///
/// 返回 `null` 表示这个键不归这里管（可打印字符由输入法文本通道送来）。
String? escapeForLogicalKey(LogicalKeyboardKey key) {
  if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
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

  /// @brief 隐藏输入接收器的文本缓冲；每次收完立刻清空。
  final TextEditingController _inputController = TextEditingController();

  /// @brief 「灌 200KB」的计时器：点击 → 第一帧补丁到达。
  Stopwatch? _floodWatch;

  /// @brief 等待首帧补丁的完成器；非 null 表示正在测洪峰响应。
  Completer<int>? _floodWaiter;

  /// @brief 洪峰中那次 `write('x')` 的计时器。
  Stopwatch? _inputWatch;

  /// @brief 等待洪峰中输入补丁的完成器。
  Completer<int>? _inputWaiter;

  /// @brief 输入翻译器（把按键/文本变成引擎字节）。
  late final DemoTerminalInput _input =
      DemoTerminalInput(sink: _sendToEngine);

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
    // 进页面就聚焦并顶出软键盘（和终端页一样：先让焦点 attach 稳下来）。
    unawaited(_showKeyboard());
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

  /// @brief 输入法送来文本时的回调：原样转发，然后清空缓冲。
  void _onTextChanged(String text) {
    if (text.isEmpty) return;
    _input.sendText(text);
    _inputController.clear();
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
  /// 焦点 attach 存在时序差：`requestFocus()` 之后立刻 `TextInput.show` 在部分
  /// 机型上会被忽略，所以中间留一点延迟，再 `unfocus()` → `requestFocus()`
  /// 强制走一次文本输入客户端 attach（与 `terminal_page.dart` 的 `_showSoftKeyboard`
  /// 同一套处理，那边不能改，这里只照抄做法）。
  Future<void> _showKeyboard() async {
    await Future<void>.delayed(const Duration(milliseconds: 80));
    if (!mounted) return;
    _inputFocus.requestFocus();
    await Future<void>.delayed(const Duration(milliseconds: 120));
    if (!mounted) return;
    _inputFocus.unfocus();
    _inputFocus.requestFocus();
    try {
      await SystemChannels.textInput.invokeMethod<void>('TextInput.show');
    } on Object {
      // widget test 里没有真实输入法通道，忽略即可。
    }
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
    final inputMs = await inputWaiter.future
        .timeout(const Duration(seconds: 5), onTimeout: () => -1);
    _floodWaiter = null;
    _inputWaiter = null;
    if (!mounted) return;
    final inputText = inputMs < 0 ? '5s 内无补丁' : '${inputMs}ms';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('灌 200KB：首帧补丁 ${floodMs}ms；洪峰中输入延迟 $inputText'),
      ),
    );
  }

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    _engine?.dispose();
    _controller.dispose();
    _inputFocus.dispose();
    _inputController.dispose();
    super.dispose();
  }

  /// @brief 隐藏输入接收器：1×1 透明 TextField，只负责把键/文本交出去。
  Widget _buildInputReceiver() {
    return SizedBox(
      width: 1,
      height: 1,
      child: Opacity(
        opacity: 0,
        child: Focus(
          onKeyEvent: _onKeyEvent,
          child: TextField(
            key: const ValueKey<String>('engine-demo-input'),
            focusNode: _inputFocus,
            controller: _inputController,
            autofocus: true,
            showCursor: false,
            enableInteractiveSelection: false,
            autocorrect: false,
            enableSuggestions: false,
            keyboardType: TextInputType.text,
            textInputAction: TextInputAction.done,
            style: const TextStyle(fontSize: 1, color: Color(0x00000000)),
            decoration: const InputDecoration.collapsed(hintText: ''),
            onChanged: _onTextChanged,
            onSubmitted: (_) => _sendToEngine('\r'),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('新终端引擎（实验）'),
        actions: <Widget>[
          TextButton(
            onPressed: _engine == null ? null : _flood,
            child: const Text('灌 200KB'),
          ),
        ],
      ),
      body: _error != null
          ? Center(child: Text('引擎启动失败：$_error'))
          : GestureDetector(
              // 键盘被系统收起后，点一下屏幕重新聚焦并弹出。
              onTap: () => unawaited(_showKeyboard()),
              behavior: HitTestBehavior.opaque,
              child: Column(
                children: <Widget>[
                  Expanded(
                    child: TerminalScreenView(
                      controller: _controller,
                      theme: _theme,
                      padding: const EdgeInsets.all(4),
                    ),
                  ),
                  _buildInputReceiver(),
                ],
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
  b.write('\x1b[32m演示结束\x1b[0m\r\n');
  return b.toString();
}
