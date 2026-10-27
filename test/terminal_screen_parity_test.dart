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
  for (final scenario in _scenarios) {
    _runParityTest(scenario);
  }
}

/// @brief 一组比对参数：两边必须用**同一个** [TextScaler]。
///
/// 为什么要参数化：系统字号 >1 时 xterm 的 `TerminalView` 会跟着放大
/// （`terminal_view.dart:233`：`widget.textScaler ?? MediaQuery.textScalerOf(context)`），
/// 自绘侧如果只按 `fontSize` 画就会偏小 —— 这类几何差异只能靠"同一缩放
/// 值下两边逐像素比"才能锁住。
class _Scenario {
  const _Scenario(this.label, this.textScaler);

  /// @brief 测试名/日志里用的标签。
  final String label;

  /// @brief 两边共用的字号缩放。
  final TextScaler textScaler;
}

/// @brief 至少覆盖"不缩放"与"系统字号 1.3 倍"两组。
const _scenarios = <_Scenario>[
  _Scenario('noScaling', TextScaler.noScaling),
  _Scenario('linear(1.3)', TextScaler.linear(1.3)),
];

/// @brief 跑一组参数下的逐像素比对。
void _runParityTest(_Scenario scenario) {
  testWidgets(
    'TerminalScreenView 与 xterm TerminalView 逐像素一致 (${scenario.label})',
    (tester) async {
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
                textStyle: _textStyle(),
                // 与自绘侧传**同一个** TextScaler（xterm 的构造参数优先于
                // MediaQuery，见 `terminal_view.dart:233`）。
                textScaler: scenario.textScaler,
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
    for (var y = 0; y < expected.height; y++) {
      for (var x = 0; x < expected.width; x++) {
        final i = (y * expected.width + x) * 4;
        final r = expected.pixels[i];
        final g = expected.pixels[i + 1];
        final b = expected.pixels[i + 2];
        if (r == _bgRed && g == _bgGreen && b == _bgBlue) continue;
        if (r > 150 && g < 80 && b < 80) redPixels++;
        if (g > 110 && r < 110) greenPixels++;
        // 第 2 行（y 属于 [16.8, 33.6) 那一格里靠内的部分）。
        if (y >= 20 && y <= 30) secondRowPixels++;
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
                fontFamily: _fontFamily,
                fontSize: _fontSize,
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
      '像素比对：$cols x $rows 单元格，画布 ${expected.width}x'
      '${expected.height}，不一致 ${result.mismatched} / ${result.total} '
      '= ${(result.ratio * 100).toStringAsFixed(3)}%',
    );
    if (result.first.isNotEmpty) {
      // ignore: avoid_print
      print('前 ${result.first.length} 个不一致坐标：${result.first.join(' ')}');
    }

    expect(
      result.ratio,
      lessThan(0.01),
      reason: '与 xterm 的像素差异占比 '
          '${(result.ratio * 100).toStringAsFixed(3)}% ≥ 1%，'
          '前 20 个不一致坐标：${result.first.join(' ')}',
    );
  });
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
/// `fontFamilyFallback` 也钉成同一个值：xterm 默认 fallback 表很长
/// （`terminal_text_style.dart:9-24`），而自绘侧没有 fallback 概念，
/// 不抹平就会出现"某个字形偷偷换了字体"的假差异。
TerminalStyle _textStyle() => const TerminalStyle(
      fontSize: _fontSize,
      height: _lineHeight,
      fontFamily: _fontFamily,
      fontFamilyFallback: [_fontFamily],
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
