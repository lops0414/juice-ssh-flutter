import 'dart:async';

import 'package:flutter/material.dart';
import 'package:xterm/xterm.dart';

import '../../app/settings_controller.dart';
import '../terminal_themes.dart';
import 'terminal_engine.dart';
import 'terminal_screen_view.dart';

/// @brief 新渲染引擎（isolate 解析 + 自绘 painter）的可视化验证页。
///
/// 目的：不接 SSH 也能在真机上**肉眼**确认这条链路是活的：
/// `TerminalEngine.start()` → `engine.write(script)` → `engine.patches` →
/// `TerminalScreenController.applyPatch()` → `TerminalScreenView`（自绘）。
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

  /// @brief 「灌 200KB」的计时器：点击 → 第一帧补丁到达。
  Stopwatch? _floodWatch;

  /// @brief 等待首帧补丁的完成器；非 null 表示正在测洪峰响应。
  Completer<int>? _floodWaiter;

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

  /// @brief 每份补丁都先进 controller；测量中的话顺便结算首帧耗时。
  void _onPatch(ScreenPatch patch) {
    _controller.applyPatch(patch);
    final waiter = _floodWaiter;
    if (waiter != null && !waiter.isCompleted) {
      _floodWaiter = null;
      _floodWatch?.stop();
      waiter.complete(_floodWatch?.elapsedMilliseconds ?? 0);
    }
  }

  /// @brief 洪峰写入：约 200KB（200B × 1000 行），测首帧补丁延迟。
  Future<void> _flood() async {
    final engine = _engine;
    if (engine == null) return;

    final waiter = Completer<int>();
    _floodWaiter = waiter;
    _floodWatch = Stopwatch()..start();
    final chunk = '${'a' * 200}\r\n';
    for (var i = 0; i < 1000; i++) {
      engine.write(chunk);
    }
    final ms = await waiter.future;
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('灌 200KB：首帧补丁 ${ms}ms')),
    );
  }

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    _engine?.dispose();
    _controller.dispose();
    super.dispose();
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
          : SizedBox.expand(
              child: TerminalScreenView(
                controller: _controller,
                theme: _theme,
                padding: const EdgeInsets.all(4),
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
