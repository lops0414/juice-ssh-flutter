import 'dart:ui';

import 'package:flutter/painting.dart';
import 'package:xterm/xterm.dart';

/// @brief 终端单元格的像素尺寸。
///
/// 算法与 xterm 的 `calcCharSize`（xterm 4.0.0
/// `lib/src/ui/char_metrics.dart`）**完全一致**：用 `'mmmmmmmmmm'` 排一段
/// 段落，宽度取平均、段落高度作行高。
///
/// 为什么必须一致：xterm 内部用这份尺寸算行列数与滚动偏移
/// （`render.dart`：`_viewportHeight = size.height - padding.vertical`、
/// `_maxScrollExtent = 行数 * 行高 - _viewportHeight`、
/// 绘制原点 `_lineOffset = -scrollOffset + padding.top`）。
/// 只要视口高度不是行高的整数倍，滚到底时**首行就会被切成半行** ——
/// 真机横屏实测到的"顶部字符没显示全 + 残留脏字"就是这个。
/// 所以在外面按同一份尺寸把控件裁成整数行，余量留在右下角。
Size terminalCellSize(TerminalStyle style, TextScaler textScaler) {
  const test = 'mmmmmmmmmm';
  final textStyle = style.toTextStyle();
  final builder = ParagraphBuilder(textStyle.getParagraphStyle());
  builder.pushStyle(textStyle.getTextStyle(textScaler: textScaler));
  builder.addText(test);

  final paragraph = builder.build();
  paragraph.layout(const ParagraphConstraints(width: double.infinity));

  return Size(
    paragraph.maxIntrinsicWidth / test.length,
    paragraph.height,
  );
}

/// @brief 终端网格的适配结果。
class TerminalGridFit {
  /// @brief 构造一次适配结果。
  const TerminalGridFit({
    required this.columns,
    required this.rows,
    required this.width,
    required this.height,
  });

  /// @brief 列数（xterm 会算出同一个值）。
  final int columns;

  /// @brief 行数（xterm 会算出同一个值）。
  final int rows;

  /// @brief 控件宽度 = 列数 × 单元格宽 + 左右边距。
  final double width;

  /// @brief 控件高度 = 行数 × 单元格高 + 上下边距。
  ///
  /// 关键性质：[height] - 2 × 边距 一定是单元格高的整数倍。
  final double height;
}

/// @brief 把可用区域切成整数个单元格，余量留在右下角。
///
/// 原版（jackpal 的 `EmulatorView`）也是这个口径：先按行高算出能放几行，
/// 剩下的像素不参与绘制，所以永远不会有半行。
TerminalGridFit fitTerminalGrid({
  required Size available,
  required Size cell,
  required double margin,
}) {
  final innerWidth = available.width - margin * 2;
  final innerHeight = available.height - margin * 2;

  var columns = cell.width <= 0 ? 1 : (innerWidth / cell.width).floor();
  var rows = cell.height <= 0 ? 1 : (innerHeight / cell.height).floor();
  if (columns < 1) columns = 1;
  if (rows < 1) rows = 1;

  return TerminalGridFit(
    columns: columns,
    rows: rows,
    width: columns * cell.width + margin * 2,
    height: rows * cell.height + margin * 2,
  );
}
