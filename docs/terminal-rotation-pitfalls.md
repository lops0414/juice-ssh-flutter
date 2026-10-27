# 终端旋转丢内容：根因、修复与踩坑记录

> 这份文档的唯一目的：**这类坑不要再踩第二次**。
> 凡是写"禁止 / 必须"的地方，都是已经付过代价的结论，不是建议。

---

## 0. 一句话结论

xterm.dart 默认在宽度变化时**重排整个缓冲区**（reflow：合并被换行的行、再按新宽度重新折行），
而原版 JuiceSSH 用的 Android Terminal Emulator `emulatorview` 在 `TerminalEmulator.setScreenSize()`
里**从不重排**。旋转时本地网格与远端 shell 的重绘对不齐，历史行就被覆盖。

修复只有一行：`Terminal(... reflowEnabled: false ...)`。

---

## 1. 症状

竖屏输入 `pwd`（屏幕上有 `> pwd` 和 `/home/pi`）→ 转横屏（内容完整）→ 转回竖屏，
**`pwd` 和 `/home/pi` 两行消失**，提示符 `~ >` 紧贴到上一条输出后面。

关键鉴别：按 `PgUp` 往回翻**也找不到** —— 所以不是"视口偏移"，是内容真的被覆盖/删除。
（如果是偏移，往上翻能翻到；这个判别以后先做，能省掉一半排查时间。）

---

## 2. 根因

### 2.1 原版怎么做的

* `TerminalEmulatorActivity` 的 `android:configChanges` 包含
  `orientation|screenLayout|screenSize|smallestScreenSize|keyboardHidden` 等
  —— **旋转时 Activity 不重建**，终端状态原地保留。
* `TerminalEmulator.setScreenSize(cols, rows)`（emulatorview）：只把每行按新宽度**裁掉/补齐**，
  **不重新折行、不合并行**。历史行原样留在缓冲区里。
* 之后给 PTY 发一次 `window-change`，远端 shell 按新尺寸重绘提示符。

### 2.2 我们错在哪

xterm 4.0.0 `lib/src/core/buffer/buffer.dart:465`：

```dart
if (newWidth != oldWidth) {
  if (terminal.reflowEnabled && !isAltBuffer) {
    final reflowResult = reflow(lines, oldWidth, newWidth);   // ← 默认走这里
    ...
  } else {
    lines.forEach((item) => item.resize(newWidth));           // ← 原版行为
  }
}
```

`reflowEnabled` 默认 `true`，于是每次旋转都把整个缓冲区重新折行一遍；同时远端 bash 收到
`SIGWINCH` 也按新尺寸重绘。两边都在"重排"，一旦对不齐，历史行就被盖掉。

### 2.3 真机证据（build 3068，`RESIZE_DIAG=true`）

诊断日志记录 `pwd` / `/home/pi` 在缓冲区里的**行号**：

```
旋转前： 51x24  lines=24  pwdIdx=17  homeIdx=18
连转 3 次：51x48  lines=48  pwdIdx=-1  homeIdx=-1     ← 行没了
```

行号从 17/18 变成 -1，证明是内容被删除/覆盖，不是显示问题。

---

## 3. 修复

`lib/terminal/terminal_session.dart` 的 `Terminal` 构造：

```dart
late final Terminal terminal = Terminal(
  maxLines: scrollbackLines,
  reflowEnabled: false,   // ← 与原版 emulatorview 一致：只裁/补每行，绝不重排
  ...
);
```

行为变化（与原版一致）：

* 旋转**不再重新折行**，历史行永不因旋转丢失；
* 屏幕变窄时超宽的行在右边被裁掉显示，转回宽屏后仍按行内容显示；
* 光标位置、滚动贴底行为不变（`_clampTerminalScroll` 仍然只负责贴底）。

验证：`flutter analyze` 干净、`flutter test` 61 项全过、用户真机确认"证实修复"。

---

## 4. 被证伪的假设（不要重走这些路）

| 假设 | 做法 | 结果 | 为什么错 |
|---|---|---|---|
| 视口偏移 | `terminalScrollOffsetForCursor()` 按光标行算偏移 | ❌ 引入"进终端不滚动到最后一行"的新回归 | 内容是**真的丢了**，调滚动位置治不了，还把贴底行为弄坏 |
| 裁掉末尾空行是元凶 | 停用 `_trimTrailingBlankLines` | ❌ 旋转后整页空白（连工具栏都不画） | 与裁剪无关；反而让缓冲区行数与 xterm 期望不符 |
| 丢的是这一帧的重绘 | 旋转后强制 `setState`（含 250/900ms 延迟重建） | ❌ 无效 | 不是掉帧，是数据被覆盖 |
| PTY 收到了 1 行的退化尺寸 | 尺寸防抖 + 拦截 `cols<20 / rows<5` | ❌ 连转 3 次后仍 `pwdIdx=-1` | 方向对但不够：远端重绘不是唯一写入源，本地 reflow 才是主因 |
| 远端重绘是唯一元凶 | 由页面在布局结束后 `syncPtySize()` | ❌ 未验证/未解决 | 同上：只改发送时机，没有改本地重排 |

**教训：在纯逻辑层复现不出来（我的 `test/xterm_resize_sequence_test.dart` 用真机几何
51x53→…→106x17→… 全绿）就不要急着改真机行为** —— 那个测试全绿本身就是一个信号：
真正的问题在"谁在重排"，而不在"什么时候发送尺寸"。

---

## 5. 排查方法论（必须遵守）

### 5.1 先做纯逻辑复现，再做真机

- 用例位置：`test/xterm_resize_sequence_test.dart`、`test/xterm_rotate_refow_test.dart`。
- 用**真机日志里的真实几何**（51 列 / 106 列、行数序列）构造用例，不要自己编一个 80x24。
- 纯逻辑全绿而真机失败时，结论应该是"差异在两者之间（谁重排 / 谁重绘）"，
  而不是"再调一次时机"。

### 5.2 真机诊断：写文件，**禁止写进终端屏幕**

- build 3060 的教训：把 `[diag ...]` 写进终端 → 触发新的布局 → 写日志 → 再布局 →
  **自激循环**（用户原话"疯狂触发"）。
- 正确做法：写 `/sdcard/Android/data/<包名>/files/resize_diag.log`，
  由编译期开关控制：`--dart-define=RESIZE_DIAG=true`，默认构建完全不执行。
- 读日志：`adb shell cat /sdcard/Android/data/com.juicessh.juice_ssh_flutter/files/resize_diag.log`。

### 5.3 adb 截图会被一加/OPPO 安全输入法变成全黑

- 现象：状态栏正常、整页黑。**不是权限问题，也不是我们设了 FLAG_SECURE**（全仓库搜过，一处都没有）。
- 原因：`OplusSecurityInputMethod`（系统输入法）自带安全标记，只要键盘在屏幕上，
  `screencap` 就是黑的。`lib/terminal/terminal_page.dart` 里早就有注释记着这件事。
- 需要截图验证时：`flutter build apk --release --dart-define=NO_KEYBOARD_FOCUS=true`
  （该开关只影响"是否自动弹键盘"，不影响其它行为）。

### 5.4 判定"内容是否丢失"用行号，不要用肉眼

- 诊断里记录 `pwdIdx` / `homeIdx`（关键文本所在行号）：`-1` = 丢了，`≥0` = 还在。
- 肉眼对比截图只能看出"少了几行"，看不出是"被覆盖"还是"滚出视口"。

### 5.5 诊断代码只允许进编译期开关，禁止默认开启

诊断会影响时序（尤其写文件/写终端），默认构建必须一行都不执行；交付前确认：

- `grep -n "fromEnvironment('RESIZE_DIAG')" lib/` 只有开关判断；
- 手机上 `adb shell cat .../resize_diag.log` 应为不存在或空。

---

## 6. 红线（不许再犯的回归）

1. **不准改回 `reflowEnabled: true`**。这是原版语义，不是性能选项。
2. **不准给终端私有加"按光标/内容计算的滚动目标"**。`_clampTerminalScroll` 只做一件事：
   用户本来就贴底时，贴回 `maxScrollExtent`。build 3044 的"进终端不滚动到最后一行"就是这么来的。
3. **不准在 resize 链路里 `buffer.lines.pop()`**（`_trimTrailingBlankLines` 属于高危代码：
   曾导致旋转后整页空白）。要删内容只能删**末尾空行**，且必须验证「旋转后仍渲染正常」。
4. **连接后必须自动弹键盘**：`mInputShown=true`、`mIsInputViewShown=true` 是验收项
   （用 `dumpsys input_method` 查）。
5. **旋转后必须不丢内容**：竖屏 `pwd` → 横屏 → 竖屏（可多转几次），`pwd` 与输出仍在。
6. 任何一条改动后：`flutter analyze` + `flutter test` 全绿，再真机验证；真机验证只认 release 包。

---

## 7. 相关文件与提交

| 位置 | 作用 |
|---|---|
| `lib/terminal/terminal_session.dart` | `Terminal(reflowEnabled: false)`，PTY 尺寸防抖 |
| `lib/terminal/terminal_page.dart` | 终端页布局、`_clampTerminalScroll` 贴底、`_diagResize`（默认关） |
| `test/xterm_resize_sequence_test.dart` | 真机几何的 resize 序列回归测试 |
| `test/xterm_rotate_test.dart`、`test/xterm_rotate_refow_test.dart` | 旋转/裁行/0×0 的纯逻辑回归测试 |
| `docs/terminal-behaviour-spec.md` | 原版终端行为规格（含 `configChanges` 依据） |

提交索引（本地）：

* `da2ff17` 按原版语义关闭终端重排（`reflowEnabled: false`）—— **真正的修复**
* `ab215e6` PTY 尺寸通知防抖（保留，方向正确但单独不足）
* `cd1e4f0` / `58c9314` 回退 3044~3066 期间未验证的改动（记录在案，避免重犯）
