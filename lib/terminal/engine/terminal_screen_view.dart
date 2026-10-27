import 'package:flutter/material.dart';
import 'package:xterm/xterm.dart';

import 'terminal_engine.dart';

/// @brief 终端可见屏幕的状态：只由引擎发来的 [ScreenPatch] 驱动。
///
/// UI **不做任何解析** —— 这里只有"行文本 + 光标位置"。
class TerminalScreenController extends ChangeNotifier {
  /// @brief 可见各行文本。
  List<String> get rows => _rows;
  List<String> _rows = const [];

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

  /// @brief 应用一份补丁。
  void applyPatch(ScreenPatch patch) {
    if (patch.full || _rows.length != patch.rows || _cols != patch.cols) {
      _rows = List<String>.filled(patch.rows, '');
    }
    final next = List<String>.from(_rows);
    for (var i = 0; i < patch.dirtyRows.length; i++) {
      final target = patch.firstDirtyRow + i;
      if (target >= 0 && target < next.length) {
        next[target] = patch.dirtyRows[i];
      }
    }
    _rows = next;
    _cols = patch.cols;
    _rowCount = patch.rows;
    _cursorX = patch.cursorX;
    _cursorY = patch.cursorY;
    notifyListeners();
  }
}

/// @brief 自绘终端屏幕：按"单元格网格"直接画，不经过 xterm 的 widget 层。
///
/// 目的：解析在引擎 isolate，绘制只做一次「文本 → 字形」映射，
/// 洪峰输出时 UI 线程不会因为解析被占满（返回键永远优先）。
class TerminalScreenView extends StatelessWidget {
  /// @brief 构造。
  const TerminalScreenView({
    super.key,
    required this.controller,
    required this.theme,
    this.fontFamily = 'monospace',
    this.fontSize = 14,
    this.padding = EdgeInsets.zero,
  });

  /// @brief 屏幕状态。
  final TerminalScreenController controller;

  /// @brief 终端配色。
  final TerminalTheme theme;

  /// @brief 字体族。
  final String fontFamily;

  /// @brief 字号。
  final double fontSize;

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
            cursorX: controller.cursorX,
            cursorY: controller.cursorY,
            theme: theme,
            fontFamily: fontFamily,
            fontSize: fontSize,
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
    required this.cursorX,
    required this.cursorY,
    required this.theme,
    required this.fontFamily,
    required this.fontSize,
    required this.padding,
  });

  final List<String> rows;
  final int cursorX;
  final int cursorY;
  final TerminalTheme theme;
  final String fontFamily;
  final double fontSize;
  final EdgeInsets padding;

  TextStyle get _style => TextStyle(
        fontFamily: fontFamily,
        fontSize: fontSize,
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
    if (cellWidth <= 0 || cellHeight <= 0) return;

    for (var y = 0; y < rows.length; y++) {
      final line = rows[y];
      if (line.isEmpty) continue;
      final tp = TextPainter(
        text: TextSpan(text: line, style: _style),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(
        canvas,
        Offset(padding.left, padding.top + y * cellHeight),
      );
    }

    // 光标：方块，半透明底色 + 取反边框。
    if (cursorY >= 0 && cursorY < rows.length && cursorX >= 0) {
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

  @override
  bool shouldRepaint(_ScreenPainter oldDelegate) {
    if (oldDelegate.cursorX != cursorX || oldDelegate.cursorY != cursorY) {
      return true;
    }
    if (oldDelegate.rows.length != rows.length) return true;
    for (var i = 0; i < rows.length; i++) {
      if (oldDelegate.rows[i] != rows[i]) return true;
    }
    return oldDelegate.theme != theme ||
        oldDelegate.fontSize != fontSize ||
        oldDelegate.fontFamily != fontFamily;
  }
}
