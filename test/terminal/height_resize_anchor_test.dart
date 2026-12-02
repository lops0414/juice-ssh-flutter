// 高度变化必须"贴底"：变高后内容贴顶、顶部露出更多历史、空白只在末尾。
//
// 现场（record2.mp4）：按 Esc 取消 zsh 候选、再收起输入法后，MOTD 从
// 「50 updates can be applied immediately.」这里被截断 —— 下面 13 行
// （「To see these...」「41 additional...」「New release...」「Last login...」）
// 全没了，提示符落到了被擦掉的位置。
//
// 正确语义（原版 `UnicodeTranscript.resize` 的标答）：屏幕 = 缓冲区最后
// `viewHeight` 行。窗口变高 N 行时 `mScreenFirstRow -= N`、
// `mActiveTranscriptRows += N`（下限 0）—— 视觉上就是内容整体下移 N 行、
// 顶部露出 N 行历史、底部多出 N 行空白。验收口径：内容顶部对齐、第一行贴顶、
// 空白只在末尾（`docs/STATE.md`）。
//
// 曾经实现过相反的"视觉锚点"（补空行把视口起点钉死、屏幕内容一行不挪）：
// 收键盘后内容停在滚动位置，用户必须手动往上滑才能看到 MOTD 前半 ——
// 用户明确否决："应该自己落回原始位置，必须和原版标答效果一致"。
// 所以这里的断言全部按**贴底**写。

import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/terminal_reflow.dart';

/// 30 行内容（真机 MOTD 去掉折行后的行数级），最后一行是提示符。
String _content(int lines) {
  final b = StringBuffer();
  for (var i = 0; i < lines - 1; i++) {
    b.write('line-$i\r\n');
  }
  b.write('~ > ');
  return b.toString();
}

void main() {
  test('屏幕变高（17→30）：贴底，顶部露出全部历史', () {
    final t = ReflowingTerminal(maxLines: 10000);
    t.resize(51, 17);
    t.write(_content(30));

    final beforeTop = t.buffer.scrollBack;
    final beforeLines = t.buffer.lines.length;
    // 前置条件：屏幕装不下 30 行，必须有 13 行留在回滚里。
    expect(beforeLines, 30);
    expect(beforeTop, 13, reason: '30 行内容 / 17 行屏幕 → 回滚 13 行');

    t.resize(51, 30);

    expect(t.buffer.viewHeight, 30);
    expect(
      t.buffer.scrollBack,
      0,
      reason: '变高后贴底：30 行内容 / 30 行屏 → 全部可见，顶部露出历史',
    );
    // 内容一个字符都不能少。
    final text = t.buffer.getText();
    for (var i = 0; i < 29; i++) {
      expect(text, contains('line-$i'), reason: '第 $i 行不能消失');
    }
  });

  test('屏幕变矮（30→17）仍贴底，内容不丢', () {
    final t = ReflowingTerminal(maxLines: 10000);
    t.resize(51, 30);
    t.write(_content(30));
    expect(t.buffer.scrollBack, 0);

    t.resize(51, 17);
    // 变矮：真终端从顶部切行 → 屏幕上仍是最后 17 行，回滚 13 行。
    expect(t.buffer.viewHeight, 17);
    expect(t.buffer.scrollBack, 13);
    final text = t.buffer.getText();
    expect(text, contains('line-0'));
    expect(text, contains('~ >'));
  });

  test('内容不足一屏时变高：内容仍在顶部，空行补在底部', () {
    final t = ReflowingTerminal(maxLines: 10000);
    t.resize(51, 17);
    t.write('a\r\nb\r\n~ > ');

    t.resize(51, 30);
    expect(t.buffer.scrollBack, 0);
    final rows = <String>[
      for (var i = 0; i < t.buffer.lines.length; i++)
        t.buffer.lines[i].getText().trimRight(),
    ];
    expect(rows[0], 'a');
    expect(rows[1], 'b');
    expect(rows[2], '~ >');
    expect(rows[3], isEmpty);
  });

  // 43 行内容 / 31 行屏 → 回滚 12 行；变高到 50 行后 43 行全部落在屏幕内，
  // 视口起点必须是 0（内容贴顶），而不是被钉在 12。
  test('43 行内容变高到 50 行屏：视口回到 0，内容全可见', () {
    final t = ReflowingTerminal(maxLines: 10000);
    t.resize(51, 31);
    t.write(_content(43));
    expect(t.buffer.scrollBack, 12, reason: '43 行内容 / 31 行屏 → 回滚 12 行');

    t.resize(51, 50);
    expect(t.buffer.viewHeight, 50);
    expect(t.buffer.scrollBack, 0, reason: '贴底后 43 行全在屏幕内');
    expect(t.buffer.lines.length, 50, reason: '补满一屏，空白只在末尾');
    final text = t.buffer.getText();
    expect(text, contains('line-0'), reason: '顶部历史不能丢');
    expect(text, contains('~ >'));
  });

  // 真机复现（2026-12-02 20:20，versionCode 2007）：Tab 弹补全菜单 → Esc 取消 →
  // 立刻收键盘，MOTD 只剩前 10 行。日志：`trimmed=12` 紧跟 `scrollBack 12 → 0`。
  // 病因是"远端输出撑出来的尾部空行"被裁了 —— 裁剪让视口起点前移，zsh 随后的
  // `ESC[J` 按旧行号擦在真实内容上。裁剪只允许发生在**宽度变化（转屏）**之后。
  test('纯高度变化 / 远端输出：不发裁剪许可，尾部空行不动', () {
    final t = ReflowingTerminal(maxLines: 10000);
    t.resize(51, 20);
    t.takeWidthResizePermit(); // 清掉首次 resize（80→51）那次宽度许可
    t.write(_content(30));
    expect(t.buffer.scrollBack, 10, reason: '30 行内容 / 20 行屏 → 回滚 10 行');

    _trim(t);
    expect(t.buffer.scrollBack, 10, reason: '没有转屏许可，裁剪必须让路');
    expect(t.buffer.lines.length, 30);

    // 纯高度变化（收键盘）同样不发许可。
    t.resize(51, 31);
    expect(t.takeWidthResizePermit(), isFalse, reason: '纯高度变化不允许裁剪');

    // 转屏（列数变化）才发，而且只发一次。
    t.resize(40, 31);
    expect(t.takeWidthResizePermit(), isTrue);
    expect(t.takeWidthResizePermit(), isFalse, reason: '一次 resize 只发一次许可');
  });
}

/// 与 `terminal_page._trimTrailingBlankLines` 同一口径。
void _trim(ReflowingTerminal t) {
  // 与页面层一致：许可必须在任何提前返回之前消费，否则连接时的宽度许可会一直
  // 留到菜单把缓冲撑高时才生效（真机 2009 的错位就是这么来的）。
  final allowTrim = t.takeWidthResizePermit();
  if (t.lastBottomPad > 0) return;
  final buffer = t.buffer;
  final viewHeight = t.viewHeight;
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
