import 'dart:async';
import 'dart:isolate';

import 'package:xterm/xterm.dart';

/// @brief UI 侧收到的屏幕补丁：只包含**脏行**，未变化的行不传。
class ScreenPatch {
  /// @brief 构造。
  const ScreenPatch({
    required this.cols,
    required this.rows,
    required this.cursorX,
    required this.cursorY,
    required this.firstDirtyRow,
    required this.dirtyRows,
    required this.full,
  });

  /// @brief 终端列数。
  final int cols;

  /// @brief 终端行数。
  final int rows;

  /// @brief 光标列。
  final int cursorX;

  /// @brief 光标行。
  final int cursorY;

  /// @brief 首个脏行在可见窗口内的下标（`full == true` 时为 0）。
  final int firstDirtyRow;

  /// @brief 从 [firstDirtyRow] 开始的各行文本。
  final List<String> dirtyRows;

  /// @brief 是否整屏替换（初始化 / 尺寸变化 / 回看跳转）。
  final bool full;
}

/// @brief 引擎侧命令。
class _EngineCommand {
  const _EngineCommand.write(this.text)
      : op = 'write',
        cols = 0,
        rows = 0;

  const _EngineCommand.resize(this.cols, this.rows)
      : op = 'resize',
        text = '';

  const _EngineCommand.dispose()
      : op = 'dispose',
        text = '',
        cols = 0,
        rows = 0;

  /// @brief 操作名：`write` / `resize` / `dispose`。
  final String op;

  /// @brief `write` 的载荷。
  final String text;

  /// @brief `resize` 的列数。
  final int cols;

  /// @brief `resize` 的行数。
  final int rows;
}

/// @brief 终端仿真的**后台 isolate 宿主**。
///
/// 存在的唯一理由：xterm 的解析是同步的，放在 UI isolate 上时，`tree` 这类洪峰输出
/// 会把事件循环喂满，返回键/滑动只能排队（真机实测"退出终端要卡一下"）。
/// 这里把唯一的 `Terminal` 实例放进独立 isolate，UI 只收脏行补丁用于绘制，
/// 输入事件永远能在下一帧被处理 —— 与原版后台线程解析的模型对齐。
///
/// 设计见 `docs/isolate-terminal-design.md`。
class TerminalEngine {
  TerminalEngine._(this._isolate, this._commands, this._patches);

  final Isolate _isolate;
  final SendPort _commands;
  final StreamController<ScreenPatch> _patches;

  /// @brief 屏幕补丁流（engine → UI）。
  Stream<ScreenPatch> get patches => _patches.stream;

  /// @brief 启动引擎 isolate。
  static Future<TerminalEngine> start({
    required int cols,
    required int rows,
    int maxLines = 5000,
  }) async {
    final patchPort = ReceivePort();
    final readyPort = ReceivePort();
    final isolate = await Isolate.spawn<_EngineBootstrap>(
      _engineMain,
      _EngineBootstrap(
        patchPort: patchPort.sendPort,
        readyPort: readyPort.sendPort,
        cols: cols,
        rows: rows,
        maxLines: maxLines,
      ),
    );
    final commands = await readyPort.first as SendPort;
    readyPort.close();
    final controller = StreamController<ScreenPatch>();
    patchPort.listen((Object? message) {
      if (message is ScreenPatch) controller.add(message);
    });
    return TerminalEngine._(isolate, commands, controller);
  }

  /// @brief 把远端原始输出交给引擎解析。
  void write(String data) => _commands.send(_EngineCommand.write(data));

  /// @brief 尺寸变化（旋转 / 键盘）。
  void resize(int cols, int rows) =>
      _commands.send(_EngineCommand.resize(cols, rows));

  /// @brief 停止引擎 isolate。
  void dispose() {
    _commands.send(const _EngineCommand.dispose());
    _isolate.kill(priority: Isolate.immediate);
    unawaited(_patches.close());
  }
}

/// @brief isolate 启动参数。
class _EngineBootstrap {
  const _EngineBootstrap({
    required this.patchPort,
    required this.readyPort,
    required this.cols,
    required this.rows,
    required this.maxLines,
  });

  final SendPort patchPort;
  final SendPort readyPort;
  final int cols;
  final int rows;
  final int maxLines;
}

/// @brief engine isolate 主循环。
Future<void> _engineMain(_EngineBootstrap bootstrap) async {
  final terminal = Terminal(maxLines: bootstrap.maxLines, reflowEnabled: false);
  var cols = bootstrap.cols;
  var rows = bootstrap.rows;
  terminal.resize(cols, rows);

  final commandPort = ReceivePort();
  bootstrap.readyPort.send(commandPort.sendPort);

  // 上一次已发送的可见行，用于计算脏行。
  var lastRows = <String>[];

  List<String> visibleRows() {
    final lines = terminal.buffer.lines;
    final out = <String>[];
    final start = (lines.length - rows).clamp(0, lines.length);
    for (var i = start; i < start + rows && i < lines.length; i++) {
      out.add(lines[i].getText());
    }
    while (out.length < rows) {
      out.add('');
    }
    return out;
  }

  void emit({bool full = false}) {
    final current = visibleRows();
    var firstDirty = 0;
    if (!full) {
      firstDirty = current.length;
      for (var i = 0; i < current.length; i++) {
        if (i >= lastRows.length || lastRows[i] != current[i]) {
          firstDirty = i;
          break;
        }
      }
      if (firstDirty == current.length) return; // 没有变化
    }
    lastRows = current;
    bootstrap.patchPort.send(
      ScreenPatch(
        cols: cols,
        rows: rows,
        cursorX: terminal.buffer.cursorX,
        cursorY: terminal.buffer.cursorY,
        firstDirtyRow: firstDirty,
        dirtyRows: current.sublist(firstDirty),
        full: full,
      ),
    );
  }

  emit(full: true);

  await for (final message in commandPort) {
    if (message is! _EngineCommand) continue;
    switch (message.op) {
      case 'write':
        terminal.write(message.text);
        emit();
      case 'resize':
        // 退化尺寸不落地：旋转动画会把视口压到 1 行，重排会让内容错位。
        if (message.cols < 20 || message.rows < 5) continue;
        cols = message.cols;
        rows = message.rows;
        terminal.resize(cols, rows);
        emit(full: true);
      case 'dispose':
        commandPort.close();
        return;
    }
  }
}
