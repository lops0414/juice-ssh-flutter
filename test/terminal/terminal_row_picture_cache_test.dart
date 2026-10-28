import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/engine/terminal_row_picture_cache.dart';

/// 逐行绘制缓存的回归护栏。
///
/// 依据是 `.research/diag2.log` 分段后的数字：`paint us` 最长 25049µs、
/// `heavy` 占 58%（第 2 段 87%），而 `hb` 同段内最大间隔只有 117.7ms ——
/// 说明慢在"每帧把整屏重排一遍"，不是 UI 线程被堵、也不是 `recv` 到了没 `paint`。
/// 缓存要保证：一帧只重录**真变了的那些行**，其余行原样复用。
void main() {
  /// @brief 造一行 24 行的屏幕：同一批 String 实例，模拟 `applyPatch` 的
  /// 「只替换脏行、未变的行沿用同一个对象」。
  List<String> makeRows() =>
      List<String>.generate(24, (int i) => 'row-$i');

  testWidgets('首帧全量录、之后只重录变过的行', (tester) async {
    final TerminalRowPictureCache cache =
        TerminalRowPictureCache.of(Object());
    final List<String> rows = makeRows();
    var painted = 0;

    void paintRow(Canvas canvas) {
      painted++;
      canvas.drawRect(
        const Rect.fromLTWH(0, 0, 8, 16),
        Paint()..color = const Color(0xFF00FF00),
      );
    }

    void paintFrame(int signature) {
      for (var y = 0; y < rows.length; y++) {
        cache.obtain(
          y: y,
          text: rows[y],
          cells: null,
          selectionStart: -1,
          selectionEnd: -1,
          signature: signature,
          paint: paintRow,
        );
      }
    }

    paintFrame(1);
    expect(painted, 24, reason: '第一帧没有缓存，24 行必须全录');
    expect(cache.regenerated, 24);
    expect(cache.reused, 0);
    expect(cache.cachedRows, 24);

    // 模拟一次刷屏补丁：24 行里只有第 5 行变了（其余仍是同一个 String 实例）。
    rows[5] = 'changed';
    paintFrame(1);
    expect(painted, 25, reason: '第二帧只该重录脏的那 1 行（24 行里 1 行）');
    expect(cache.regenerated, 25);
    expect(cache.reused, 23, reason: '其余 23 行直接复用录好的 Picture');

    // 再画一帧、内容没变：一行都不该重录。
    paintFrame(1);
    expect(painted, 25, reason: '内容没变时整帧零重录');
    expect(cache.reused, 23 + 24);

    cache.clear();
    expect(cache.cachedRows, 0);
  });

  testWidgets('几何/样式变了（signature 变）整片作废', (tester) async {
    final TerminalRowPictureCache cache =
        TerminalRowPictureCache.of(Object());
    final List<String> rows = makeRows();
    var painted = 0;

    void paintRow(Canvas canvas) {
      painted++;
      canvas.drawRect(const Rect.fromLTWH(0, 0, 8, 16), Paint());
    }

    void paintFrame(int signature) {
      for (var y = 0; y < rows.length; y++) {
        cache.obtain(
          y: y,
          text: rows[y],
          cells: null,
          selectionStart: -1,
          selectionEnd: -1,
          signature: signature,
          paint: paintRow,
        );
      }
    }

    paintFrame(1);
    expect(painted, 24);

    paintFrame(2); // 例如旋转 / 改字号之后的格子尺寸变了
    expect(painted, 48, reason: '样式变了必须重录，不能拿旧格子尺寸的画面糊上去');

    cache.clear();
  });

  testWidgets('选区变了也要重录那一行（高亮是叠在行上的层）', (tester) async {
    final TerminalRowPictureCache cache =
        TerminalRowPictureCache.of(Object());
    var painted = 0;

    void paintRow(Canvas canvas) {
      painted++;
      canvas.drawRect(const Rect.fromLTWH(0, 0, 8, 16), Paint());
    }

    const String row = 'selectable';
    cache.obtain(
      y: 0,
      text: row,
      cells: null,
      selectionStart: -1,
      selectionEnd: -1,
      signature: 1,
      paint: paintRow,
    );
    expect(painted, 1);

    cache.obtain(
      y: 0,
      text: row,
      cells: null,
      selectionStart: 2,
      selectionEnd: 6,
      signature: 1,
      paint: paintRow,
    );
    expect(painted, 2, reason: '选区区间变成 2..6 之后这一行必须重录');

    cache.obtain(
      y: 0,
      text: row,
      cells: null,
      selectionStart: 2,
      selectionEnd: 6,
      signature: 1,
      paint: paintRow,
    );
    expect(painted, 2, reason: '同一选区再画一次要命中缓存');

    cache.clear();
  });
}
