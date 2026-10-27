// 复现"竖屏 → 横屏 → 竖屏后 pwd 那两行消失"。
//
// 用用户截图里的真实几何：竖屏 ≈50 列 45 行，横屏 ≈120 列 20 行。
// 分别验证两种情况：
//   A. 只做 resize（不做任何裁行）
//   B. resize 之前按 _trimTrailingBlankLines 的做法把末尾空行 pop 掉
// 看哪一种会让 `pwd` / `/home/pi` 从缓冲区里消失。

import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

const _prompt = 'pi@opi:~\$ ';

const _banner = 'Welcome to Ubuntu 24.04.5 LTS (GNU/Linux 6.1.0-1027-rockchip aarch64)\r\n'
    '\r\n'
    ' * Documentation:  https://help.ubuntu.com\r\n'
    ' * Management:     https://landscape.canonical.com\r\n'
    ' * Support:        https://ubuntu.com/pro\r\n'
    '\r\n'
    'Expanded Security Maintenance for Applications is not enabled.\r\n'
    '\r\n'
    '0 updates can be applied immediately.\r\n'
    '\r\n'
    '39 additional security updates can be applied with ESM Apps.\r\n'
    'Learn more about enabling ESM Apps service at https://ubuntu.com/esm\r\n'
    '\r\n'
    "New release '26.04.1 LTS' available.\r\n"
    "Run 'do-release-upgrade' to upgrade to it.\r\n"
    '\r\n'
    'Last login: Tue Oct 27 21:51:12 2026 from 192.168.3.55\r\n';

Terminal _build({required int cols, required int rows}) {
  final t = Terminal(maxLines: 1000, platform: TerminalTargetPlatform.android);
  t.resize(cols, rows);
  t.write(_banner);
  t.write('${_prompt}pwd\r\n');
  t.write('/home/pi\r\n');
  t.write(_prompt);
  return t;
}

void _trimTrailingBlankLines(Terminal t) {
  final buffer = t.buffer;
  final viewHeight = t.viewHeight;
  if (viewHeight <= 0 || buffer.lines.length <= viewHeight) return;
  var removable = 0;
  for (var y = buffer.lines.length - 1; y >= viewHeight; y--) {
    if (buffer.lines[y].getText().trim().isNotEmpty) break;
    removable++;
  }
  for (var i = 0; i < removable; i++) {
    buffer.lines.pop();
  }
}

void main() {
  test('A. 只 resize（不裁行）：旋转回来后 pwd 与输出仍在', () {
    final t = _build(cols: 50, rows: 45);
    expect(t.buffer.getText(), contains('/home/pi'));

    t.resize(120, 20); // 横屏
    t.resize(50, 45); // 回竖屏

    final text = t.buffer.getText();
    expect(text, contains('pwd'), reason: '转回竖屏后 pwd 命令消失');
    expect(text, contains('/home/pi'), reason: '转回竖屏后输出消失');
  });

  test('B. resize 前裁掉末尾空行：旋转回来后 pwd 与输出仍在', () {
    final t = _build(cols: 50, rows: 45);
    _trimTrailingBlankLines(t);
    expect(t.buffer.getText(), contains('/home/pi'));

    t.resize(120, 20);
    t.resize(50, 45);

    final text = t.buffer.getText();
    expect(text, contains('pwd'), reason: '裁行后转回竖屏，pwd 命令消失');
    expect(text, contains('/home/pi'), reason: '裁行后转回竖屏，输出消失');
  });
}