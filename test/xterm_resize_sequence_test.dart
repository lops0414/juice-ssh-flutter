// 用真机日志里的**真实 resize 序列**复现"pwd 那几行被吞"。
//
// 2026-10-27 22:02 的 resize_diag.log 显示：转回竖屏前后，缓冲区经历了
// 51x53 → 51x48 → 51x46 → 51x40 → 51x37 → ... → 106x17 → 51x48 → 51x46 →
// 51x43 → 51x40 → ... 这一**串** resize（旋转动画期间高度一直在变），
// 每一次都会走 _trimTrailingBlankLines。单次干净的 resize 不丢字（另一个
// 测试已证明），所以怀疑是"连续多次 resize + 每次 pop 末尾空行"累积造成的。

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
    'Last login: Tue Oct 27 21:58:59 2026 from 192.168.3.55\r\n';

/// 真机日志里的尺寸序列（横屏 106x17，竖屏从 51x53 一路缩到 51x24）。
const _sequence = <List<int>>[
  [51, 53],
  [51, 48],
  [51, 46],
  [51, 40],
  [51, 37],
  [51, 35],
  [51, 33],
  [51, 31],
  [51, 30],
  [51, 29],
  [51, 28],
  [51, 27],
  [51, 26],
  [51, 25],
  [51, 24],
  [106, 17],
  [51, 48],
  [51, 46],
  [51, 43],
  [51, 40],
  [51, 37],
  [51, 35],
  [51, 33],
  [51, 32],
  [51, 30],
  [51, 29],
  [51, 28],
  [51, 27],
  [51, 26],
  [51, 25],
  [51, 24],
];

void _trim(Terminal t) {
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

Terminal _build() {
  final t = Terminal(maxLines: 1000, platform: TerminalTargetPlatform.android);
  t.resize(51, 53);
  t.write(_banner);
  t.write('${_prompt}pwd\r\n');
  t.write('/home/pi\r\n');
  t.write(_prompt);
  return t;
}

void main() {
  test('真实 resize 序列 + 每次裁空行：pwd 与输出仍在', () {
    final t = _build();
    expect(t.buffer.getText(), contains('/home/pi'));

    for (final step in _sequence) {
      t.resize(step[0], step[1]);
      _trim(t);
    }

    final text = t.buffer.getText();
    expect(text, contains('pwd'), reason: '连续 resize + 裁行后 pwd 命令消失');
    expect(text, contains('/home/pi'), reason: '连续 resize + 裁行后输出消失');
  });

  test('真实 resize 序列但不裁空行：pwd 与输出仍在', () {
    final t = _build();
    expect(t.buffer.getText(), contains('/home/pi'));

    for (final step in _sequence) {
      t.resize(step[0], step[1]);
    }

    final text = t.buffer.getText();
    expect(text, contains('pwd'), reason: '连续 resize（不裁行）后 pwd 命令消失');
    expect(text, contains('/home/pi'), reason: '连续 resize（不裁行）后输出消失');
  });
}
