import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:xterm/xterm.dart';

import '../../debug/input_diag.dart';
import 'terminal_cell.dart';
import 'terminal_engine.dart';
import 'terminal_row_picture_cache.dart';
import 'terminal_selection.dart';

/// @brief 终端可见屏幕的状态：只由引擎发来的 [ScreenPatch] 驱动。
///
/// UI **不做任何解析** —— 这里只有"每行 cell（含颜色/属性）+ 行文本 + 光标"。
/// 行文本留着做断言/调试与"没有 cell 数据的补丁"的兜底渲染。
///
/// M3b 起还带滚动状态：[firstLine]（窗口首行的绝对行号）、[scrollOffset]
/// （距底部多少行）、[historyLines]（最多能回看多少行）。三者都来自补丁，
/// 因此在 UI 侧即可判断"要不要显示回到底部按钮"，无需再向引擎问一次。
class TerminalScreenController extends ChangeNotifier {
  /// @brief 可见各行文本。
  List<String> get rows => _rows;
  List<String> _rows = const [];

  /// @brief 可见各行的 flat cell（每行 `cols * 4` 个 int，见 [TerminalCell]）。
  ///
  /// 没带 cell 数据的行是 null（painter 会退回按"纯文本行"画）。
  List<CellRow?> get cellRows => _cells;
  List<CellRow?> _cells = const [];

  /// @brief 光标位置（可能超出可见区，绘制时自行裁剪）。
  int get cursorX => _cursorX;
  int _cursorX = 0;

  /// @brief 光标行。
  int get cursorY => _cursorY;
  int _cursorY = 0;

  /// @brief 终端列数。
  int get cols => _cols;
  int _cols = 0;

  /// @brief 终端行数。
  int get rowsCount => _rowCount;
  int _rowCount = 0;

  /// @brief 当前窗口首行在缓冲区里的**绝对行号**（回看时非 0）。
  ///
  /// 选区的行坐标与它同一套坐标系，滚动手势也用它算目标行号。
  int get firstLine => _firstLine;
  int _firstLine = 0;

  /// @brief 距缓冲区末尾多少行（0 = 实时跟随底部）。
  int get scrollOffset => _scrollOffset;
  int _scrollOffset = 0;

  /// @brief 最多能回看多少行（= 缓冲区总行数 - 窗口行数）。
  int get historyLines => _historyLines;
  int _historyLines = 0;

  /// @brief 最近一次应用补丁的序号（引擎侧单调递增）。
  ///
  /// 埋点靠它把 `recv seq=N` 与 `paint seq=N` 对起来，事后才能列出"哪些 seq
  /// 到了却没画"。命中测试、选区这些绘制之外的逻辑都不关心它。
  int get seq => _seq;
  int _seq = 0;

  /// @brief 最近一次补丁带的脏行数（`full` 补丁 = 整屏行数）。
  int get dirtyRows => _dirtyRows;
  int _dirtyRows = 0;

  /// @brief 绘制计数器（本屏幕独占，跨帧累积）。
  ///
  /// 恒定累加：只做几次整数运算、不分配对象；写不写日志由 `INPUT_DIAG` 决定。
  final PaintDiagCounters paintCounters = PaintDiagCounters();

  /// @brief 是否绘制光标（对应 xterm 的 `Terminal.cursorVisibleMode`）。
  ///
  /// 为什么不放进 [ScreenPatch]：光标可见性是**会话级**状态（`\x1b[?25l`
  /// 切换），而补丁只描述脏行内容；把它放在这里，调用方既能跟引擎的
  /// 可见性走，也能在"只比对画面内容"的场景（例如
  /// `test/terminal_screen_parity_test.dart`）关掉它。
  bool get cursorVisible => _cursorVisible;
  set cursorVisible(bool value) {
    if (value == _cursorVisible) return;
    _cursorVisible = value;
    notifyListeners();
  }

  bool _cursorVisible = true;

  /// @brief 应用一份补丁。
  void applyPatch(ScreenPatch patch) {
    final reset =
        patch.full || _rows.length != patch.rows || _cols != patch.cols;
    final nextRows = reset
        ? List<String>.filled(patch.rows, '')
        : List<String>.from(_rows);
    final nextCells = reset || _cells.length != patch.rows
        ? List<CellRow?>.filled(patch.rows, null)
        : List<CellRow?>.from(_cells);

    for (var i = 0; i < patch.dirtyRows.length; i++) {
      final target = patch.firstDirtyRow + i;
      if (target >= 0 && target < nextRows.length) {
        nextRows[target] = patch.dirtyRows[i];
      }
    }

    final cells = patch.dirtyCells;
    if (cells != null) {
      for (var i = 0; i < cells.length; i++) {
        final target = patch.firstDirtyRow + i;
        if (target >= 0 && target < nextCells.length) {
          nextCells[target] = cells[i];
        }
      }
    }

    _rows = nextRows;
    _cells = nextCells;
    _cols = patch.cols;
    _rowCount = patch.rows;
    _cursorX = patch.cursorX;
    _cursorY = patch.cursorY;
    _firstLine = patch.firstLine;
    _scrollOffset = patch.scrollOffset;
    _historyLines = patch.historyLines;
    _seq = patch.seq;
    _dirtyRows = patch.dirtyRows.length;
    notifyListeners();
  }
}

/// @brief 屏幕上文字用的样式（painter 绘制与手势命中量格子共用同一份）。
///
/// 字号先过 [textScaler]：与 xterm 一致（`text_style.dart:1346-1363` 里
/// `fontSize: textScaler.scale(size)`），格子几何才跟着系统字号一起变。
TextStyle terminalTextStyle({
  required TerminalTheme theme,
  required String fontFamily,
  List<String>? fontFamilyFallback,
  required double fontSize,
  required TextScaler textScaler,
}) => TextStyle(
  fontFamily: fontFamily,
  fontFamilyFallback: fontFamilyFallback,
  fontSize: textScaler.scale(fontSize),
  color: theme.foreground,
  height: 1.2,
);

/// @brief 单元格网格尺寸（一个字符格多宽多高）。
///
/// 手势落点 → (列, 行) 的换算必须有**与 painter 完全一致**的格子尺寸，
/// 否则长按选中的格子会和手指错开。所以两边都走 [measure]。
class TerminalGridMetrics {
  /// @brief 构造。
  const TerminalGridMetrics({
    required this.cellWidth,
    required this.cellHeight,
  });

  /// @brief 单格宽度（用 `'M'` 量出来，同 xterm `ui/char_metrics.dart`）。
  final double cellWidth;

  /// @brief 单格高度（= 一行文本的 layout 高度，含 `height: 1.2`）。
  final double cellHeight;

  /// @brief 是否可用（字体还没加载好时会是 0）。
  bool get isValid => cellWidth > 0 && cellHeight > 0;

  /// @brief 用给定样式量出格子尺寸。
  static TerminalGridMetrics measure(TextStyle style) {
    final probe = TextPainter(
      text: TextSpan(text: 'M', style: style),
      textDirection: TextDirection.ltr,
    )..layout();
    final metrics = TerminalGridMetrics(
      cellWidth: probe.width,
      cellHeight: probe.height,
    );
    probe.dispose();
    return metrics;
  }
}

/// @brief 抬手速度低于它就不算"甩动"（逻辑像素/秒）。
///
/// 系统列表的 `kMinFlingVelocity` 是 50，对终端回看太敏感：慢慢拖到想停的
/// 位置、手一抬就继续滑反而不好定位。400 大致是"故意甩一下"的下限，
/// 慢拖（真机实测 ~200px/s）抬手立刻停住。
const double kTerminalFlingMinVelocity = 400;

/// @brief 「甩动」惯性：抬手后按初速度继续滚的那条像素位移曲线。
///
/// 用户实测缺陷：以前抬手（`onVerticalDragEnd`）只是把累加器清零，手指一离开
/// 画面立刻定住 —— 快甩和慢拖滚的距离一模一样（"不能一滑非线性滚动"）。
///
/// 这里直接包 Flutter 的 [ClampingScrollSimulation]：Android 的粘性滚动用的
/// 就是这套衰减（先快后慢、约 1 秒内停住），甩得越快滚得越远，松手不会"滑
/// 到天涯"也不会"纹丝不动"。方向约定与 [TerminalScreenView.onScrollLines]
/// 一致：**正像素 = 向底部（新内容）滚**，所以手指上滑对应正初速度。
class TerminalFlingPhysics {
  /// @brief 用抬手瞬间的竖直速度构造（像素/秒，正 = 向底部）。
  TerminalFlingPhysics({
    required this.velocity,
    double friction = 0.015,
  }) : simulation = ClampingScrollSimulation(
          position: 0,
          velocity: velocity,
          friction: friction,
        );

  /// @brief 初速度（像素/秒，正 = 向底部）。
  final double velocity;

  /// @brief 底层的衰减曲线，UI 侧交给 `AnimationController.animateWith` 驱动。
  final ClampingScrollSimulation simulation;

  /// @brief 从抬手到 [elapsed] 累计走过的像素（带符号）。
  double pixelsAt(Duration elapsed) =>
      simulation.x(elapsed.inMicroseconds / Duration.microsecondsPerSecond);

  /// @brief 惯性是否已经衰减到停住。
  bool isDoneAt(Duration elapsed) =>
      simulation.isDone(elapsed.inMicroseconds / Duration.microsecondsPerSecond);

  /// @brief 按帧切成"行"增量 —— 与 UI 线程每帧做的事完全一致。
  ///
  /// 换算规则（像素 → 行、零头累积不丢格、衰减结束即停）是这次缺陷的核心，
  /// 做成纯函数就能在单测里直接锁住，不用去截 UI 猜。
  List<int> lineSteps({
    required double cellHeight,
    Duration frame = const Duration(milliseconds: 16),
    int maxFrames = 240,
  }) {
    final steps = <int>[];
    if (cellHeight <= 0 || maxFrames <= 0) return steps;
    var carried = 0.0;
    var previous = 0.0;
    for (var i = 1; i <= maxFrames; i++) {
      final elapsed = frame * i;
      final pixels = pixelsAt(elapsed);
      carried += pixels - previous;
      previous = pixels;
      final lines = (carried / cellHeight).truncate();
      if (lines != 0) {
        carried -= lines * cellHeight;
        steps.add(lines);
      }
      if (isDoneAt(elapsed)) break;
    }
    return steps;
  }

  /// @brief [lineSteps] 的净行数：这次甩动最终多滚了几行（带符号）。
  int totalLines({
    required double cellHeight,
    Duration frame = const Duration(milliseconds: 16),
    int maxFrames = 240,
  }) =>
      lineSteps(cellHeight: cellHeight, frame: frame, maxFrames: maxFrames)
          .fold<int>(0, (sum, lines) => sum + lines);
}

/// @brief 自绘终端屏幕：按"单元格网格"直接画，不经过 xterm 的 widget 层。
///
/// 目的：解析在引擎 isolate，绘制只做一次「cell → 字形」映射，
/// 洪峰输出时 UI 线程不会因为解析被占满（返回键永远优先）。
///
/// M3b 起它同时负责**滚动手势**与**选区手势**：
/// * 竖直拖动 → `onScrollLines`（正数 = 向底部/新内容，负数 = 向历史），
///   页面上再翻译成引擎的 `scrollTo` / `scrollToBottom`；
/// * 长按 + 拖动 → `onSelectionChanged`（选区坐标是**绝对行号**，
///   见 `terminal_selection.dart`），松手时 `onSelectionEnd` 让页面去复制。
///
/// 手势只发回调、不自己发命令：引擎还没起来、或者不想响应滚动时，
/// 页面把回调置空即可，绘制侧完全不受影响。
class TerminalScreenView extends StatefulWidget {
  /// @brief 构造。
  const TerminalScreenView({
    super.key,
    required this.controller,
    required this.theme,
    this.fontFamily = 'monospace',
    this.fontFamilyFallback,
    this.fontSize = 14,
    this.textScaler = TextScaler.noScaling,
    this.padding = EdgeInsets.zero,
    this.selection,
    this.onScrollLines,
    this.onSelectionChanged,
    this.onSelectionEnd,
  });

  /// @brief 屏幕状态。
  final TerminalScreenController controller;

  /// @brief 终端配色。
  final TerminalTheme theme;

  /// @brief 字体族。
  final String fontFamily;

  /// @brief 字体 fallback 表（缺字时的回退顺序）。
  ///
  /// 与 xterm `TerminalStyle.fontFamilyFallback` 同义（`terminal_text_style.dart:52`），
  /// null 表示交给 Flutter 自己的默认 fallback 解析。
  final List<String>? fontFamilyFallback;

  /// @brief **未缩放**字号。
  ///
  /// 真正落到 `TextStyle` 上的是 `textScaler.scale(fontSize)`，见
  /// [terminalTextStyle]。
  final double fontSize;

  /// @brief 系统字号缩放。
  ///
  /// 与 xterm `TerminalView.textScaler` 完全同义（`terminal_view.dart:31-65`）：
  /// 那个参数缺省时 `TerminalView` 用 `MediaQuery.textScalerOf(context)`
  /// （`terminal_view.dart:233`），再一路传给 painter
  /// （`render.dart:101-103` → `painter.dart:38-42`）。这里也做成可覆盖的
  /// 构造参数（默认不缩放），调用方想跟系统走就显式传
  /// `MediaQuery.textScalerOf(context)`。
  ///
  /// 为什么必须建模：真机系统字号 >1 时 xterm 会跟着放大，自绘侧不放大就会
  /// 偏小 —— 这不是"配色/字体风格"差异，是**几何**差异。
  final TextScaler textScaler;

  /// @brief 外边距。
  final EdgeInsets padding;

  /// @brief 当前选区（绝对行号坐标，见 [TerminalSelection]）；null = 无选区。
  final TerminalSelection? selection;

  /// @brief 竖直拖动的滚动请求：正数向底部（新内容），负数向历史。
  ///
  /// 单位是**行**，已按格子高度换算并去掉零头（零头留在 State 里继续累积，
  /// 所以慢速拖动也不会"一格都滚不动"）。
  final void Function(int lines)? onScrollLines;

  /// @brief 选区变化（长按按下 / 拖动中）。
  final void Function(TerminalSelection selection)? onSelectionChanged;

  /// @brief 选区手势结束（松手），页面通常在这里复制。
  final VoidCallback? onSelectionEnd;

  @override
  State<TerminalScreenView> createState() => _TerminalScreenViewState();
}

class _TerminalScreenViewState extends State<TerminalScreenView>
    with SingleTickerProviderStateMixin {
  /// @brief 还没攒够一格高度的拖动像素（慢速拖动靠它累积成行）。
  double _dragPixels = 0;

  /// @brief 惯性滚动的驱动：值 = 从抬手起累计滚过的像素（正 = 向底部）。
  ///
  /// 用 `unbounded` 是因为位移没有上下界（历史可能很长），曲线本身会停。
  late final AnimationController _fling =
      AnimationController.unbounded(vsync: this)..addListener(_onFlingTick);

  /// @brief 上一帧惯性已经滚过的像素，用来算这一帧的增量。
  double _flingPixels = 0;

  /// @brief 惯性是否正在跑（重置 controller 的值时防止误发反向滚动）。
  bool _flingActive = false;

  /// @brief 惯性用的格子高度（抬手那一刻量到的，之后不跟着重建漂移）。
  double _flingCellHeight = 0;

  /// @brief 本控件自己起的选区（父级没回填 [TerminalScreenView.selection] 时兜底）。
  ///
  /// 为什么要有它：拖动会连续发好几个 move 事件，而父级把选区喂回来要等一次
  /// 重建；只认 `widget.selection` 的话，这中间的事件全被丢掉，
  /// 表现就是"拖了半天只选中一格"。
  TerminalSelection? _activeSelection;

  @override
  Widget build(BuildContext context) {
    final style = terminalTextStyle(
      theme: widget.theme,
      fontFamily: widget.fontFamily,
      fontFamilyFallback: widget.fontFamilyFallback,
      fontSize: widget.fontSize,
      textScaler: widget.textScaler,
    );
    final metrics = TerminalGridMetrics.measure(style);

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      // 手指一沾屏幕就掐掉上一次甩动的惯性（与系统列表一致）。
      onVerticalDragDown: (_) => _stopFling(),
      onVerticalDragStart: (_) {
        _stopFling();
        _dragPixels = 0;
      },
      onVerticalDragUpdate: (details) => _onDrag(details, metrics),
      onVerticalDragEnd: (details) => _onDragEnd(details, metrics),
      onVerticalDragCancel: _stopFling,
      onLongPressStart: (details) => _onLongPressStart(details, metrics),
      onLongPressMoveUpdate: (details) => _onLongPressMove(details, metrics),
      onLongPressEnd: (_) => widget.onSelectionEnd?.call(),
      child: AnimatedBuilder(
        animation: widget.controller,
        builder: (context, _) {
          return CustomPaint(
            painter: _ScreenPainter(
              rows: widget.controller.rows,
              cellRows: widget.controller.cellRows,
              cols: widget.controller.cols,
              cursorX: widget.controller.cursorX,
              cursorY: widget.controller.cursorY,
              cursorVisible: widget.controller.cursorVisible,
              selection: widget.selection ?? _activeSelection,
              firstLine: widget.controller.firstLine,
              theme: widget.theme,
              fontFamily: widget.fontFamily,
              fontFamilyFallback: widget.fontFamilyFallback,
              fontSize: widget.fontSize,
              textScaler: widget.textScaler,
              padding: widget.padding,
              seq: widget.controller.seq,
              dirtyRows: widget.controller.dirtyRows,
              counters: widget.controller.paintCounters,
            ),
            child: const SizedBox.expand(),
          );
        },
      ),
    );
  }

  /// @brief 拖动 → 滚动行数。
  ///
  /// 方向约定：手指**上滑**（`delta.dy < 0`）时内容往"更新的那一端"走，
  /// 也就是往底部滚；取反后累加，正值 = 向底部，交给页面的 `onScrollLines`。
  void _onDrag(DragUpdateDetails details, TerminalGridMetrics metrics) {
    final onScroll = widget.onScrollLines;
    if (onScroll == null || !metrics.isValid) return;
    _dragPixels += -details.delta.dy;
    final steps = (_dragPixels / metrics.cellHeight).truncate();
    if (steps == 0) return;
    _dragPixels -= steps * metrics.cellHeight;
    onScroll(steps);
  }

  /// @brief 抬手：按初速度决定是否继续滚（甩动惯性）。
  ///
  /// 过慢的抬手（连 [kMinFlingVelocity] 都没到）就是一次普通拖动，画面当场
  /// 停住 —— 慢拖仍然是"移动多少滚多少"；只有真的甩起来才接着往下滚。
  void _onDragEnd(DragEndDetails details, TerminalGridMetrics metrics) {
    final onScroll = widget.onScrollLines;
    if (onScroll == null || !metrics.isValid) {
      _dragPixels = 0;
      return;
    }
    // 方向与 `_onDrag` 一致：手指上滑（dy < 0）→ 正 = 向底部。
    final velocity = -details.velocity.pixelsPerSecond.dy;
    if (velocity.abs() < kTerminalFlingMinVelocity) {
      _dragPixels = 0;
      return;
    }
    _startFling(velocity, metrics.cellHeight);
  }

  /// @brief 起惯性：把 [TerminalFlingPhysics] 的衰减曲线交给 ticker 驱动。
  void _startFling(double velocity, double cellHeight) {
    if (cellHeight <= 0) return;
    _stopFling();
    final physics = TerminalFlingPhysics(velocity: velocity);
    _flingCellHeight = cellHeight;
    _flingPixels = 0;
    // 先把 controller 归零再起动画：value 的变化会通知监听者，`_flingActive`
    // 保证这一下不被当成"反方向滚回去"。
    _fling.value = 0;
    _flingActive = true;
    _fling.animateWith(physics.simulation).orCancel.then<void>(
      (_) {
        _flingActive = false;
      },
      onError: (Object _) {
        _flingActive = false;
      },
    );
  }

  /// @brief 惯性每帧：累计像素 → 这一帧多滚了几行，零头留着继续攒。
  void _onFlingTick() {
    if (!_flingActive) return;
    final onScroll = widget.onScrollLines;
    if (onScroll == null || _flingCellHeight <= 0) {
      _stopFling();
      return;
    }
    final pixels = _fling.value;
    final delta = pixels - _flingPixels;
    _flingPixels = pixels;
    if (delta == 0) return;
    _dragPixels += delta;
    final steps = (_dragPixels / _flingCellHeight).truncate();
    if (steps == 0) return;
    _dragPixels -= steps * _flingCellHeight;
    onScroll(steps);
  }

  /// @brief 停掉惯性（再次按屏、点一下、回调被撤掉）。
  void _stopFling() {
    if (!_flingActive) return;
    _flingActive = false;
    _fling.stop();
    _flingPixels = 0;
  }

  @override
  void didUpdateWidget(TerminalScreenView oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 页面把 `onScrollLines` 撤掉（引擎未就绪/换屏）时不能再往旧回调发帧。
    if (widget.onScrollLines == null) _stopFling();
  }

  @override
  void dispose() {
    _fling.dispose();
    super.dispose();
  }

  /// @brief 长按按下：以落点格子为锚点新建选区。
  void _onLongPressStart(
    LongPressStartDetails details,
    TerminalGridMetrics metrics,
  ) {
    final onChanged = widget.onSelectionChanged;
    if (onChanged == null) return;
    final cell = _cellAt(details.localPosition, metrics);
    if (cell == null) return;
    final selection = TerminalSelection.cell(cell.line, cell.column);
    _activeSelection = selection;
    onChanged(selection);
  }

  /// @brief 长按拖动：把选区拉伸到落点（锚点不变）。
  void _onLongPressMove(
    LongPressMoveUpdateDetails details,
    TerminalGridMetrics metrics,
  ) {
    final onChanged = widget.onSelectionChanged;
    final current = widget.selection ?? _activeSelection;
    if (onChanged == null || current == null) return;
    final cell = _cellAt(details.localPosition, metrics);
    if (cell == null) return;
    final selection = current.extendTo(cell.line, cell.column);
    _activeSelection = selection;
    onChanged(selection);
  }

  /// @brief 落点 → (绝对行号, 列)；越界/几何不可用时返回 null。
  _HitCell? _cellAt(Offset local, TerminalGridMetrics metrics) {
    if (!metrics.isValid) return null;
    final cols = widget.controller.cols;
    final rows = widget.controller.rowsCount;
    if (cols <= 0 || rows <= 0) return null;
    final column = _floorTo(
      (local.dx - widget.padding.left) / metrics.cellWidth,
      cols - 1,
    );
    final row = _floorTo(
      (local.dy - widget.padding.top) / metrics.cellHeight,
      rows - 1,
    );
    // 选区的行是**缓冲区绝对行号**：显示行 0 对应 firstLine。
    return _HitCell(widget.controller.firstLine + row, column);
  }

  /// @brief 把浮点格号向下取整并夹到 `[0, max]`（拖到边缘外也能选到边缘格）。
  static int _floorTo(double value, int max) {
    final index = value.floor();
    if (index < 0) return 0;
    if (index > max) return max;
    return index;
  }
}

/// @brief 手势落点命中的格子。
class _HitCell {
  const _HitCell(this.line, this.column);

  /// @brief 缓冲区绝对行号。
  final int line;

  /// @brief 列。
  final int column;
}

class _ScreenPainter extends CustomPainter {
  _ScreenPainter({
    required this.rows,
    required this.cellRows,
    required this.cols,
    required this.cursorX,
    required this.cursorY,
    required this.cursorVisible,
    required this.selection,
    required this.firstLine,
    required this.theme,
    required this.fontFamily,
    required this.fontFamilyFallback,
    required this.fontSize,
    required this.textScaler,
    required this.padding,
    required this.seq,
    required this.dirtyRows,
    required this.counters,
  }) : colors = TerminalCellColors(theme);

  /// @brief 本条绘制对应的补丁序号（0 = 还没收到带序号的补丁）。
  ///
  /// 与 `recv seq=N` 同一套编号：逐条比对就能列出"到了却没画"的 seq。
  final int seq;

  /// @brief 这条绘制对应补丁的脏行数（`full` 时 = 整屏行数）。
  final int dirtyRows;

  /// @brief 绘制计数器（由 controller 持有，跨帧累积）。
  final PaintDiagCounters counters;

  final List<String> rows;
  final List<CellRow?> cellRows;
  final int cols;
  final int cursorX;
  final int cursorY;
  final bool cursorVisible;

  /// @brief 当前选区（绝对行号坐标）；null = 没有选区。
  final TerminalSelection? selection;

  /// @brief 显示行 0 对应的**绝对行号**（回看时非 0）。
  final int firstLine;

  final TerminalTheme theme;
  final String fontFamily;
  final List<String>? fontFamilyFallback;
  final double fontSize;
  final TextScaler textScaler;
  final EdgeInsets padding;

  /// @brief 裸颜色值的解析器（规则与 xterm 的 painter 一致）。
  final TerminalCellColors colors;

  /// @brief 实际落到 `TextStyle` 上的字号 = `textScaler.scale(fontSize)`。
  ///
  /// 照 xterm 的做法（**不是**自己发明）：xterm 的单元格度量与所有文字绘制
  /// 都先把 `TerminalStyle.fontSize` 交给 `TextStyle.getTextStyle(textScaler:)`，
  /// 那个方法里第一件事就是 `fontSize: textScaler.scale(size)`
  /// （`packages/flutter/lib/src/painting/text_style.dart:1346-1363`），
  /// 调用点见 `ui/char_metrics.dart:11` 与 `ui/painter.dart:62`。
  ///
  /// 因为单元格宽度/行高都是拿这个字号**量**出来的
  /// （见 [paint] 里的探针），缩放会一并带出单元格宽、行高与基线 ——
  /// 这正是系统字号 >1 时自绘侧原来缺的那一截。
  double get scaledFontSize => textScaler.scale(fontSize);

  TextStyle get _style => terminalTextStyle(
    theme: theme,
    fontFamily: fontFamily,
    fontFamilyFallback: fontFamilyFallback,
    fontSize: fontSize,
    textScaler: textScaler,
  );

  /// @brief 绘制入口：只做计时与记账，真正的绘制在 [_paintScreen]。
  ///
  /// 用 `try/finally` 而不是在每个 `return` 前面补一行：`metrics` 拿不到时会提前
  /// 返回，漏记会让"到了却没画"凭空多出缺口。埋点**绝不**用 `debugPrint`
  /// （那会写进终端画面、触发自解析风暴），只走日志 isolate。
  @override
  void paint(Canvas canvas, Size size) {
    final startedUs = InputDiag.diag ? InputDiag.nowMicros() : 0;
    try {
      _paintScreen(canvas, size);
    } finally {
      _recordPaint(startedUs);
    }
  }

  /// @brief 当前帧的标识（同一帧内多次 `paint` 必须拿到同一个值）。
  ///
  /// 不用"现在几点"自己算：测试里连续两帧的时间戳可能完全相同，那样第二帧会被
  /// 误当成"同一帧"压掉。调度器的帧时间戳才是**一帧之内恒定**的那个量。
  /// 拿不到调度器（纯单测直接调 `paint`）时返回 null，由计数器当作独立帧。
  static int? _frameKey() {
    final scheduler = _scheduler();
    if (scheduler == null) return null;
    if (scheduler.schedulerPhase != SchedulerPhase.persistentCallbacks) {
      return null;
    }
    return scheduler.currentFrameTimeStamp.inMicroseconds;
  }

  /// @brief 调度器（拿不到就记住"拿不到"，别每帧抛一次异常）。
  static SchedulerBinding? _scheduler() {
    var available = _schedulerAvailable;
    if (available == null) {
      try {
        SchedulerBinding.instance;
        available = true;
      } catch (_) {
        available = false;
      }
      _schedulerAvailable = available;
    }
    return available ? SchedulerBinding.instance : null;
  }

  static bool? _schedulerAvailable;

  /// @brief 记一次绘制：先过计数器，需要写日志时才走日志 isolate（每帧最多一条）。
  void _recordPaint(int startedUs) {
    final micros = startedUs == 0 ? 0 : InputDiag.nowMicros() - startedUs;
    final emit = counters.record(
      seq: seq,
      dirtyRows: dirtyRows,
      micros: micros,
      frame: _frameKey(),
    );
    if (!emit || !InputDiag.diag) return;
    InputDiag.paintDone(
      seq: counters.lastSeq,
      dirty: counters.lastDirtyRows,
      micros: counters.lastMicros,
      paints: counters.logged,
      dup: counters.lastDup,
    );
  }

  /// @brief 真正的绘制（原 [paint] 主体）。
  void _paintScreen(Canvas canvas, Size size) {
    final paint = Paint()..color = theme.background;
    canvas.drawRect(Offset.zero & size, paint);

    // 单元格尺寸：用同字体的 'M' 量出宽度，高度由行高给出。
    // 与手势命中用同一份度量（`TerminalGridMetrics.measure`），保证指哪选哪。
    final metrics = TerminalGridMetrics.measure(_style);
    final cellWidth = metrics.cellWidth;
    final cellHeight = metrics.cellHeight;
    if (!metrics.isValid) return;

    // 逐行缓存：只有"这一帧真变了的行"才重新排版 + 重录绘制指令。
    // 判读依据见 `terminal_row_picture_cache.dart` 的头注释（真机日志里
    // `heavy` 占 58%–87%、单帧最长 25ms，而 `hb` 并没有长间隔 —— 慢在每帧的活，
    // 不是线程被堵）。
    final cache = TerminalRowPictureCache.of(counters);
    final signature = Object.hash(
      cellWidth,
      cellHeight,
      cols,
      rows.length,
      padding.left,
      padding.top,
      scaledFontSize,
      fontFamily,
      theme.background,
      theme.foreground,
      theme.selection,
      theme.cursor,
    );
    for (var y = 0; y < rows.length; y++) {
      final line = y < cellRows.length ? cellRows[y] : null;
      final hasCells =
          line != null && line.length >= cols * TerminalCell.intsPerCell;
      final selected = _selectionRange(y, hasCells ? line : null);
      final cellRow = hasCells ? line : null;
      final picture = cache.obtain(
        y: y,
        text: rows[y],
        cells: cellRow,
        selectionStart: selected?.start ?? -1,
        selectionEnd: selected?.end ?? -1,
        signature: signature,
        paint: (Canvas rowCanvas) {
          if (cellRow != null) {
            _paintCellRow(rowCanvas, cellRow, y, cellWidth, cellHeight, selected);
          } else {
            if (selected != null) {
              _paintSelection(rowCanvas, selected, y, cellWidth, cellHeight);
            }
            _paintTextRow(rowCanvas, rows[y], y, cellWidth, cellHeight);
          }
        },
      );
      canvas.drawPicture(picture);
    }

    // 光标：方块，半透明底色 + 取反边框。
    if (cursorVisible &&
        cursorY >= 0 &&
        cursorY < rows.length &&
        cursorX >= 0) {
      final rect = RRect.fromRectAndRadius(
        Rect.fromLTWH(
          padding.left + cursorX * cellWidth,
          padding.top + cursorY * cellHeight,
          cellWidth,
          cellHeight,
        ),
        const Radius.circular(1),
      );
      canvas.drawRRect(rect, Paint()..color = theme.cursor);
    }
  }

  /// @brief 第 [y] 行要画的选区列区间（已按宽字符整字对齐）；没有选区返回 null。
  ///
  /// [row] 是这一行的 cell 数据，用来判断宽字符；没有 cell 数据时按原区间画。
  ColumnRange? _selectionRange(int y, CellRow? row) {
    final sel = selection;
    if (sel == null || cols <= 0) return null;
    final range = sel.rangeForLine(firstLine + y, cols);
    if (range == null) return null;
    var start = range.start;
    var end = range.end;
    if (row != null && row.length >= cols * TerminalCell.intsPerCell) {
      // 高亮也按整字画：只高亮半个中文比不高亮更难看。
      if (start > 0 &&
          TerminalCell.widthOf(row[(start - 1) * TerminalCell.intsPerCell]) ==
              2) {
        start -= 1;
      }
      if (end + 1 < cols &&
          TerminalCell.widthOf(row[end * TerminalCell.intsPerCell]) == 2) {
        end += 1;
      }
    }
    return ColumnRange(start, end);
  }

  /// @brief 铺一行选区的底色（半透明，画在文字下面）。
  void _paintSelection(
    Canvas canvas,
    ColumnRange range,
    int y,
    double cellWidth,
    double cellHeight,
  ) {
    canvas.drawRect(
      Rect.fromLTWH(
        padding.left + range.start * cellWidth,
        padding.top + y * cellHeight,
        range.length * cellWidth,
        cellHeight,
      ),
      Paint()..color = theme.selection,
    );
  }

  /// @brief 按 cell 画一整行：背景逐 cell 铺，文字按「同样式的连续 run」合并。
  ///
  /// 合并策略：从当前列往后扫，只要下一个 cell 的
  /// `content` 宽度为 1（不是空白、不是宽字符/宽字符占位）且
  /// `foreground` / `background` / `flags` 三个裸值完全相同，就并进同一段，
  /// 最后一段只做**一次** `TextPainter.layout()`。
  /// 为什么用裸值比较而不是先解析成 `Color`：同一组裸值在同一个
  /// [TerminalTheme] 下必然解析出同一组颜色/字体属性（解析是纯函数），
  /// 用裸值比较既等价又便宜。
  ///
  /// 为什么宽字符不并进 run：CJK/Emoji 的字形本身占两格，
  /// 混进等宽 run 会让后面的字符整体偏移一格（见 `painter.dart:150-161`：
  /// xterm 自己也是逐 cell 定位、宽字符跳过下一格）。所以宽字符单独成段、
  /// 单独定位，占一格宽度的字符才合并。
  void _paintCellRow(
    Canvas canvas,
    CellRow row,
    int y,
    double cellWidth,
    double cellHeight,
    ColumnRange? selected,
  ) {
    final top = padding.top + y * cellHeight;

    // 第 1 遍：底色逐 cell 铺。
    //
    // 必须**每个** cell 各铺一次，不能"一段只铺一次"：一段 run 里虽然
    // 前景/背景裸值相同，但底色是 cell 的属性，漏铺会让底色只出现在
    // 段首那一格（本文件第一版就这么错过一次，靠截图比对抓出来的）。
    // 规则与 `painter.dart:222-240` 一致：反显时用前景裸值当底色，
    // 背景裸值是 normal（0 类型）时不铺底色（让画布底色透出来）；
    // 宽字符的底色铺两格、然后跳过占位格（同 `painter.dart:150-161`）。
    var x = 0;
    while (x < cols) {
      final base = x * TerminalCell.intsPerCell;
      final flags = row[base + 3];
      final fill = colors.backgroundOf(
        foreground: row[base + 1],
        background: row[base + 2],
        flags: flags,
      );
      final width = TerminalCell.widthOf(row[base]);
      if (fill != null) {
        final spans = width == 2 ? 2 : 1;
        canvas.drawRect(
          Rect.fromLTWH(
            padding.left + x * cellWidth,
            top,
            cellWidth * spans + 1,
            cellHeight,
          ),
          Paint()..color = fill,
        );
      }
      x += width == 2 ? 2 : 1;
    }

    // 选区底色夹在"底色"与"文字"两遍之间：既能盖住 cell 底色，
    // 又不会把文字糊掉（画在文字之后就成了蒙层）。
    if (selected != null) {
      _paintSelection(canvas, selected, y, cellWidth, cellHeight);
    }

    // 第 2 遍：文字，把同样式的连续 cell 合并成一段、每段只 layout 一次。
    x = 0;
    while (x < cols) {
      final base = x * TerminalCell.intsPerCell;
      final content = row[base];
      final foreground = row[base + 1];
      final background = row[base + 2];
      final flags = row[base + 3];
      final width = TerminalCell.widthOf(content);
      final codePoint = TerminalCell.codePointOf(content);

      if (codePoint == 0) {
        // 空白/宽字符占位格：没有任何字形要画。
        x += width == 2 ? 2 : 1;
        continue;
      }

      if (width == 2) {
        _paintRun(
          canvas,
          String.fromCharCode(codePoint),
          foreground: foreground,
          background: background,
          flags: flags,
          left: padding.left + x * cellWidth,
          top: top,
        );
        x += 2;
        continue;
      }

      var end = x + 1;
      while (end < cols) {
        final next = end * TerminalCell.intsPerCell;
        if (TerminalCell.widthOf(row[next]) != 1) break;
        if (row[next + 1] != foreground ||
            row[next + 2] != background ||
            row[next + 3] != flags) {
          break;
        }
        end++;
      }

      _paintRun(
        canvas,
        _runText(row, x, end, flags),
        foreground: foreground,
        background: background,
        flags: flags,
        left: padding.left + x * cellWidth,
        top: top,
      );
      x = end;
    }
  }

  /// @brief 把 `[start, end)` 列拼成一段文本。
  ///
  /// 下划线 + 空格要换成不换行空格 0xA0：Flutter 不会给"孤立空格"画下划线，
  /// 这是 xterm 的既有绕法（`painter.dart:198-207`），照抄以保持像素一致。
  String _runText(CellRow row, int start, int end, int flags) {
    final buffer = StringBuffer();
    for (var i = start; i < end; i++) {
      var code = TerminalCell.codePointOf(row[i * TerminalCell.intsPerCell]);
      if (code == 0) continue;
      if (code == 0x20 && flags & CellFlags.underline != 0) {
        code = 0xA0;
      }
      buffer.writeCharCode(code);
    }
    return buffer.toString();
  }

  /// @brief 画一段同样式的文本（一次 layout）。
  void _paintRun(
    Canvas canvas,
    String text, {
    required int foreground,
    required int background,
    required int flags,
    required double left,
    required double top,
  }) {
    if (text.isEmpty) return;
    final style = TextStyle(
      fontFamily: fontFamily,
      fontFamilyFallback: fontFamilyFallback,
      fontSize: scaledFontSize,
      height: 1.2,
      color: colors.foregroundOf(
        foreground: foreground,
        background: background,
        flags: flags,
      ),
      fontWeight: flags & CellFlags.bold != 0
          ? FontWeight.bold
          : FontWeight.normal,
      fontStyle: flags & CellFlags.italic != 0
          ? FontStyle.italic
          : FontStyle.normal,
      decoration: flags & CellFlags.underline != 0
          ? TextDecoration.underline
          : TextDecoration.none,
    );
    final tp = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, Offset(left, top));
    tp.dispose();
  }

  /// @brief 兜底：没有 cell 数据的行仍按"整行一个 TextPainter"画。
  ///
  /// 这条路径只服务"只发 [ScreenPatch.dirtyRows] 的老调用方"（M1 的兼容面），
  /// 引擎现在总会带 cell，所以正常运行时不会走到这里。
  void _paintTextRow(
    Canvas canvas,
    String line,
    int y,
    double cellWidth,
    double cellHeight,
  ) {
    if (line.isEmpty) return;
    final tp = TextPainter(
      text: TextSpan(text: line, style: _style),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, Offset(padding.left, padding.top + y * cellHeight));
    tp.dispose();
  }

  @override
  bool shouldRepaint(_ScreenPainter oldDelegate) {
    if (oldDelegate.cursorVisible != cursorVisible) return true;
    if (oldDelegate.selection != selection) return true;
    if (oldDelegate.firstLine != firstLine) return true;
    if (oldDelegate.cursorX != cursorX || oldDelegate.cursorY != cursorY) {
      return true;
    }
    if (oldDelegate.cols != cols) return true;
    if (oldDelegate.theme != theme ||
        oldDelegate.fontSize != fontSize ||
        oldDelegate.textScaler != textScaler ||
        oldDelegate.fontFamily != fontFamily ||
        !_sameFallback(oldDelegate.fontFamilyFallback, fontFamilyFallback) ||
        oldDelegate.padding != padding) {
      return true;
    }
    if (oldDelegate.rows.length != rows.length) return true;
    for (var i = 0; i < rows.length; i++) {
      if (oldDelegate.rows[i] != rows[i]) return true;
    }
    // cell 行是整行替换的（每次补丁换一个新的 Int32List），比引用就够快。
    if (oldDelegate.cellRows.length != cellRows.length) return true;
    for (var i = 0; i < cellRows.length; i++) {
      if (!identical(oldDelegate.cellRows[i], cellRows[i])) return true;
    }
    return false;
  }

  /// @brief 两张 fallback 表是否逐项相同（null 与空表视为不同，语义上后者会
  /// 真的清空回退链）。
  static bool _sameFallback(List<String>? a, List<String>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return false;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// @brief 把 cell 里的**裸颜色/属性值**解析成实际颜色。
///
/// 规则逐行照抄 xterm 4.0.0 自己的渲染器，不自创映射：
/// * 颜色类型/取值位掩码：`lib/src/core/cell.dart:49-59`（`CellColor`）；
/// * 前景/背景解析分支：`lib/src/ui/painter.dart:244-278`
///   （`resolveForegroundColor` / `resolveBackgroundColor`）；
/// * 反显（inverse）与 faint 的处理：`lib/src/ui/painter.dart:173-240`；
/// * 256 色调色板：`lib/src/ui/palette_builder.dart:5-118`（`PaletteBuilder`）。
///
/// 为什么把 `PaletteBuilder` 抄一份：那个类只从 `package:xterm/src/ui/` 下的
/// 私有库导出，`package:xterm/xterm.dart` 与 `package:xterm/ui.dart` 都没有
/// 导出它（`lib/ui.dart:1-10`），直接 import `src/` 会踩
/// `implementation_imports` lint。所以这里等价复刻，并用注释钉住出处，
/// 将来升级 xterm 时按上面行号逐条核对。
class TerminalCellColors {
  TerminalCellColors(TerminalTheme theme)
    : _theme = theme,
      _palette = List<Color>.generate(
        256,
        (i) => _paletteColor(theme, i),
        growable: false,
      );

  final TerminalTheme _theme;
  final List<Color> _palette;

  /// @brief cell 的**文字**颜色。
  Color foregroundOf({
    required int foreground,
    required int background,
    required int flags,
  }) {
    var color = flags & CellFlags.inverse == 0
        ? _resolveForeground(foreground)
        : _resolveBackground(background);
    if (flags & CellFlags.faint != 0) {
      color = color.withValues(alpha: 0.5);
    }
    return color;
  }

  /// @brief cell 的**底色**；null 表示不必铺底（透出终端背景）。
  Color? backgroundOf({
    required int foreground,
    required int background,
    required int flags,
  }) {
    if (flags & CellFlags.inverse != 0) {
      return _resolveForeground(foreground);
    }
    if (background & CellColor.typeMask == CellColor.normal) return null;
    return _resolveBackground(background);
  }

  Color _resolveForeground(int cellColor) {
    final colorType = cellColor & CellColor.typeMask;
    final colorValue = cellColor & CellColor.valueMask;
    switch (colorType) {
      case CellColor.normal:
        return _theme.foreground;
      case CellColor.named:
      case CellColor.palette:
        return _palette[colorValue];
      case CellColor.rgb:
      default:
        return Color(colorValue | 0xFF000000);
    }
  }

  Color _resolveBackground(int cellColor) {
    final colorType = cellColor & CellColor.typeMask;
    final colorValue = cellColor & CellColor.valueMask;
    switch (colorType) {
      case CellColor.normal:
        return _theme.background;
      case CellColor.named:
      case CellColor.palette:
        return _palette[colorValue];
      case CellColor.rgb:
      default:
        return Color(colorValue | 0xFF000000);
    }
  }

  /// @brief 256 色索引 → 实际颜色（= `PaletteBuilder.paletteColor`）。
  static Color _paletteColor(TerminalTheme theme, int colNum) {
    switch (colNum) {
      case 0:
        return theme.black;
      case 1:
        return theme.red;
      case 2:
        return theme.green;
      case 3:
        return theme.yellow;
      case 4:
        return theme.blue;
      case 5:
        return theme.magenta;
      case 6:
        return theme.cyan;
      case 7:
        return theme.white;
      case 8:
        return theme.brightBlack;
      case 9:
        return theme.brightRed;
      case 10:
        return theme.brightGreen;
      case 11:
        return theme.brightYellow;
      case 12:
        return theme.brightBlue;
      case 13:
        return theme.brightMagenta;
      case 14:
        return theme.brightCyan;
      case 15:
        return theme.white;
    }

    if (colNum < 232) {
      var r = 0;
      var g = 0;
      var b = 0;

      final index = colNum - 16;

      for (var i = 0; i < index; i++) {
        if (b == 0) {
          b = 95;
        } else if (b < 255) {
          b += 40;
        } else {
          b = 0;
          if (g == 0) {
            g = 95;
          } else if (g < 255) {
            g += 40;
          } else {
            g = 0;
            if (r == 0) {
              r = 95;
            } else if (r < 255) {
              r += 40;
            } else {
              break;
            }
          }
        }
      }

      return Color.fromARGB(0xFF, r, g, b);
    }

    // 232..255 的灰阶表，与 `palette_builder.dart:93-118` 的 `_grayscaleColors`
    // 逐项相同（8 + 10*(n-232)，三个通道一致）。
    final step = (colNum.clamp(232, 255) - 232) * 10 + 8;
    return Color.fromARGB(0xFF, step, step, step);
  }
}
