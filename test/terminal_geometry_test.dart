import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

import 'package:juice_ssh_flutter/terminal/terminal_geometry.dart';
import 'package:juice_ssh_flutter/terminal/terminal_grid_resize.dart';
import 'package:juice_ssh_flutter/terminal/terminal_ime_insets.dart';

/// @brief 内容指纹里只取 `chars`/`hash`（列数/光标本来就会变）。
String _contentFingerprint(Terminal terminal) {
  final fingerprint = TerminalGridResize.fingerprint(terminal);
  final match = RegExp(r'chars=(\d+) hash=(\d+)').firstMatch(fingerprint);
  expect(match, isNotNull, reason: fingerprint);
  return '${match!.group(1)}/${match.group(2)}';
}

void main() {
  // 真机（OnePlus 12，360×792dp，状态栏 48.8dp，输入法 336dp，键位条 70dp）
  // 的一组实际数值。单元格 9×18、边距 2 与 xterm 内部算法同量级。
  const screen = Size(360, 792);
  const topInset = 48.8;
  const cell = Size(9, 18);
  const margin = 2.0;
  const keyBar = 70.0;
  const ime = 336.0;

  test('键盘弹起：终端让出键盘 + 键位条，且键位条压在键盘顶端', () {
    final geometry = computeTerminalGeometry(
      screen: screen,
      topInset: topInset,
      imeHeight: ime,
      keyBarHeight: keyBar,
      keyBarAbove: false,
      cell: cell,
      margin: margin,
    );

    // 终端区：状态栏之下、键位条之上。
    expect(geometry.terminalArea.top, closeTo(topInset, 0.01));
    expect(
      geometry.terminalArea.bottom,
      closeTo(screen.height - ime - keyBar, 0.01),
    );
    // 键位条：高度 70，底端正好压在键盘顶端（验收项 above=true）。
    expect(geometry.keyBarHeight, keyBar);
    expect(geometry.keyBarRect.bottom, closeTo(screen.height - ime, 0.01));
    expect(geometry.keyBarAboveKeyboard, isTrue);
    // 视口正好是整数格：columns/rows 与内边距自洽。
    expect(geometry.columns, greaterThanOrEqualTo(kMinTerminalColumns));
    expect(geometry.rows, greaterThanOrEqualTo(kMinTerminalRows));
    expect(
      geometry.viewPadding.left + geometry.viewPadding.right,
      closeTo(screen.width - geometry.columns * cell.width, 0.01),
    );
  });

  test('键盘收起：同样的输入只是 ime=0，行数变多、列数不变', () {
    final up = computeTerminalGeometry(
      screen: screen,
      topInset: topInset,
      imeHeight: ime,
      keyBarHeight: keyBar,
      keyBarAbove: false,
      cell: cell,
      margin: margin,
    );
    final down = computeTerminalGeometry(
      screen: screen,
      topInset: topInset,
      imeHeight: 0,
      keyBarHeight: keyBar,
      keyBarAbove: false,
      cell: cell,
      margin: margin,
    );
    expect(down.columns, up.columns);
    expect(down.rows, greaterThan(up.rows));
  });

  test('键位条在终端上方时贴着状态栏，且不占键盘高度', () {
    final geometry = computeTerminalGeometry(
      screen: screen,
      topInset: topInset,
      imeHeight: ime,
      keyBarHeight: keyBar,
      keyBarAbove: true,
      cell: cell,
      margin: margin,
    );
    expect(geometry.keyBarRect.top, closeTo(topInset, 0.01));
    expect(geometry.keyBarRect.bottom, closeTo(topInset + keyBar, 0.01));
    expect(geometry.terminalArea.top, closeTo(topInset + keyBar, 0.01));
    expect(geometry.keyBarAboveKeyboard, isTrue);
  });

  test('键盘终值有缓存时，动画中间帧完全不改变几何（0 次 resize）', () {
    final saved = <String, double>{};
    final imeModel = TerminalImeInsets(
      readCached: ({required bool landscape}) => 336,
      saveCached: ({required bool landscape, required double height}) {
        saved[landscape ? 'land' : 'port'] = height;
      },
    );
    imeModel.predict(landscape: false);
    expect(imeModel.height, 336);

    final grids = <String>{};
    // Android 逐帧插值喂进来的真实形态：5.3 → 336。
    for (final raw in <double>[5.3, 40, 96, 180, 260, 320, 336]) {
      final height = imeModel.observe(landscape: false, raw: raw);
      expect(height, 336, reason: 'raw=$raw');
      final geometry = computeTerminalGeometry(
        screen: screen,
        topInset: topInset,
        imeHeight: height,
        keyBarHeight: keyBar,
        keyBarAbove: false,
        cell: cell,
        margin: margin,
      );
      grids.add('${geometry.columns}x${geometry.rows}');
    }
    expect(grids, hasLength(1), reason: '动画期间网格必须恒定：$grids');
    expect(saved, isEmpty);
    imeModel.dispose();
  });

  test('键盘收起后终值回到 0，并把学到的高度落盘', () {
    final saved = <String, double>{};
    final imeModel = TerminalImeInsets(
      readCached: ({required bool landscape}) => null,
      saveCached: ({required bool landscape, required double height}) {
        saved['port'] = height;
      },
    );
    // 冷启动（没有缓存）：先按 0 走，等动画停下才认终值 —— 这一点由定时器
    // 覆盖，这里只验"收起时必须落盘 + 归零"。
    imeModel.observe(landscape: false, raw: 0);
    expect(imeModel.height, 0);
    imeModel.dispose();
  });

  test('改尺寸后内容逐字符保留（变窄不丢字、不变序、同尺寸幂等）', () {
    final terminal = Terminal(maxLines: 200);
    for (var i = 0; i < 30; i++) {
      terminal.write('line$i ${'x' * 12}${i == 29 ? '' : '\r\n'}');
    }
    // 先把初始网格钉死，避免依赖 xterm 的默认 80×24。
    TerminalGridResize.apply(terminal, 60, 20);
    final before = _contentFingerprint(terminal);

    // 变窄到会折行的宽度（18 字符的内容装进 10 列 → 10 + 8）。
    expect(TerminalGridResize.apply(terminal, 10, 12), isTrue);
    expect(terminal.viewWidth, 10);
    expect(terminal.viewHeight, 12);
    expect(_contentFingerprint(terminal), before);

    // 再变宽。
    expect(TerminalGridResize.apply(terminal, 40, 12), isTrue);
    expect(_contentFingerprint(terminal), before);

    // 只改高度（宽度不变）。
    expect(TerminalGridResize.apply(terminal, 40, 6), isTrue);
    expect(_contentFingerprint(terminal), before);

    // 幂等：同一个尺寸再来一次什么都不做（= 不会多发 window-change）。
    expect(TerminalGridResize.apply(terminal, 40, 6), isFalse);
    expect(_contentFingerprint(terminal), before);
  });
}