// 复现「zsh 补全列表 → Esc → 收键盘」后终端内容消失。
//
// 现场（record2.mp4 帧 163-176）：51 列竖屏，键盘弹起时 viewHeight≈24，
// 缓冲区里已经有 60+ 行（MOTD + 候选列表）。收键盘后 viewHeight 涨到 ≈40，
// 画面只剩 MOTD 前 6 行，后面全空 —— 内容真的从缓冲区里没了。
//
// 这里只验证**本地 reflow 重建**这一段（不涉及远端 zsh 发了什么），
// 用与真机一致的几何与真实 MOTD 语料。

import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/terminal_reflow.dart';

/// 真机 Ubuntu 24.04 MOTD（51 列下会折行）。
const _motd = 'Welcome to Ubuntu 24.04.5 LTS (GNU/Linux 6.1.0-1027-rockchip aarch64)\r\n'
    '\r\n'
    ' * Documentation:  https://help.ubuntu.com\r\n'
    ' * Management:     https://landscape.canonical.com\r\n'
    ' * Support:        https://ubuntu.com/pro\r\n'
    '\r\n'
    'Expanded Security Maintenance for Applications is not enabled.\r\n'
    '\r\n'
    '50 updates can be applied immediately.\r\n'
    'To see these additional updates run: apt list --upgradable\r\n'
    '\r\n'
    '41 additional security updates can be applied with ESM Apps.\r\n'
    'Learn more about enabling ESM Apps service at https://ubuntu.com/esm\r\n'
    '\r\n'
    "New release '26.04.1 LTS' available.\r\n"
    "Run 'do-release-upgrade' to upgrade to it.\r\n"
    '\r\n'
    'Last login: Wed Dec  2 15:28:19 2026 from 192.168.3.12\r\n';

const _prompt = 'pi@pi15:28:39 ~ > ';

/// zsh 补全列表的典型输出：先换行、列出候选（多行、可能挤满屏幕）、
/// 然后把提示符和输入行重画在候选列表上方。
const _completionList = '\r\n'
    'bible            installfonts     gpic             cd-fix-profile\r\n'
    'gjs              valgrind-listener   glxinfo        valgrind\r\n'
    'installfonts     gldemo           gnome-system-monitor  vcstime\r\n'
    'valgrind         gpic             gjs              vcstime\r\n'
    'gldemo           bible            gpic             pstree\r\n'
    'gjs              gldemo           valgrind         installfonts\r\n';

void main() {
  test('收键盘（24→40 行）后内容不丢', () {
    final t = ReflowingTerminal(maxLines: 10000);
    t.resize(51, 24);
    t.write(_motd);
    t.write('${_prompt}ls\r');
    t.write(_completionList);
    t.write('${_prompt}ls');

    final before = t.buffer.getText();
    expect(before, contains('Last login'));
    expect(before, contains('bible'));

    // 收键盘：高度变大，列数不变。
    t.resize(51, 40);

    final after = t.buffer.getText();
    final lines = t.buffer.lines.length;
    // ignore: avoid_print
    print('--- after resize: viewHeight=${t.viewHeight} lines=$lines ---');
    // ignore: avoid_print
    print(after.split('\n').asMap().entries.map((e) => '${e.key}: ${e.value}').join('\n'));

    expect(after, contains('Last login'), reason: 'MOTD 尾部（Last login）不能消失');
    expect(after, contains('bible'), reason: '候选列表不能消失');
  });

  test('反复弹收键盘 5 次，内容逐轮不丢', () {
    final t = ReflowingTerminal(maxLines: 10000);
    t.resize(51, 24);
    t.write(_motd);
    t.write('${_prompt}ls\r');
    t.write(_completionList);
    t.write('${_prompt}ls');

    final baseline = t.buffer.getText();
    for (var round = 0; round < 5; round++) {
      t.resize(51, 40); // 收键盘
      t.resize(51, 24); // 弹键盘
    }
    final after = t.buffer.getText();
    // ignore: avoid_print
    print('--- round5: viewHeight=${t.viewHeight} lines=${t.buffer.lines.length} ---');
    // ignore: avoid_print
    print(after.split('\n').asMap().entries.map((e) => '${e.key}: ${e.value}').join('\n'));

    expect(after.contains('Last login'), isTrue, reason: '第 5 轮后 MOTD 尾部仍在');
    expect(after.contains('bible'), isTrue, reason: '第 5 轮后候选列表仍在');
    expect(after.length, greaterThanOrEqualTo(baseline.length - 40));
  });

  test('键盘收起动画逐帧 resize（24→40，每帧 +1），内容不丢', () {
    final t = ReflowingTerminal(maxLines: 10000);
    t.resize(51, 24);
    t.write(_motd);
    t.write('${_prompt}ls\r');
    t.write(_completionList);
    t.write('${_prompt}ls');

    for (var rows = 25; rows <= 40; rows++) {
      t.resize(51, rows);
      _trimTrailingBlankLines(t);
    }
    final after = t.buffer.getText();
    // ignore: avoid_print
    print('--- anim: viewHeight=${t.viewHeight} lines=${t.buffer.lines.length} ---');
    // ignore: avoid_print
    print(after.split('\n').asMap().entries.map((e) => '${e.key}: ${e.value}').join('\n'));
    expect(after, contains('Last login'), reason: '逐帧放大后 MOTD 尾部不能消失');
    expect(after, contains('bible'), reason: '逐帧放大后候选列表不能消失');
    expect(after, contains('Welcome to Ubuntu'), reason: '逐帧放大后标题行不能消失');
  });
}

/// 与 `terminal_page._trimTrailingBlankLines` 同一口径（只裁末尾空行）。
///
/// 与页面层一致：只有**宽度变化（转屏）**后的那次布局才允许裁。纯高度变化
/// 或远端输出撑出来的尾部空行不裁（否则视口起点前移，远端按旧行号擦错）。
void _trimTrailingBlankLines(ReflowingTerminal t) {
  // 许可先消费（与页面层一致，防止过期许可在菜单撑高缓冲时突然生效）。
  final allowTrim = t.takeWidthResizePermit();
  final buffer = t.buffer;
  final viewHeight = t.viewHeight;
  if (t.lastBottomPad > 0) return;
  if (viewHeight <= 0 || buffer.lines.length <= viewHeight) return;
  var removable = 0;
  for (var y = buffer.lines.length - 1; y >= viewHeight; y--) {
    if (buffer.lines[y].getText().trim().isNotEmpty) break;
    removable++;
  }
  if (!allowTrim) return;
  for (var i = 0; i < removable; i++) {
    buffer.lines.pop();
  }
}
