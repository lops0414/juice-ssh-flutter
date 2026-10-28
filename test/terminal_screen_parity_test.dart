import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_cell.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_engine.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_screen_view.dart';
import 'package:xterm/xterm.dart';

/// @brief 同一段 ANSI 脚本，两边各自渲染一次、逐像素比对。
///
/// 基准侧：xterm 自己的 `TerminalView`（`package:xterm`）。
/// 被测侧：`TerminalScreenController` + 自绘的 `TerminalScreenView`。
///
/// 为什么要这层测试：`TerminalScreenView` 绕过了 xterm 的绘制层，
/// 它到底是不是"像素级等价的自绘"，只能靠同一份输入渲染两次来量。
/// 纯文本 + 等宽字体下，两边差异只可能来自几何（单元格宽/行高/基线/
/// 行原点取整/背景铺满范围）与宽字符占位，这类偏差看截图看不出来，
/// 比像素才露馅。
void main() {
  testWidgets(
    'TerminalScreenView 与 xterm TerminalView 逐像素一致'
    '（noScaling / linear(1.3) / linear(2.0)）',
    (tester) async {
      // 两组参数各跑一次：**同一个** scaler 必须同时喂给 xterm 侧与自绘侧。
      final ratios = <String, double>{};
      final errors = <String, Object>{};
      for (final scaler in _scalers) {
        final label = _labelOf(scaler);
        try {
          ratios[label] = await runParity(tester, scaler, _fontFamily);
        } catch (error) {
          // 单组失败（尺寸不一致 / 基准图空 / 断言挂）不打断另一组：
          // 两组数字都要能打出来，否则没法判断是不是缩放引入的差异。
          errors[label] = error;
        }
      }

      // 两组的百分比一律打出来 —— 即使断言挂了也要看得到数字。
      for (final scaler in _scalers) {
        final label = _labelOf(scaler);
        final ratio = ratios[label];
        // ignore: avoid_print
        print(
          '[汇总] $label：'
          '${ratio == null ? '<失败>' : '${(ratio * 100).toStringAsFixed(3)}%'}',
        );
      }
      expect(errors.keys, isEmpty, reason: '有参数组没跑完：$errors');

      // 三组断言门限**完全相同**（都是 < 1%）：2.0 组也不放宽。
      for (final scaler in _scalers) {
        final label = _labelOf(scaler);
        expect(
          ratios[label] ?? 1.0,
          lessThan(0.01),
          reason: '[$label] 与 xterm 的像素差异占比 ≥ 1%：'
              '说明自绘侧的单元格宽/行高/基线没有跟着 textScaler 走',
        );
      }
    },
  );
}

/// @brief 覆盖"不缩放"、"系统字号 1.3 倍"、"系统字号 2.0 倍"三组。
///
/// 为什么必须参数化：系统字号 >1 时 xterm 的 `TerminalView` 会跟着放大
/// （`terminal_view.dart:233`：`widget.textScaler ?? MediaQuery.textScalerOf(context)`），
/// 自绘侧如果只按 `fontSize` 画就会偏小 —— 这类几何差异只能靠"同一缩放值下
/// 两边逐像素比"才能锁住。
const _scalers = <TextScaler>[
  TextScaler.noScaling,
  TextScaler.linear(1.3),
  // 清单 8.5：2.0× 是辅助功能里的常见档位，格子几何跟着放大时最容易暴露
  // "只按 fontSize 取整"这类偏差，所以同样用 1% 门限锁住。
  TextScaler.linear(2.0),
];

/// @brief 日志/断言里用的名字（不依赖 `TextScaler.toString()` 的实现细节）。
String _labelOf(TextScaler scaler) {
  final factor = scaler.scale(1);
  return factor == 1.0 ? 'noScaling' : 'linear($factor)';
}

/// @brief 用**同一组**参数把两边各渲染一次，返回不匹配像素占比。
///
/// * [tester]：当前测试的 tester。
/// * [scaler]：两边共用的字号缩放（xterm 走 `TerminalView.textScaler`，
///   自绘侧走 `TerminalScreenView.textScaler`；已确认 xterm 的构造参数
///   优先于 `MediaQuery`，见 `terminal_view.dart:233`，所以不必再包一层
///   `MediaQuery`）。
/// * [family]：两边共用的字体族。
///
/// 返回 `0..1` 的占比；尺寸不一致、基准图是空的这类"比不了"的情况直接
/// 抛断言失败（返回 0 会把假一致当成通过）。
Future<double> runParity(
  WidgetTester tester,
  TextScaler scaler,
  String family,
) async {
  final label = _labelOf(scaler);

  // 固定画布尺寸（两边完全相同）。
  const surface = Size(400, 200);
  final screenKey = GlobalKey();
  final xtermKey = GlobalKey();

  // ---------------------------------------------------------------
  // 基准侧：xterm 的 TerminalView
  // ---------------------------------------------------------------
  final xtermTerminal = Terminal(maxLines: 1000, reflowEnabled: false);

  // 光标画法取决于**焦点**与可见模式：xterm 未聚焦画 1px 描边方块、
  // 聚焦画实心方块（`painter.dart:88-123`），而 `TerminalScreenView`
  // 不建模焦点。本测试比对的是字符/颜色/属性，所以两边都关掉光标。
  xtermTerminal.setCursorVisibleMode(false);

  await tester.pumpWidget(
    MaterialApp(
      home: Center(
        child: RepaintBoundary(
          key: xtermKey,
          child: SizedBox(
            width: surface.width,
            height: surface.height,
            child: TerminalView(
              xtermTerminal,
              theme: _theme(),
              textStyle: _textStyle(family),
              // 与自绘侧传**同一个** TextScaler（xterm 的构造参数优先于
              // MediaQuery，见 `terminal_view.dart:233`）。
              textScaler: scaler,
              readOnly: true,
              autofocus: false,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();

  // 先让 `TerminalView` 自己把 terminal resize 到能装进 400x200 的行列数，
  // 再写脚本 —— 否则会写进默认的窄缓冲区里被折行。
  xtermTerminal.write(_script);
  await tester.pumpAndSettle();

  final cols = xtermTerminal.viewWidth;
  final rows = xtermTerminal.viewHeight;
  expect(cols, greaterThan(0));
  expect(rows, greaterThan(0));

  final expected = await _capture(tester, xtermKey);

  // 自检：这张基准图必须**真的**画了字、落了颜色、并且画到了第二行，
  // 否则"两边都空白"也会被判成一致，测试就变成了空转。
  var redPixels = 0;
  var greenPixels = 0;
  var secondRowPixels = 0;
  // 第 2 行的字形落在 `[cellHeight, 2 * cellHeight)` 这一格靠上的部分。
  // 单元格高度 = 缩放后的字号 × 行高（`painter.dart:62` 用的就是这个字号），
  // 所以窗口必须按缩放后的高度推 —— 写死 20..30 的话，1.3 组会误判成"第二
  // 行是空的"。
  final cellHeight = scaler.scale(_fontSize) * _lineHeight;
  final secondRowTop = cellHeight + 2;
  final secondRowBottom = cellHeight * 2 - 2;
  for (var y = 0; y < expected.height; y++) {
    for (var x = 0; x < expected.width; x++) {
      final i = (y * expected.width + x) * 4;
      final r = expected.pixels[i];
      final g = expected.pixels[i + 1];
      final b = expected.pixels[i + 2];
      if (r == _bgRed && g == _bgGreen && b == _bgBlue) continue;
      if (r > 150 && g < 80 && b < 80) redPixels++;
      if (g > 110 && r < 110) greenPixels++;
      if (y >= secondRowTop && y <= secondRowBottom) secondRowPixels++;
    }
  }
  expect(redPixels, greaterThan(20), reason: '基准图里没有红色字，脚本没生效');
  expect(greenPixels, greaterThan(20), reason: '基准图里没有绿色字，脚本没生效');
  expect(
    secondRowPixels,
    greaterThan(20),
    reason: '基准图第二行是空的，行高/行原点没有被覆盖到',
  );

  // ---------------------------------------------------------------
  // 被测侧：Terminal（不起 isolate）+ TerminalScreenController + 自绘 View
  // ---------------------------------------------------------------
  final screenTerminal = Terminal(maxLines: 1000, reflowEnabled: false);
  screenTerminal
    ..resize(cols, rows)
    ..write(_script);

  final controller = TerminalScreenController()..cursorVisible = false;
  controller.applyPatch(_patchFrom(screenTerminal));

  await tester.pumpWidget(
    MaterialApp(
      home: Center(
        child: RepaintBoundary(
          key: screenKey,
          child: SizedBox(
            width: surface.width,
            height: surface.height,
            child: TerminalScreenView(
              controller: controller,
              theme: _theme(),
              fontFamily: family,
              fontFamilyFallback: <String>[family],
              fontSize: _fontSize,
              // 与基准侧传**同一个** TextScaler。
              textScaler: scaler,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();

  final actual = await _capture(tester, screenKey);

  // 尺寸不一致说明几何已经跑偏，直接 fail 并打印两边尺寸。
  expect(
    '${actual.width}x${actual.height}',
    '${expected.width}x${expected.height}',
    reason: '两边截图尺寸不一致：'
        'xterm=${expected.width}x${expected.height} '
        'screen=${actual.width}x${actual.height}',
  );

  final result = _diff(expected, actual);
  // ignore: avoid_print
  print(
    '[$label] 像素比对：$cols x $rows 单元格，画布 ${expected.width}x'
    '${expected.height}，不一致 ${result.mismatched} / ${result.total} '
    '= ${(result.ratio * 100).toStringAsFixed(3)}%',
  );
  if (result.first.isNotEmpty) {
    // ignore: avoid_print
    print('[$label] 前 ${result.first.length} 个不一致坐标：${result.first.join(' ')}');
  }

  return result.ratio;
}

/// @brief 字体族：两边都用系统等宽字体，**不**加载 assets 字体。
const _fontFamily = 'monospace';

/// @brief 字号。
const _fontSize = 14.0;

/// @brief 行高（与 [TerminalScreenView] 内部的 `height: 1.2` 一致）。
const _lineHeight = 1.2;

/// @brief 同一段 ANSI 脚本：普通文本 + 红 + 粗体绿 + 反显 + 中文。
///
/// 第二行故意留着：单元格行高/行原点只要差半个像素，第一行（y=0）是看不出来的，
/// 换行后才会整行漂移 —— 所以必须至少画到第二行。
const _script = 'plain '
    '\x1b[31mred\x1b[0m '
    '\x1b[1;32mbold\x1b[0m '
    '\x1b[7minverse\x1b[0m '
    '中'
    '\r\n'
    'second \x1b[7minv\x1b[0m \x1b[4munderline\x1b[0m 中';

/// @brief 两边共用的 xterm 文字样式。
///
/// `fontFamilyFallback` 也钉成同一个值（`[family]`，自绘侧同步传）：xterm 默认
/// fallback 表很长（`terminal_text_style.dart:9-24`），不抹平就会出现"某个字形
/// 偷偷换了字体"的假差异。
///
/// 这里**只**给不随 textScaler 变的部分；缩放由两边的 `textScaler` 参数施加。
TerminalStyle _textStyle(String family) => TerminalStyle(
      fontSize: _fontSize,
      height: _lineHeight,
      fontFamily: family,
      fontFamilyFallback: <String>[family],
    );

/// @brief 主题背景色（`0x002B36`）的三个通道。
///
/// 单独写出来是给"基准图非空"自检用的：直接比 `Color` 通道要跟着 Flutter 的
/// `Color` API 变（`.red` → `.r`），这里只认 RGB 三个整数。
const _bgRed = 0x00;
const _bgGreen = 0x2B;
const _bgBlue = 0x36;

/// @brief 两边共用的配色（前景/背景/ANSI 8 色都有区分度）。
TerminalTheme _theme() => const TerminalTheme(
      cursor: Color(0xFFFFFFFF),
      selection: Color(0xFF444444),
      foreground: Color(0xFFEEEEEE),
      background: Color(0xFF002B36),
      black: Color(0xFF000000),
      red: Color(0xFFCC0000),
      green: Color(0xFF4E9A06),
      yellow: Color(0xFFC4A000),
      blue: Color(0xFF3465A4),
      magenta: Color(0xFF75507B),
      cyan: Color(0xFF06989A),
      white: Color(0xFFD3D7CF),
      brightBlack: Color(0xFF555753),
      brightRed: Color(0xFFEF2929),
      brightGreen: Color(0xFF8AE234),
      brightYellow: Color(0xFFFCE94F),
      brightBlue: Color(0xFF729FCF),
      brightMagenta: Color(0xFFAD7FA8),
      brightCyan: Color(0xFF34E2E2),
      brightWhite: Color(0xFFFFFFFF),
      searchHitBackground: Color(0xFFFFFF00),
      searchHitBackgroundCurrent: Color(0xFF00FF00),
      searchHitForeground: Color(0xFF000000),
    );

/// @brief 从 [terminal] 的可见窗口造一份整屏补丁（= 引擎的 `emit(full: true)`）。
///
/// 与 `terminal_engine.dart` 的 `visibleLines()` 同口径：取**最后 `rows` 行**，
/// 不足的补空行；每行用 `fillCellRow` 平铺成 `cols * 4` 的 `Int32List`。
ScreenPatch _patchFrom(Terminal terminal) {
  final cols = terminal.viewWidth;
  final rows = terminal.viewHeight;
  final lines = terminal.buffer.lines;
  final start = (lines.length - rows).clamp(0, lines.length);
  final scratch = CellData.empty();

  final texts = <String>[];
  final cells = <Int32List>[];
  for (var y = 0; y < rows; y++) {
    final index = start + y;
    final row = Int32List(TerminalCell.rowLength(cols));
    if (index < lines.length) {
      fillCellRow(lines[index], row, cols: cols, scratch: scratch);
      texts.add(lines[index].getText());
    } else {
      texts.add('');
    }
    cells.add(row);
  }

  return ScreenPatch(
    cols: cols,
    rows: rows,
    cursorX: terminal.buffer.cursorX,
    cursorY: terminal.buffer.cursorY,
    firstDirtyRow: 0,
    dirtyRows: texts,
    dirtyCells: cells,
    full: true,
  );
}

/// @brief 一张截图的原始 RGBA 像素。
class _Frame {
  _Frame(this.width, this.height, this.pixels);

  final int width;
  final int height;
  final Uint8List pixels;
}

/// @brief 把 [key] 这个 `RepaintBoundary` 抓成 1:1 的 RGBA 位图。
///
/// `toImage()` 必须在 `runAsync` 里跑，否则测试时钟不走、Future 永远不完成。
Future<_Frame> _capture(WidgetTester tester, GlobalKey key) async {
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;

  ui.Image? image;
  await tester.runAsync(() async {
    image = await boundary.toImage(pixelRatio: 1.0);
  });
  expect(image, isNotNull, reason: 'RepaintBoundary.toImage() 没有返回图像');

  ByteData? bytes;
  await tester.runAsync(() async {
    bytes = await image!.toByteData(format: ui.ImageByteFormat.rawRgba);
  });
  expect(bytes, isNotNull, reason: 'Image.toByteData(rawRgba) 返回 null');

  return _Frame(image!.width, image!.height, bytes!.buffer.asUint8List());
}

/// @brief 像素比对结果。
class _DiffResult {
  _DiffResult(this.mismatched, this.total, this.first);

  /// @brief 不一致的像素个数。
  final int mismatched;

  /// @brief 总像素个数。
  final int total;

  /// @brief 前 20 个不一致坐标（`(x,y)`）。
  final List<String> first;

  /// @brief 不一致占比。
  double get ratio => total == 0 ? 1 : mismatched / total;
}

/// @brief 逐像素比较两张同尺寸的 RGBA 图（RGBA 四通道全比）。
_DiffResult _diff(_Frame expected, _Frame actual) {
  final first = <String>[];
  var mismatched = 0;
  for (var y = 0; y < expected.height; y++) {
    for (var x = 0; x < expected.width; x++) {
      final i = (y * expected.width + x) * 4;
      if (expected.pixels[i] != actual.pixels[i] ||
          expected.pixels[i + 1] != actual.pixels[i + 1] ||
          expected.pixels[i + 2] != actual.pixels[i + 2] ||
          expected.pixels[i + 3] != actual.pixels[i + 3]) {
        mismatched++;
        if (first.length < 20) first.add('($x,$y)');
      }
    }
  }
  return _DiffResult(mismatched, expected.width * expected.height, first);
}
