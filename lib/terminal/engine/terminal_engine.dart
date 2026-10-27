import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:xterm/xterm.dart';

import 'terminal_cell.dart';

/// @brief UI 侧收到的屏幕补丁：只包含**脏行**，未变化的行不传。
///
/// 从 M2b 起每行同时带 flat cell 数组（[dirtyCells]），painter 靠它做
/// 逐 cell 绘制（颜色/粗体/下划线/反显）。[dirtyRows] 保留：
/// 一是给断言/调试用（可读性比 4 个 int 一格的数组强得多），
/// 二是兼容还没切到 cell 绘制的老调用方。
class ScreenPatch {
  /// @brief 构造。
  ///
  /// [dirtyCells] 可选，默认 null —— 只喂 [dirtyRows] 的调用方（老测试、
  /// 未来的文本通道）不需要改。
  const ScreenPatch({
    required this.cols,
    required this.rows,
    required this.cursorX,
    required this.cursorY,
    required this.firstDirtyRow,
    required this.dirtyRows,
    required this.full,
    this.dirtyCells,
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

  /// @brief 从 [firstDirtyRow] 开始的各行 cell（`Int32List`，每行 `cols*4`）。
  ///
  /// 下标与 [dirtyRows] 一一对应（第 i 个脏行 = `firstDirtyRow + i`）。
  /// 每 4 个 int 一个 cell：`[content, foreground, background, flags]`，
  /// 语义见 `terminal_cell.dart`。为 null 表示这份补丁没带 cell 数据。
  final List<Int32List>? dirtyCells;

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
      // `dispose()` 关掉 controller 之后，isolate 可能还有**最后一帧**在飞：
      // `StreamController.add` 会在已关闭时报 `Bad state: Cannot add event
      // after closing`。这不是"丢帧"，帧本来就没人收了；不吞掉的话会变成
      // 测试里"after the test had completed"的未捕获异常。
      if (controller.isClosed) return;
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

  // `getCellData` 是填充式接口（`line.dart:64`），`CellData` 的字段全可变
  // （`cell.dart:3-26`），所以整条 engine 生命周期里只建这一个实例反复复用，
  // 避免每帧 rows×cols 次分配。
  final cellData = CellData.empty();

  /// @brief 当前可见窗口内的行（长度恰好为 `rows`，超出缓冲区末尾的补 null）。
  List<BufferLine?> visibleLines() {
    final lines = terminal.buffer.lines;
    final start = (lines.length - rows).clamp(0, lines.length);
    final out = <BufferLine?>[];
    for (var i = start; i < start + rows && i < lines.length; i++) {
      out.add(lines[i]);
    }
    while (out.length < rows) {
      out.add(null);
    }
    return out;
  }

  void emit({bool full = false}) {
    final window = visibleLines();
    final current = [
      for (final line in window) line?.getText() ?? '',
    ];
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

    // 只为脏行铺 cell：一帧通常只有 1–2 行变化，不必整屏序列化。
    // 每行一个 `Int32List`（`cols*4`），跨 isolate 走的是 TypedData 的
    // 紧凑拷贝，不会像对象那样膨胀。
    final dirtyCells = <Int32List>[];
    for (var i = firstDirty; i < rows; i++) {
      final row = Int32List(TerminalCell.rowLength(cols));
      final line = window[i];
      if (line != null) {
        fillCellRow(line, row, cols: cols, scratch: cellData);
      }
      dirtyCells.add(row);
    }

    bootstrap.patchPort.send(
      ScreenPatch(
        cols: cols,
        rows: rows,
        cursorX: terminal.buffer.cursorX,
        cursorY: terminal.buffer.cursorY,
        firstDirtyRow: firstDirty,
        dirtyRows: current.sublist(firstDirty),
        dirtyCells: dirtyCells,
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
