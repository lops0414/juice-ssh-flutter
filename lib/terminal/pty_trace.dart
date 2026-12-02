/// @brief 远端字节流的逐段可见化日志（只在 `--dart-define=PTY_TRACE=true` 时输出）。
///
/// 为什么需要它：`zsh` 的补全列表在 `Esc` 之后到底发了什么序列、`SIGWINCH`
/// 之后又重画了什么，只能看**原始字节**。渲染结果（截图）无法区分"没收到"
/// 与"收到了但画错位置"。
///
/// 输出格式：每个 ESC 写成 `\e`，其它控制字符写成 `\xNN`，`\r`/`\n` 保留可读，
/// 每段截断到 [maxChars] 个字符（尾部标 `…+N`）。
///
/// 抓日志：
/// ```
/// adb logcat -c && adb logcat -s flutter | grep PTYTRACE
/// ```
class PtyTrace {
  /// @brief 私有构造：只用静态成员。
  const PtyTrace._();

  /// @brief 是否启用（编译期常量，发版为 false）。
  static const bool enabled = bool.fromEnvironment('PTY_TRACE');

  /// @brief 单段最多打印多少字符（避免一屏 MOTD 刷满 logcat）。
  static const int maxChars = 600;

  /// @brief 累计入站字符数，用来在日志里对齐时序。
  static int _inChars = 0;

  /// @brief 打一行入站数据（远端 → 终端）。
  static void inbound(String text) {
    if (!enabled || text.isEmpty) return;
    _inChars += text.length;
    // ignore: avoid_print
    print('PTYTRACE <${text.length}ch @$_inChars> ${visible(text)}');
  }

  /// @brief 打一行出站数据（终端 → 远端）。
  static void outbound(String text) {
    if (!enabled || text.isEmpty) return;
    // ignore: avoid_print
    print('PTYTRACE >${text.length}ch< ${visible(text)}');
  }

  /// @brief 打一行尺寸变化。
  static void resize(String where, int cols, int rows) {
    if (!enabled) return;
    // ignore: avoid_print
    print('PTYTRACE RESIZE[$where] cols=$cols rows=$rows');
  }

  /// @brief 打一行任意标记（配合 buffer 状态对账）。
  static void mark(String message) {
    if (!enabled) return;
    // ignore: avoid_print
    print('PTYTRACE ## $message');
  }

  /// @brief 把控制字符转成可读形式。
  static String visible(String text) {
    final out = StringBuffer();
    final limit = text.length < maxChars ? text.length : maxChars;
    for (var i = 0; i < limit; i++) {
      final c = text.codeUnitAt(i);
      switch (c) {
        case 0x1b:
          out.write(r'\e');
        case 0x07:
          out.write(r'\a');
        case 0x08:
          out.write(r'\b');
        case 0x09:
          out.write(r'\t');
        case 0x0a:
          out.write(r'\n');
        case 0x0d:
          out.write(r'\r');
        default:
          if (c < 0x20 || c == 0x7f) {
            out.write('\\x${c.toRadixString(16).padLeft(2, '0')}');
          } else {
            out.writeCharCode(c);
          }
      }
    }
    if (text.length > limit) out.write('…+${text.length - limit}');
    return out.toString();
  }
}
