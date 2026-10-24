import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/terminal_metrics.dart';
import 'package:xterm/xterm.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('单元格尺寸量出来是正数（与 xterm 的 calcCharSize 同一算法）', () {
    final cell = terminalCellSize(const TerminalStyle(), TextScaler.noScaling);
    // ignore: avoid_print
    print('默认字体单元格: ${cell.width.toStringAsFixed(2)} × ${cell.height.toStringAsFixed(2)}px');
    expect(cell.width, greaterThan(0));
    expect(cell.height, greaterThan(0));
  });

  test('网格适配后的视口高度一定是行高的整数倍', () {
    const cell = Size(7.3, 17.1);
    for (final height in <double>[300, 301.7, 1080, 1080.4, 2376, 640.9]) {
      final fit = fitTerminalGrid(
        available: Size(1080, height),
        cell: cell,
        margin: 4,
      );
      final viewport = fit.height - 4 * 2;
      final ratio = viewport / cell.height;
      expect(
        (ratio - ratio.roundToDouble()).abs(),
        lessThan(1e-6),
        reason: '高度 $height → 视口 $viewport 不是行高 ${cell.height} 的整数倍',
      );
      expect(fit.height, lessThanOrEqualTo(height));
      expect(height - fit.height, lessThan(cell.height));
    }
  });

  test('宽度同理：余量留在右侧，不会出现半列', () {
    const cell = Size(7.3, 17.1);
    final fit = fitTerminalGrid(
      available: const Size(1080, 640),
      cell: cell,
      margin: 4,
    );
    final viewport = fit.width - 4 * 2;
    final ratio = viewport / cell.width;
    expect((ratio - ratio.roundToDouble()).abs(), lessThan(1e-6));
    expect(fit.columns, (viewport / cell.width).round());
  });

  test('区域小到放不下一格时也不返回 0 行 0 列', () {
    final fit = fitTerminalGrid(
      available: const Size(10, 10),
      cell: const Size(7.3, 17.1),
      margin: 4,
    );
    expect(fit.columns, greaterThanOrEqualTo(1));
    expect(fit.rows, greaterThanOrEqualTo(1));
  });
}
