import 'package:flutter/material.dart';
import 'package:xterm/xterm.dart';

import 'terminal_cell.dart';
import 'terminal_engine.dart';

/// @brief 终端可见屏幕的状态：只由引擎发来的 [ScreenPatch] 驱动。
///
/// UI **不做任何解析** —— 这里只有"每行 cell（含颜色/属性）+ 行文本 + 光标"。
/// 行文本留着做断言/调试与"没有 cell 数据的补丁"的兜底渲染。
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
    final reset = patch.full ||
        _rows.length != patch.rows ||
        _cols != patch.cols;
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
    notifyListeners();
  }
}

/// @brief 自绘终端屏幕：按"单元格网格"直接画，不经过 xterm 的 widget 层。
///
/// 目的：解析在引擎 isolate，绘制只做一次「cell → 字形」映射，
/// 洪峰输出时 UI 线程不会因为解析被占满（返回键永远优先）。
class TerminalScreenView extends StatelessWidget {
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
  /// [_ScreenPainter.scaledFontSize]。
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

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        return CustomPaint(
          painter: _ScreenPainter(
            rows: controller.rows,
            cellRows: controller.cellRows,
            cols: controller.cols,
            cursorX: controller.cursorX,
            cursorY: controller.cursorY,
            cursorVisible: controller.cursorVisible,
            theme: theme,
            fontFamily: fontFamily,
            fontFamilyFallback: fontFamilyFallback,
            fontSize: fontSize,
            textScaler: textScaler,
            padding: padding,
          ),
          child: const SizedBox.expand(),
        );
      },
    );
  }
}

class _ScreenPainter extends CustomPainter {
  _ScreenPainter({
    required this.rows,
    required this.cellRows,
    required this.cols,
    required this.cursorX,
    required this.cursorY,
    required this.cursorVisible,
    required this.theme,
    required this.fontFamily,
    required this.fontFamilyFallback,
    required this.fontSize,
    required this.textScaler,
    required this.padding,
  }) : colors = TerminalCellColors(theme);

  final List<String> rows;
  final List<CellRow?> cellRows;
  final int cols;
  final int cursorX;
  final int cursorY;
  final bool cursorVisible;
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

  TextStyle get _style => TextStyle(
        fontFamily: fontFamily,
        fontFamilyFallback: fontFamilyFallback,
        fontSize: scaledFontSize,
        color: theme.foreground,
        height: 1.2,
      );

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = theme.background;
    canvas.drawRect(Offset.zero & size, paint);

    // 单元格尺寸：用同字体的 'M' 量出宽度，高度由行高给出。
    final probe = TextPainter(
      text: TextSpan(text: 'M', style: _style),
      textDirection: TextDirection.ltr,
    )..layout();
    final cellWidth = probe.width;
    final cellHeight = probe.height;
    probe.dispose();
    if (cellWidth <= 0 || cellHeight <= 0) return;

    for (var y = 0; y < rows.length; y++) {
      final line = y < cellRows.length ? cellRows[y] : null;
      if (line != null && line.length >= cols * TerminalCell.intsPerCell) {
        _paintCellRow(canvas, line, y, cellWidth, cellHeight);
      } else {
        _paintTextRow(canvas, rows[y], y, cellWidth, cellHeight);
      }
    }

    // 光标：方块，半透明底色 + 取反边框。
    if (cursorVisible && cursorY >= 0 && cursorY < rows.length && cursorX >= 0) {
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
      fontWeight:
          flags & CellFlags.bold != 0 ? FontWeight.bold : FontWeight.normal,
      fontStyle:
          flags & CellFlags.italic != 0 ? FontStyle.italic : FontStyle.normal,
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
    if (oldDelegate.cursorX != cursorX || oldDelegate.cursorY != cursorY) {
      return true;
    }
    if (oldDelegate.cols != cols) return true;
    if (oldDelegate.theme != theme ||
        oldDelegate.fontSize != fontSize ||
        oldDelegate.textScaler != textScaler ||
        oldDelegate.fontFamily != fontFamily ||
        !_sameFallback(
          oldDelegate.fontFamilyFallback,
          fontFamilyFallback,
        ) ||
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
