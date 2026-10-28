import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:xterm/xterm.dart';

import '../../debug/input_diag.dart';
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
    this.firstLine = 0,
    this.scrollOffset = 0,
    this.historyLines = 0,
    this.seq = 0,
    this.emitMicros = 0,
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

  /// @brief 可见窗口首行在**缓冲区里的绝对行号**（回看时非 0）。
  ///
  /// 选区要跨补丁稳定存在就必须用绝对行号：显示行号会随滚动改变。
  /// UI 侧拿到它就能把"屏幕第几行"翻译成"缓冲区第几行"。
  final int firstLine;

  /// @brief 距缓冲区末尾多少行（0 = 实时跟随最新输出）。
  final int scrollOffset;

  /// @brief 最多能回看多少行（= 缓冲区总行数 - 窗口行数）。
  final int historyLines;

  /// @brief 补丁序号（引擎侧单调递增，用来把 `patch` 与 `frame` 两行日志对上）。
  ///
  /// 只有 `--dart-define=INPUT_DIAG=true` 的构建才需要它，但字段本身无害。
  final int seq;

  /// @brief 补丁**发出**时刻（`DateTime.now().microsecondsSinceEpoch`）。
  ///
  /// 用墙钟而不是各自的 `Stopwatch`：埋点要算的是**跨 isolate** 的延迟，
  /// 两个 isolate 的 `Stopwatch` 起点不同，只有墙钟能直接相减。
  /// 未开埋点时为 0。
  final int emitMicros;
}

/// @brief 引擎 → UI 的会话事件（与 [ScreenPatch] 走同一个端口）。
///
/// 老终端把 `onTitleChange` / `onBell` 直接挂在 xterm `Terminal` 上；新路径的远端
/// 输出只进引擎 isolate，回调也就只在 isolate 里触发 —— 没有这条通道，页面永远
/// 拿不到标题 / 响铃 / 鼠标上报模式 / 备用屏状态（清单 5.1–5.4）。
///
/// **只在值变化时发**（`bell` 例外：每次 `\a` 都是一次要通知的"发生"）：
/// `tree` 这类洪峰里 OSC 标题会被反复重设，逐次发会把 UI 侧的通知刷爆。
class EngineEvent {
  /// @brief 构造。
  const EngineEvent({
    required this.kind,
    this.text = '',
    this.mouseMode = MouseMode.none,
    this.interactive = false,
  });

  /// @brief 远端改标题（OSC 0 / OSC 2）。
  static const String kindTitle = 'title';

  /// @brief 响铃（`BEL`，0x07）。
  static const String kindBell = 'bell';

  /// @brief 鼠标上报模式变化（DECSET 1000/1002/1003 …）。
  static const String kindMouseMode = 'mouseMode';

  /// @brief 备用屏（交互式程序）进出。
  static const String kindInteractiveProgram = 'interactiveProgram';

  /// @brief 事件种类（上面四个常量之一）。
  final String kind;

  /// @brief `title` 事件携带的新标题。
  final String text;

  /// @brief `mouseMode` 事件的当前模式。
  final MouseMode mouseMode;

  /// @brief `interactiveProgram` 事件：是否进了备用屏。
  final bool interactive;

  @override
  String toString() =>
      'EngineEvent($kind, text=$text, mouse=${mouseMode.name}, '
      'interactive=$interactive)';
}

/// @brief 「整段 scrollback 文本」响应，配对 [TerminalEngine.wholeSessionText]。
///
/// 为什么不塞进每帧 [ScreenPatch]：10000 行的整段文本会让补丁体积放大几个量级，
/// 而它只有"复制整段会话 / 存 transcript / 分享"时才需要一次。
class EngineTextResponse {
  /// @brief 构造。
  const EngineTextResponse({required this.requestId, required this.text});

  /// @brief 请求号（UI 侧靠它把响应配回那个 Future）。
  final int requestId;

  /// @brief 整段文本（缓冲区全量，含可见窗口）。
  final String text;
}

/// @brief 「取整段 scrollback」请求（带 requestId，响应是 [EngineTextResponse]）。
///
/// 单独一个类而不是往 `_EngineCommand` 加字段：那条命令的五个构造器全是 const，
/// 多一个字段就要全动一遍，风险大于收益。
class _SessionTextRequest {
  const _SessionTextRequest(this.requestId);

  /// @brief 请求号（由 UI 侧单调递增分配）。
  final int requestId;
}

/// @brief 引擎侧命令。
class _EngineCommand {
  const _EngineCommand.write(this.text)
    : op = 'write',
      cols = 0,
      rows = 0,
      fromLine = 0,
      count = 0;

  const _EngineCommand.resize(this.cols, this.rows)
    : op = 'resize',
      text = '',
      fromLine = 0,
      count = 0;

  /// @brief 请求历史窗口：从绝对行号 [fromLine] 开始取 [count] 行。
  const _EngineCommand.scroll(this.fromLine, this.count)
    : op = 'scroll',
      text = '',
      cols = 0,
      rows = 0;

  /// @brief 回到实时跟随（底部）。
  const _EngineCommand.tail()
    : op = 'tail',
      text = '',
      cols = 0,
      rows = 0,
      fromLine = 0,
      count = 0;

  const _EngineCommand.dispose()
    : op = 'dispose',
      text = '',
      cols = 0,
      rows = 0,
      fromLine = 0,
      count = 0;

  /// @brief 操作名：`write` / `resize` / `scroll` / `tail` / `dispose`。
  final String op;

  /// @brief `write` 的载荷。
  final String text;

  /// @brief `resize` 的列数。
  final int cols;

  /// @brief `resize` 的行数。
  final int rows;

  /// @brief `scroll` 的起始绝对行号。
  final int fromLine;

  /// @brief `scroll` 请求的行数（引擎以自身 rows 为准，留作分页扩展）。
  final int count;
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
  TerminalEngine._(
    this._isolate,
    this._commands,
    this._patches,
    this._events,
    this._pendingText,
  );

  final Isolate _isolate;
  final SendPort _commands;
  final StreamController<ScreenPatch> _patches;

  /// @brief 会话事件流（engine → UI）：title / bell / mouseMode / 备用屏。
  ///
  /// **单订阅**（不是 broadcast）：控制器在没人监听时会缓存事件，所以引擎启动
  /// 那一刻就发出的初值事件不会因为"宿主晚一步订阅"而丢掉。
  ///
  /// 由 [start] 建好后传进来：补丁端口的监听回调写在那个 static 方法里，
  /// 碰不到实例成员，只能闭包捕获这两个局部对象。
  final StreamController<EngineEvent> _events;

  /// @brief 等响应的整段文本请求（requestId → 完成器）。
  final Map<int, Completer<String>> _pendingText;

  /// @brief 下一个整段文本请求号（单调递增）。
  int _nextRequestId = 0;

  /// @brief 屏幕补丁流（engine → UI）。
  Stream<ScreenPatch> get patches => _patches.stream;

  /// @brief 会话事件流（title / bell / mouseMode / 交互式程序）。
  Stream<EngineEvent> get events => _events.stream;

  /// @brief 向引擎要整段 scrollback 文本（请求 / 响应，带 requestId）。
  ///
  /// 超时（1.5s）返回空串而不是永远挂着：复制整段会话不能因为引擎忙就卡死界面。
  Future<String> wholeSessionText() {
    final id = ++_nextRequestId;
    final completer = Completer<String>();
    _pendingText[id] = completer;
    _commands.send(_SessionTextRequest(id));
    return completer.future.timeout(
      const Duration(milliseconds: 1500),
      onTimeout: () {
        _pendingText.remove(id);
        return '';
      },
    );
  }

  /// @brief 启动引擎 isolate。
  static Future<TerminalEngine> start({
    required int cols,
    required int rows,
    int maxLines = 5000,
  }) async {
    // 埋点：把日志 isolate 的端口**直接**交给引擎 isolate。
    // 心跳与 emit 都从这里出去，不经过 UI isolate —— UI 卡死时它们照样在写。
    final logPort = await InputDiag.engineLogPort();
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
        logPort: logPort,
      ),
    );
    final commands = await readyPort.first as SendPort;
    readyPort.close();
    // 事件流与整段文本的待响应表在这里建好：下面的监听回调是闭包，只能用局部变量
    // （`start` 是 static 方法，实例成员要从返回的对象上取）。
    final events = StreamController<EngineEvent>();
    final pendingText = <int, Completer<String>>{};
    final controller = StreamController<ScreenPatch>();
    patchPort.listen((Object? message) {
      // `dispose()` 关掉 controller 之后，isolate 可能还有**最后一帧**在飞：
      // `StreamController.add` 会在已关闭时报 `Bad state: Cannot add event
      // after closing`。这不是"丢帧"，帧本来就没人收了；不吞掉的话会变成
      // 测试里"after the test had completed"的未捕获异常。
      // 事件与文本响应不走补丁流，先分派掉（同一个端口，顺序天然一致）。
      if (message is EngineEvent) {
        if (!events.isClosed) events.add(message);
        return;
      }
      if (message is EngineTextResponse) {
        pendingText.remove(message.requestId)?.complete(message.text);
        return;
      }
      if (controller.isClosed) return;
      if (message is! ScreenPatch) return;
      // 埋点：补丁从引擎 isolate 发出 → 本 isolate 收到（`lat_us` 是跨 isolate
      // 真实延迟），再等这一帧画完补一条 `frame`，就能把"补丁 → 上屏"拆开。
      InputDiag.patchIn(
        seq: message.seq,
        emitMicros: message.emitMicros,
        dirty: message.dirtyRows.length,
        full: message.full,
        cols: message.cols,
        rows: message.rows,
      );
      controller.add(message);
    });
    return TerminalEngine._(isolate, commands, controller, events, pendingText);
  }

  /// @brief 把远端原始输出交给引擎解析。
  void write(String data) => _commands.send(_EngineCommand.write(data));

  /// @brief 尺寸变化（旋转 / 键盘）。
  void resize(int cols, int rows) =>
      _commands.send(_EngineCommand.resize(cols, rows));

  /// @brief 请求一段**历史窗口**（滚动回看）。
  ///
  /// [fromLine] 是缓冲区的绝对行号（`patch.firstLine` 用的就是同一套坐标），
  /// [count] 只是想取多少行；实际窗口高度由引擎的 `rows` 决定，
  /// 越界的 [fromLine] 在引擎侧被夹紧，不会出现空白屏幕。
  ///
  /// 命令只是往 isolate 的端口里丢一条消息，UI 线程不等待结果，
  /// 所以滚动不会挡住输入（输入走的也是同一个端口，按到达顺序处理）。
  void scrollTo({required int fromLine, int count = 0}) =>
      _commands.send(_EngineCommand.scroll(fromLine, count));

  /// @brief 回到实时跟随（滚回底部），后续输出会自动把窗口推着走。
  void scrollToBottom() => _commands.send(const _EngineCommand.tail());

  /// @brief 停止引擎 isolate。
  void dispose() {
    _commands.send(const _EngineCommand.dispose());
    _isolate.kill(priority: Isolate.immediate);
    // 还挂着的整段文本请求要收尾：不完成的话调用方会一直 await（点了复制没反应）。
    for (final completer in _pendingText.values) {
      if (!completer.isCompleted) completer.complete('');
    }
    _pendingText.clear();
    unawaited(_patches.close());
    unawaited(_events.close());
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
    this.logPort,
  });

  final SendPort patchPort;
  final SendPort readyPort;
  final SendPort? logPort;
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

  // ---------------------------------------------- 会话事件（5.1 / 5.2） --
  //
  // 老路径把这两个回调直接挂到 `Terminal` 上、由 xterm 同步回调页面；新路径的
  // 远端输出只进这个 isolate，所以回调必须在这里接住再经端口发回 UI。
  // 标题只发**变化**：洪峰里 OSC 会把同一个标题反复重设。
  String? eventTitle;

  terminal.onBell = () {
    bootstrap.patchPort.send(const EngineEvent(kind: EngineEvent.kindBell));
  };
  terminal.onTitleChange = (title) {
    if (title == eventTitle) return;
    eventTitle = title;
    bootstrap.patchPort.send(
      EngineEvent(kind: EngineEvent.kindTitle, text: title),
    );
  };

  final commandPort = ReceivePort();
  bootstrap.readyPort.send(commandPort.sendPort);

  // ------------------------------------------------- 脏行判定状态 --
  //
  // [lastCells] 存的是**上一次已经发出去**的整屏 cell，只用于算脏行。
  // 补丁里带的永远是"emit 那一刻从缓冲区重新读出来"的内容；合并窗口只累积
  // 一个 bool（`pendingDirty`），**不保留任何 cell 快照** —— 否则窗口开始那
  // 一刻拍下的画面会在窗口结束时被当作新内容发出去（= 旧画面 + 新脏行索引）。
  var lastCells = <Int32List>[];

  // 上一次已发送的光标与窗口首行。光标**不在 cell 里**：左右方向键移动光标
  // 时一个 cell 都没变，只比内容就会漏发，屏幕上的光标永远不动。
  var lastCursorX = -1;
  var lastCursorY = -1;
  var lastStart = -1;

  /// @brief 比 cell 用的每行 scratch（尺寸变化时重建；不跨 emit 保存内容）。
  var rowScratch = <Int32List>[];

  /// @brief 保证 scratch 覆盖 `rows × (cols*4)`。
  List<Int32List> ensureScratch() {
    final need = TerminalCell.rowLength(cols);
    if (rowScratch.length != rows || rowScratch.first.length != need) {
      rowScratch = List<Int32List>.generate(
        rows,
        (_) => Int32List(need),
        growable: false,
      );
    }
    return rowScratch;
  }

  /// @brief 两行 cell 是否逐项相同（含前景/背景/属性）。
  bool sameCells(Int32List a, Int32List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  // 回看锚点：`null` = 实时跟随底部（新输出会把窗口推着走）；
  // 非 null = 用户手动上翻到的**绝对起始行号**。滚动期间新输出照常解析，
  // 只是不改变窗口 —— 这正是"滚动中不阻塞输入"的含义。
  int? pinnedStart;

  // `getCellData` 是填充式接口（`line.dart:64`），`CellData` 的字段全可变
  // （`cell.dart:3-26`），所以整条 engine 生命周期里只建这一个实例反复复用，
  // 避免每帧 rows×cols 次分配。
  final cellData = CellData.empty();

  // --------------------------------------------------- 补丁合并 --
  //
  // `tree` / `yes` 这类命令的洪峰里，远端输出被切成 4096 字符的块，每块一条
  // `write` 命令 —— 逐块 `emit()` 会让 UI isolate 收到成百上千条补丁，输入事件
  // 与返回键都要排在它们后面（用户实测："t 先出来，接下来 ree 卡住"、
  // "洪峰后按返回不立即弹确认框"）。把同一窗口内的多次写入合并成一次补丁：
  // 脏行本来就是相对"上一次已发送内容"算的，合并不会丢内容，只是少发几帧。

  /// @brief 静默期：距上次发补丁超过这么久，就当用户在正常打字，立刻发。
  ///
  /// 交互输入（回显只有几个字符）必须零额外延迟，所以空闲时**不**进合并窗口。
  const int idleEmitMicros = 30000;

  /// @brief 洪峰期的合并窗口（毫秒）。
  const int coalesceEmitMs = 8;

  var seq = 0;
  final emitClock = Stopwatch()..start();
  var lastEmitMicros = 0;
  Timer? emitTimer;
  var pendingDirty = false;

  // 日志 isolate 的端口（没开埋点时是 null，下面整段都是零开销）。
  final logPort = bootstrap.logPort;

  // 心跳：每 100ms 一条 `hb`，**直接**发给日志 isolate，不经过 UI isolate。
  //
  // 判读口径：`hb` 连续而 UI 侧 `input`/`send`/`recv`/`paint` 断开 = UI 线程被
  // 堵死；反过来 `hb` 自己出现缺口 = 引擎 isolate 被同步解析占住了（xterm 的
  // `Terminal.write` 是同步的），两种"卡"第一次能分开。
  Timer? heartbeatTimer;
  if (logPort != null) {
    heartbeatTimer = Timer.periodic(InputDiag.heartbeatInterval, (_) {
      logPort.send(<Object?>[
        'hb',
        'src',
        'engine',
        'seq',
        seq,
        'cols',
        cols,
        'rows',
        rows,
      ]);
    });
  }

  /// @brief 实时跟随时的窗口起始行（缓冲区末尾往前 `rows` 行）。
  int liveStart() => (terminal.buffer.lines.length - rows).clamp(
    0,
    terminal.buffer.lines.length,
  );

  /// @brief 当前窗口的起始绝对行号（回看锚点越界时夹紧到实时位置）。
  int currentStart() {
    final live = liveStart();
    final pinned = pinnedStart;
    if (pinned == null || pinned >= live) return live;
    return pinned < 0 ? 0 : pinned;
  }

  /// @brief 当前可见窗口内的行（长度恰好为 `rows`，超出缓冲区末尾的补 null）。
  List<BufferLine?> visibleLines(int start) {
    final lines = terminal.buffer.lines;
    final out = <BufferLine?>[];
    for (var i = start; i < start + rows && i < lines.length; i++) {
      out.add(lines[i]);
    }
    while (out.length < rows) {
      out.add(null);
    }
    return out;
  }

  // -------------------------------------- 模式类事件（5.3 / 5.4） --
  //
  // xterm 没有给 mouseMode / 备用屏变化提供回调，只能每轮解析完比一次当前值。
  // 初值也发（`null` → 首个实际值），页面因此能拿到"确实没开"的确定状态。
  MouseMode? lastMouseMode;
  bool? lastAltScreen;

  /// @brief 把模式变化推给 UI；值没变就一条都不发。
  void emitModeEvents() {
    final alt = terminal.isUsingAltBuffer;
    if (lastAltScreen != alt) {
      lastAltScreen = alt;
      bootstrap.patchPort.send(
        EngineEvent(
          kind: EngineEvent.kindInteractiveProgram,
          interactive: alt,
        ),
      );
    }
    final mode = terminal.mouseMode;
    if (lastMouseMode != mode) {
      lastMouseMode = mode;
      bootstrap.patchPort.send(
        EngineEvent(kind: EngineEvent.kindMouseMode, mouseMode: mode),
      );
    }
  }

  void emit({bool full = false}) {
    // 事件先发：`?1000h` 与备用屏切换经常**一个 cell 都不改**，放到下面
    // "没变化就 return" 之后就会被永久漏掉。
    emitModeEvents();
    final start = currentStart();
    final live = liveStart();
    final window = visibleLines(start);
    final cursorX = terminal.buffer.cursorX;
    // 回看历史时隐藏光标：真实光标在底部窗口里，画在历史画面上是错的。
    final cursorY = start < live ? -1 : terminal.buffer.cursorY;

    // ① 当场把整窗口 cell 铺进 scratch，再和"上一次已发送内容"**逐 cell** 比。
    //
    // 为什么不能只比 `getText()`：颜色/属性/反显变化时文本可能一个字节都不变
    // （zsh-syntax-highlighting 把同一行从红改判成绿就是这种），只比文本会让
    // 这种变化**一条补丁都发不出去**，屏幕就停在旧画面上 —— 用户实测的
    // 「画面不更新 / 颜色是旧的」正是这个形态。
    final scratch = ensureScratch();
    var firstDirty = rows;
    for (var i = 0; i < rows; i++) {
      final buf = scratch[i];
      final line = window[i];
      if (line != null) {
        fillCellRow(line, buf, cols: cols, scratch: cellData);
      } else {
        buf.fillRange(0, buf.length, 0);
      }
      if (!full && i < firstDirty) {
        final prev = i < lastCells.length ? lastCells[i] : null;
        if (prev == null || !sameCells(prev, buf)) firstDirty = i;
      }
    }
    if (full) firstDirty = 0;

    // 内容没变也还要看光标 / 窗口锚点：方向键移动光标、滚动回看都不改 cell，
    // 但这些变化必须发给 UI，否则光标和回看首行就永远停在原地。
    // 回看历史时光标是隐藏的（`cursorY == -1`），此时 `cursorX` 不影响画面。
    final metaChanged =
        cursorY != lastCursorY ||
        (cursorY >= 0 && cursorX != lastCursorX) ||
        start != lastStart;
    if (!full && firstDirty == rows && !metaChanged) return; // 真的没变化

    // ② 只在**真正 emit 的这一刻**把当前缓冲区内容拷出来发出去。
    //    合并窗口里没有、也不允许有任何 cell 快照 —— 否则就是"旧画面 + 新脏行"。
    if (lastCells.length != rows) {
      lastCells = List<Int32List>.filled(rows, Int32List(0), growable: false);
    }
    final dirtyCells = <Int32List>[];
    final dirtyText = <String>[];
    for (var i = firstDirty; i < rows; i++) {
      // 这份拷贝同时是"本次已发送内容"，只供下一次比对，之后不会再被改写。
      final copy = Int32List.fromList(scratch[i]);
      dirtyCells.add(copy);
      lastCells[i] = copy;
      dirtyText.add(window[i]?.getText() ?? '');
    }

    lastCursorX = cursorX;
    lastCursorY = cursorY;
    lastStart = start;

    bootstrap.patchPort.send(
      ScreenPatch(
        cols: cols,
        rows: rows,
        cursorX: cursorX,
        cursorY: cursorY,
        firstDirtyRow: firstDirty,
        dirtyRows: dirtyText,
        dirtyCells: dirtyCells,
        full: full,
        firstLine: start,
        scrollOffset: live - start,
        historyLines: live,
        seq: ++seq,
        emitMicros: InputDiag.diag
            ? DateTime.now().microsecondsSinceEpoch
            : 0,
      ),
    );
    // `emit` 也直接发给日志 isolate：`emit` / `recv` / `paint` 三段对账，才能
    // 分清"补丁根本没发出来"和"发出来了但没画"。
    logPort?.send(<Object?>[
      'emit',
      'seq',
      seq,
      'rows',
      rows - firstDirty,
      'full',
      full ? 1 : 0,
    ]);
    lastEmitMicros = emitClock.elapsedMicroseconds;
  }

  /// @brief 把"屏幕可能变了"排进合并窗口；空闲时立刻发。
  ///
  /// 窗口里**只累积一个 bool**（内容永远在 [emit] 里当场从缓冲区重读），
  /// 所以合并只会少发几帧，不会把旧画面当新画面发出去。
  ///
  /// 必须定义在 [emit] 之后：Dart 的局部函数要在使用前声明。
  void scheduleEmit() {
    pendingDirty = true;
    if (emitTimer != null) return;
    final idle = emitClock.elapsedMicroseconds - lastEmitMicros;
    if (idle >= idleEmitMicros) {
      pendingDirty = false;
      emit();
      return;
    }
    emitTimer = Timer(const Duration(milliseconds: coalesceEmitMs), () {
      emitTimer = null;
      if (!pendingDirty) return;
      pendingDirty = false;
      emit();
    });
  }

  emit(full: true);

  await for (final message in commandPort) {
    // 整段文本请求走同一个端口 → 顺序与写入一致（拿到的一定是请求时刻的缓冲）。
    if (message is _SessionTextRequest) {
      bootstrap.patchPort.send(
        EngineTextResponse(
          requestId: message.requestId,
          text: terminal.buffer.getText(),
        ),
      );
      continue;
    }
    if (message is! _EngineCommand) continue;
    switch (message.op) {
      case 'write':
        terminal.write(message.text);
        scheduleEmit();
      case 'resize':
        // 退化尺寸不落地：旋转动画会把视口压到 1 行，重排会让内容错位。
        if (message.cols < 20 || message.rows < 5) continue;
        cols = message.cols;
        rows = message.rows;
        terminal.resize(cols, rows);
        emit(full: true);
      case 'scroll':
        // 绝对行号夹到 [0, 实时起始行]：上翻到底就停住，翻过头自然回到实时。
        final live = liveStart();
        final target = message.fromLine < 0
            ? 0
            : (message.fromLine > live ? live : message.fromLine);
        pinnedStart = target >= live ? null : target;
        emit(full: true);
      case 'tail':
        pinnedStart = null;
        emit(full: true);
      case 'dispose':
        heartbeatTimer?.cancel();
        commandPort.close();
        return;
    }
  }
}
