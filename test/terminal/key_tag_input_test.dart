import 'package:flutter_test/flutter_test.dart';
import 'package:juice_ssh_flutter/terminal/escape_characters.dart';
import 'package:juice_ssh_flutter/terminal/key_tag_input.dart';

/// 清单 1.6：新路径键位条的**每一个**功能键都必须翻成要发往 SSH 的字节串。
///
/// 这些断言锁的是「不再借旧 `Terminal` 翻译」之后的新表：
/// * 无修饰键的那一半必须与老路径 `handleKeyTag` 逐字节相同（否则键位条在
///   新路径下静默变语义）；
/// * Ctrl/Alt 那一半必须与 xterm 默认 keytab 的 `+AnyMod` 规则相同，Ctrl 才
///   真的「起作用」而不是只高亮。
void main() {
  String? bytes(int tag, {String type = 'xterm', bool ctrl = false, bool alt = false}) =>
      bytesForKeyTag(tag, terminalType: type, ctrl: ctrl, alt: alt);

  test('无修饰键：方向 / Home / End / PgUp / PgDn / Esc / Tab 与老路径逐字节相同', () {
    expect(bytes(KeyTag.dpadUp), '\x1b[A');
    expect(bytes(KeyTag.dpadDown), '\x1b[B');
    expect(bytes(KeyTag.dpadRight), '\x1b[C');
    expect(bytes(KeyTag.dpadLeft), '\x1b[D');
    expect(bytes(KeyTag.moveHome), '\x1b[H');
    expect(bytes(KeyTag.moveEnd), '\x1b[F');
    expect(bytes(KeyTag.pageUp), '\x1b[5~');
    expect(bytes(KeyTag.pageDown), '\x1b[6~');
    expect(bytes(KeyTag.escape), '\x1b');
    expect(bytes(KeyTag.tab), '\t');
  });

  test('无修饰键：三个可打印键面直接写字，不经过终端翻译', () {
    expect(bytes(KeyTag.pipe), '|');
    expect(bytes(KeyTag.minus), '-');
    expect(bytes(KeyTag.slash), '/');
  });

  test('Ctrl 组合：方向 / Home / End / PgUp / PgDn 带上 1;5 修饰位', () {
    expect(bytes(KeyTag.dpadUp, ctrl: true), '\x1b[1;5A');
    expect(bytes(KeyTag.dpadDown, ctrl: true), '\x1b[1;5B');
    expect(bytes(KeyTag.dpadRight, ctrl: true), '\x1b[1;5C');
    expect(bytes(KeyTag.dpadLeft, ctrl: true), '\x1b[1;5D');
    expect(bytes(KeyTag.moveHome, ctrl: true), '\x1b[1;5H');
    expect(bytes(KeyTag.moveEnd, ctrl: true), '\x1b[1;5F');
    expect(bytes(KeyTag.pageUp, ctrl: true), '\x1b[5;5~');
    expect(bytes(KeyTag.pageDown, ctrl: true), '\x1b[6;5~');
    // keytab 里 Tab/Esc 的规则不看修饰键：Ctrl+Tab 仍是 0x09。
    expect(bytes(KeyTag.tab, ctrl: true), '\t');
    expect(bytes(KeyTag.escape, ctrl: true), '\x1b');
  });

  test('Alt 与 Ctrl+Alt：修饰位 3 / 7', () {
    expect(bytes(KeyTag.dpadUp, alt: true), '\x1b[1;3A');
    expect(bytes(KeyTag.moveEnd, alt: true), '\x1b[1;3F');
    expect(bytes(KeyTag.pageDown, alt: true), '\x1b[6;3~');
    expect(bytes(KeyTag.dpadLeft, ctrl: true, alt: true), '\x1b[1;7D');
    expect(bytes(KeyTag.pageUp, ctrl: true, alt: true), '\x1b[5;7~');
  });

  test('功能键按 terminal:type 走老路径同一张表（Ctrl/Alt 不改变序列）', () {
    for (final type in <String>['xterm', 'linux', 'vt100']) {
      final escape = EscapeCharacters(type);
      for (var n = 1; n <= 12; n++) {
        final expected = escape.functionKey(n);
        final tag = KeyTag.functionKey(n);
        expect(bytes(tag, type: type), expected.isEmpty ? null : expected,
            reason: '$type F$n');
        expect(bytes(tag, type: type, ctrl: true), expected.isEmpty ? null : expected,
            reason: '$type Ctrl+F$n（老路径对功能键同样不套修饰）');
      }
    }
  });

  test('状态键 / 界面键不产生终端输入', () {
    for (final tag in <int>[
      KeyTag.ctrl,
      KeyTag.alt,
      KeyTag.fn,
      KeyTag.backToMain,
      KeyTag.toggleKeyboard,
    ]) {
      expect(bytes(tag), isNull, reason: 'tag=$tag');
    }
    expect(bytes(KeyTag.functionKey(1), type: 'vt100'), '\x1bOP');
    expect(bytes(KeyTag.functionKey(11), type: 'vt100'), isNull,
        reason: 'vt100 的 F11/F12 是空串：按下不发送任何内容');
  });

  test('每个真实键位 tag 都有明确落点（不漏键）', () {
    final real = <int>[
      KeyTag.pipe, KeyTag.minus, KeyTag.slash, KeyTag.tab, KeyTag.escape,
      KeyTag.dpadUp, KeyTag.dpadDown, KeyTag.dpadLeft, KeyTag.dpadRight,
      KeyTag.moveHome, KeyTag.moveEnd, KeyTag.pageUp, KeyTag.pageDown,
      for (var n = 1; n <= 12; n++) KeyTag.functionKey(n),
    ];
    for (final tag in real) {
      expect(bytes(tag), isNotNull, reason: 'tag=$tag 没有对应序列，键位条会空转');
    }
  });
}
