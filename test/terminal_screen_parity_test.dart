import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

/// 离屏截图可行性探针：把 xterm 的 TerminalView 渲染成图片，
/// 断言结果不是单一颜色（即真的画出了内容）。
void main() {
  testWidgets('TerminalView 能被渲染成图片', (tester) async {
    final terminal = Terminal(maxLines: 1000);
    terminal.write('hello\r\n\x1b[31mred\x1b[0m\r\n');
    final key = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 400,
              height: 200,
              child: RepaintBoundary(key: key, child: TerminalView(terminal)),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final boundary =
        key.currentContext!.findRenderObject() as RenderRepaintBoundary;
    ui.Image? image;
    ByteData? bytes;
    await tester.runAsync(() async {
      image = await boundary.toImage();
      bytes = await image!.toByteData(format: ui.ImageByteFormat.rawRgba);
    });
    expect(bytes, isNotNull);

    final data = bytes!.buffer.asUint8List();
    final colors = <int>{};
    for (var i = 0; i + 3 < data.length; i += 4 * 97) {
      colors.add(data[i] << 16 | data[i + 1] << 8 | data[i + 2]);
    }
    expect(
      colors.length,
      greaterThan(1),
      reason: '渲染结果为单一颜色，说明截图没成功',
    );

    image?.dispose();
  });
}