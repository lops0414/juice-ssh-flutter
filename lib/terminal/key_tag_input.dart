import 'escape_characters.dart';

/// @brief 键位条 tag → 新引擎路径要发往 SSH 的字节串（清单 1.6）。
///
/// 老路径把 tag 交给 xterm 的 `Terminal.keyInput` / `textInput`，由 xterm 的默认
/// keytab（`xterm/src/core/input/keytab/keytab_default.dart`）翻译成序列。新路径的
/// 远端输出只进引擎 isolate，旧 `Terminal` 内部的应用光标键（DECCKM）/备用屏状态
/// 永远是陈旧的，继续借它翻译就会拿到过期的序列 —— 而且键位条上的 Ctrl 只会改旧
/// `Terminal` 的 `_ctrlArmed`，新路径从 IME 接收器发出去的字符根本不经过它，
/// 于是「Ctrl 点下去没反应」。所以新路径在页面里显式翻表，再走 `_sendInput`。
///
/// 表的口径：
/// * 无修饰键时与老路径 `TerminalSessionController.handleKeyTag` **逐字节相同**
///   （方向键 `ESC[A`…、Tab `0x09`、Esc `0x1b`、PgUp/PgDn、Home/End，功能键仍按
///   `terminal:type` 走 [EscapeCharacters]）；
/// * 带 Ctrl/Alt 时与 xterm 默认 keytab 的 `+AnyMod` 规则相同：修饰位
///   `m = 1(Shift) + 2(Alt) + 4(Ctrl)`，方向 / Home / End 是 `ESC[1;mA` 之类，
///   PgUp/PgDn 是 `ESC[5;m~`。键位条没有 Shift，m 只可能是 3（Alt）、5（Ctrl）、
///   7（两者）。
///
/// 返回 `null` 表示这个 tag 本身不产生终端输入：Ctrl / Alt 是状态键（由页面翻
/// 开关并发 ESC 前缀），Fn / backToMain / toggleKeyboard 由界面层处理。
String? bytesForKeyTag(
  int tag, {
  String terminalType = 'linux',
  bool ctrl = false,
  bool alt = false,
}) {
  // 可打印的键面：老路径 `handleKeyTag` 对它们不看修饰键，这里保持一致。
  switch (tag) {
    case KeyTag.pipe:
      return '|';
    case KeyTag.minus:
      return '-';
    case KeyTag.slash:
      return '/';
    // `key Tab -Shift : "\t"`：keytab 里 Tab 不看 Ctrl/Alt，一律 0x09。
    case KeyTag.tab:
      return '\t';
    // `key Escape : "\E"`：同样不看修饰键。
    case KeyTag.escape:
      return '\x1b';
  }

  // 功能键：老路径同样**不**套修饰（`handleKeyTag` 直接发按终端类型的序列）。
  final functionNumber = KeyTag.functionKeyNumber(tag);
  if (functionNumber > 0) {
    final sequence = EscapeCharacters(terminalType).functionKey(functionNumber);
    return sequence.isEmpty ? null : sequence;
  }

  if (!ctrl && !alt) {
    switch (tag) {
      case KeyTag.dpadUp:
        return '\x1b[A';
      case KeyTag.dpadDown:
        return '\x1b[B';
      case KeyTag.dpadRight:
        return '\x1b[C';
      case KeyTag.dpadLeft:
        return '\x1b[D';
      case KeyTag.moveHome:
        return '\x1b[H';
      case KeyTag.moveEnd:
        return '\x1b[F';
      case KeyTag.pageUp:
        return '\x1b[5~';
      case KeyTag.pageDown:
        return '\x1b[6~';
      default:
        return null;
    }
  }

  final modifier = 1 + (alt ? 2 : 0) + (ctrl ? 4 : 0);
  switch (tag) {
    case KeyTag.dpadUp:
      return '\x1b[1;${modifier}A';
    case KeyTag.dpadDown:
      return '\x1b[1;${modifier}B';
    case KeyTag.dpadRight:
      return '\x1b[1;${modifier}C';
    case KeyTag.dpadLeft:
      return '\x1b[1;${modifier}D';
    case KeyTag.moveHome:
      return '\x1b[1;${modifier}H';
    case KeyTag.moveEnd:
      return '\x1b[1;${modifier}F';
    case KeyTag.pageUp:
      return '\x1b[5;$modifier~';
    case KeyTag.pageDown:
      return '\x1b[6;$modifier~';
    default:
      return null;
  }
}

