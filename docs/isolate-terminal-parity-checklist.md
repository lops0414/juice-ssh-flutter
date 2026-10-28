# isolate 终端 · 「老终端有、新路径必须对齐」清单

本文件是 `feat/isolate-terminal` 分支的对齐基准：**左边是老终端（`main`，用户主用的那条）已经做对的行为，右边是新路径（`NEW_TERMINAL=true`：引擎 isolate + 自绘 `TerminalScreenView`）现在到底对不对齐。**

状态图例：

* ✅ 已对齐（有单测或 AVD 实测证据）
* ❌ 未对齐（新路径确实缺，或落到旧 `Terminal` 上变成空转）
* ❓ 未验证（代码在，但没有能证明它在新路径下同样成立的测试/现成 AVD 实测）

证据来源写文件名（`test/...`）或 AVD 截图/日志（`.research/...`）。凡是只有旧路径测试的，一律记 ❓ —— 旧 `Terminal` 的测试**不能**证明新引擎路径也对齐。

---

## 1. 输入

| # | 行为 | 老终端 | 新路径 | 状态 | 证据 |
|---|---|---|---|---|---|
| 1.1 | 可打印字符 | `Terminal.onOutput` | 接收器 → `sendText` | ✅ | `test/terminal/terminal_input_receiver_test.dart`「输入法回填的字符真的进入发送端」；AVD build 3096 注入 `input text abc` 在 demo 页回显（`.research/tab3096_b.png`） |
| 1.2 | 回车（`\r`） | `TextInputAction.done` → `\r` | 同左 | ✅ | `terminal_input_receiver_test.dart`；`terminal_page.dart` `_sendInput('\r', 'ime-enter')` |
| 1.3 | 退格（`\x7f`） | 同上 | 同左 | ✅ | 同上（`onDelete`） |
| 1.4 | 方向键 / Home / End | `escapeForLogicalKey` → CSI | 同一个 `escapeForLogicalKey` | ✅（映射层）／❓（新路径端到端） | `lib/terminal/escape_characters.dart` + `test/terminal_data_test.dart` 键值表；新路径 AVD 未注入实测 |
| 1.5 | **Tab（0x09）** | 键位条 Tab → `handleKeyTag`；物理键靠 `Focus.onKeyEvent` | 页面级 `TerminalTabGuard`（`Shortcuts`+`Actions`，Tab/Shift+Tab 都翻 0x09）+ 接收器兜底 + 键位条 `KeyTag.tab` 显式 `_sendInput('\t')` | ✅ | `test/terminal/tab_key_test.dart` 7 项（含「焦点不在接收器上时 Tab 照样发 0x09，且不被焦点遍历搬走」「冻结回归：连按 30 次 Tab 后焦点与输入法连接都还在」）；AVD build 3096 注入 `keyevent 61` 后 `input text abc` 仍回显、输入法未断（`.research/tab3096_b.png`）。真实终端页（无 `DEMO_START`）待 AVD 复核 |
| 1.6 | Ctrl 组合键（Ctrl+C/D/A/E…） | 键位条 `KeyTag.ctrl*` / 物理键 | 新路径键位条全部经 `_sendInput`：`_onKeyTag` 在 `_newTerminalActive` 时走 `_handleEngineKeyTag` → `bytesForKeyTag(...)` → `_sendInput`；Ctrl/Alt 仍是一次性修饰（`controller.toggleCtrl/toggleAlt` + `clearModifiers`），不再写旧 `Terminal` | ✅ | `test/terminal/key_tag_input_test.dart` 7 项（方向/Home/End/PgUp/PgDn/Esc/Tab 无修饰逐字节对齐老路径；Ctrl 修饰位 `ESC[1;5A`、Alt `1;3`、Ctrl+Alt `1;7`；Fn 仍按 `terminal:type`；状态键不产输入；14 个真实 tag 无漏键）；`lib/terminal/key_tag_input.dart` |
| 1.7 | 中文 IME 组合态（拼音候选未上屏） | 旧 `Terminal` 收 composition | 接收器的 `updateEditingValue` 增量对比（`composing` 非空即丢弃） | ✅ | `test/terminal/terminal_input_receiver_test.dart`「中文 IME 组合态：拼音 composing 期间一个字都不发，上屏后只发最终文本」（`ni` → `nihao` 两次 `composing: TextRange(2,4)/(2,7)` 期间 `sent` 为空，提交 `TextRange.empty` 后只有 `'你好'`，随后普通输入仍正常）；「组合态里硬件键被吞掉」断言方向键不变成 `\x1b[B` |

## 2. 回显时序（颜色 / 属性 / 光标单独变化也要出补丁）

| # | 行为 | 新路径 | 状态 | 证据 |
|---|---|---|---|---|
| 2.1 | 文本没变、只有颜色变 → 必须出补丁 | 逐 cell 比较（含 fg/bg/flags） | ✅ | `test/terminal/engine_patch_freshness_test.dart`「文本没变、只有颜色变了，也必须发出补丁」 |
| 2.2 | 只有光标移动 → 必须出补丁 | 光标位置进补丁 | ✅ | 同文件「方向键移动光标（内容一个 cell 都没变）也必须发出补丁」 |
| 2.3 | 同一合并窗口内连续两次写入 → 补丁必须是最新缓冲 | 合并窗口取最后一次 | ✅ | 同文件「同一合并窗口内连续两次写入：发出的补丁必须是最新缓冲区（逐 cell 含颜色）」 |
| 2.4 | 正常打字节奏每拍都对 | — | ✅ | 同文件「正常打字节奏（每次间隔 >30ms）：每一拍都必须是最新内容」 |
| 2.5 | 合并窗口内不丢最终内容 | 按帧合并 | ✅ | `test/terminal/engine_emit_coalescing_test.dart` |

## 3. 滚动

| # | 行为 | 状态 | 证据 |
|---|---|---|---|
| 3.1 | 拖动手势映射成滚动行数（方向一致） | ✅ | `test/terminal_scrollback_test.dart`「竖直拖动映射成滚动行数」 |
| 3.2 | **惯性甩动**（松手继续滚、会停、再按即停） | ✅ | `test/terminal_fling_test.dart` 7 项（越快越远 / 方向 / 衰减 / 按格高换算 / 会停 / 慢拖抬手就停 / 再按即停） |
| 3.3 | 「回到底部」角标：真上翻才显示、点击生效且不抢焦点 | ✅ | `test/terminal_engine_demo_page_test.dart` 两项 + `test/terminal_fling_test.dart` |
| 3.4 | 滚动时输入不阻塞（回看态写入照常解析） | ✅ | `test/terminal_scrollback_test.dart`「滚动中不阻塞输入」 |
| 3.5 | 新路径**真实终端页**的滚动/惯性（非 demo 页） | ❓（AVD 复核被浮层挡住，手势未生效） | 真实页（未设 `DEMO_START`）上 `input swipe 540 500 540 1300 120` 前后四张截图（`.research/p2/p2_scroll_before|mid|settled|returned.png`）逐像素差 **0.00%**：手势没落到终端上（首连教程浮层 + 弹窗 + 输入法占了下半屏），既没证明能滚，也没证明不能滚 |

## 4. 选择 / 复制

| # | 行为 | 状态 | 证据 |
|---|---|---|---|
| 4.1 | 长按拖动产生选区（绝对行号） | ✅ | `test/terminal_scrollback_test.dart`「长按拖动产生选区，行号是缓冲区绝对行号」 |
| 4.2 | 选区归一化（往左上拖） | ✅ | `test/terminal_selection_test.dart`「选区归一化」 |
| 4.3 | 宽字符不切半字符 | ✅ | 同文件「宽字符选择不产生半字符」 |
| 4.4 | 复制文本还原（多行、含宽字符、行尾空白裁掉） | ✅ | 同文件「复制文本与源一致」 |
| 4.5 | 真的走 `Clipboard.setData` | ✅ | 同文件「复制真的走 `Clipboard.setData`」 |
| 4.6 | **整段会话复制**（`copy_whole_session`） | ❌ | 新路径菜单取的 `_wholeSession` = `_controller.bufferText`（`terminal_page.dart:425`），而新路径远端输出只进引擎 isolate，**旧 `Terminal` 根本没被喂**（`test/terminal/new_terminal_wiring_test.dart`「远端输出进引擎，补丁驱动 controller」）。所以整段复制/存 transcript/分享 transcript 目前只能拿到空或陈旧内容 |

## 5. 会话回调（远端 → 页面）

老终端全部挂在旧 `TerminalController` 上，新路径这些回调不会触发：

| # | 回调 | 新路径 | 状态 | 证据 |
|---|---|---|---|---|
| 5.1 | `title`（远端 OSC 0/2 改标题） | 引擎 isolate 不解析 OSC title，页面也没有对应回调 | ❌ | `lib/terminal/engine/*` 无 title 通道；`terminal_page.dart` 无 `onTitle` |
| 5.2 | `bell`（`\a` → 通知） | `_controller.onBell` 是旧 xterm parser 的 | ❌ | `terminal_page.dart:284` `_controller.onBell`；新路径远端输出不经过旧 parser |
| 5.3 | `mouseMode`（远端开鼠标上报 → 手势改上报、关闭拖动滚动） | 读的是旧 `_controller.terminal.mouseMode` | ❌ | `terminal_page.dart:1427`、`:1738` 都是 `_controller.terminal.mouseMode` |
| 5.4 | `interactiveProgram` 判定（vim/less 里换手势/键位策略） | 同上，读旧 controller | ❌ | `terminal_page.dart:1733` `_controller.interactiveProgram` |

## 6. 退出（返回 → 三选提示 → 「否」先 pop 后清理）

| # | 行为 | 状态 | 证据 |
|---|---|---|---|
| 6.1 | 「是」= 保持后台会话，直接 pop | ✅ | `lib/terminal/terminal_dismiss.dart` `dismissThenCleanup`；`test/terminal/dismiss_pop_first_test.dart` 4 项 |
| 6.2 | 「否」= **先** pop（同帧），SSH 清理扔后台 | ✅ | `dismiss_pop_first_test.dart`「「否」分支：pop 立即发生，清理未完成也不阻塞返回」；`main` `df7281e` 已 AVD 确认「点否立即回主界面」 |
| 6.3 | 清理抛异常只记一笔，不拖崩界面 | ✅ | 同文件另两项 |
| 6.4 | 新分支与 `main` 语义一致（同一函数、同一顺序） | ✅ | `lib/terminal/terminal_dismiss.dart` 为两分支共有实现；`terminal_page.dart:1113-1126` 只调 `dismissThenCleanup(pop:, cleanup:, trace:)` |

## 7. 洪峰（分块喂入 + 保留尾部丢中段）

| # | 行为 | 状态 | 证据 |
|---|---|---|---|
| 7.1 | 积压 > 512KB 时保留尾部 64KB、丢中间（4KB 分块） | ✅ | `lib/terminal/terminal_session.dart` `_queueWrite`/洪峰保护（`main` `a26d938` 起）；`test/terminal/flood_end_to_end_test.dart` |
| 7.2 | 洪峰期间主 isolate 心跳不中断（新路径的关键收益） | ✅ | `test/terminal/isolated_ssh_responsiveness_test.dart` 两项（含「对照：进程内会话会把主 isolate 卡住数秒」） |
| 7.3 | 按帧合并 + 限量排空，不把 emoji 切半 | ✅ | `test/terminal/terminal_output_pump_test.dart` 8 项 |
| 7.4 | 洪峰里「返回 → 点否 → 立即回主界面」 | ✅ | `dismiss_pop_first_test.dart` + `main` AVD 实测（用户已确认） |

## 8. 旋转 / 贴底 / 键盘 / 像素

| # | 行为 | 状态 | 证据 |
|---|---|---|---|
| 8.1 | 竖屏 → 横屏 → 竖屏内容不丢 | ❓（AVD 只证到「确实转了、转回来画面几乎一样」） | AVD build（`NEW_TERMINAL=true` + `AUTO_CONNECT=true` + `SEED_CONNECTION=juice@10.0.2.2:2222`）：`.research/p2/p2_portrait_typed.png` 1080x2400 → `.research/p2/p2_landscape.png` **2400x1080** → `.research/p2/p2_portrait_back.png` 1080x2400；转回竖屏与转屏前整屏像素差 **1.21%**（只差新敲的回显）。**但终端内容区被首连教程浮层 + 「让会话在后台继续跑」弹窗挡住**，所以「内容不丢」仍不能算证过 |
| 8.2 | 旋转后贴底、继续输入仍回显 | ❓（输入这一半有证据，贴底没有） | 横屏下继续敲的字符真的到了服务端：`.research/sshd_rotate.log` 逐字节收到 `e c h o … \r`（`input text 'echo ROT_LANDSCAPE'` 发生在转屏之后）；转回竖屏再敲 `echo ROT_BACK` 同样有回显。但「贴底」要看终端最后一行，被浮层挡住，未证 |
| 8.3 | 进页面自动弹键盘 + 点屏幕聚焦 | ✅ | `test/terminal/terminal_input_receiver_test.dart`、`test/terminal_engine_demo_page_test.dart`「进页面真的向输入法请求显示」 |
| 8.4 | 字体 / `textScaler` 像素一致（0.000% / 0.136%） | ✅ | `docs/isolate-terminal-progress.md` M2c（noScaling 0/80000、linear 1.3× 109/80000）；`test/terminal_metrics_test.dart` |
| 8.5 | 更高倍率（2.0×）`textScaler` | ✅ | `test/terminal_screen_parity_test.dart` 扩成三组、同一 1% 门限：noScaling **0.000%**（0/80000）、linear(1.3) **0.136%**（109/80000）、linear(2.0) **0.000%**（0/80000，14×5 格）—— 2.0 组不需要改 painter |

---

## 结论：当前 ❌ 的条目（历史，已在第 9/10 节收敛）

1. **4.6 整段会话复制**（`copy_whole_session` / 存 transcript / 分享 transcript）—— 新路径拿不到全量文本。
2. **5.1 远端改标题**（`title`）。
3. **5.2 `bell` 通知**。
4. **5.3 `mouseMode`**（远端开鼠标上报时手势语义错）。
5. **5.4 `interactiveProgram` 判定**。

5.1–5.4 是同一个根因：**会话回调全部还挂在旧 `TerminalController` 上，而新路径的远端输出根本不经过它**。修法是一条统一的「引擎 → 页面」回调通道（engine 解析 OSC 0/2、`\a`、`?1000/1002/1006`、备用屏幕/程序状态，随补丁一起下发），页面在 `_newTerminalActive` 时优先读引擎侧的值，而不是 `_controller.terminal.*`。

## 下一步（按性价比）

1. 引擎侧回调通道（解 5.1–5.4 + 4.6）：补丁里带 `title`/`bell`/`mouseMode`/`altScreen`，并让整段会话文本从引擎取。
2. 新路径 AVD 复核：真实终端页的 Tab（`input keyevent 61` → diag 出现码位 9）、旋转不丢、滚动惯性。
3. Ctrl 组合键与中文 IME 组合态补测试。

---

## 9. 本轮补齐（4.6 / 5.1 / 5.2 / 5.3 / 5.4）

| # | 行为 | 新状态 | 证据 |
|---|---|---|---|
| 4.6 | 整段会话复制 | ✅ | 引擎侧 `TerminalEngine.wholeSessionText()`（`_SessionTextRequest` → `EngineTextResponse`，带 requestId，不进每帧补丁）；`terminal_page.dart` `_wholeSession` 改走 `controller.wholeSessionText()`；`test/terminal/engine_events_test.dart`「整段文本请求」 |
| 5.1 | `title`（OSC 0/2） | ✅ | 引擎 isolate 里 `terminal.onTitleChange` → `EngineEvent.kindTitle`（值变化才发）→ `_handleTitleChange`（与老路径同一消费点）；单测「title / mouseMode / 备用屏」 |
| 5.2 | `bell` | ✅ | 引擎 `terminal.onBell` → `EngineEvent.kindBell` → `_handleBell`（震动/通知/忽略的既有分派不变）；单测同上 + demo 页诊断条 `bell=N` |
| 5.3 | `mouseMode` | ✅ | `EngineEvent.kindMouseMode`（含初值、去重）→ `TerminalSessionController.mouseMode`；页面滚轮转发与拖动判据改用 `_controller.mouseMode`（老路径仍读旧 `Terminal`） |
| 5.4 | `interactiveProgram` | ✅ | `EngineEvent.kindInteractiveProgram`（备用屏事实，含初值）→ 同一个 `interactiveProgram` 通知器；老路径的正则启发式在引擎运行时让位 |

AVD 证据（build 3098，`NEW_TERMINAL=true DEMO_START=true`）：demo 页顶部诊断条
`title=/bell=/mouse=/alt=` 在灌入 `ESC]0;MYTITLE BEL`、`BEL`、`ESC[?1000h` 后的变化，见 `.research/events3098_*.png`。
## 10. 本轮收敛（1.6 / 1.7 / 8.5；AVD 部分）

| # | 行为 | 新状态 | 证据 |
|---|---|---|---|
| 1.6 | 键位条功能键全部走 `_sendInput` | ✅ | `lib/terminal/key_tag_input.dart`（tag → 字节串，含 xterm 默认 keytab 的 Ctrl/Alt 修饰位）+ `terminal_page.dart` `_handleEngineKeyTag`（Ctrl/Alt 走 `controller.toggleCtrl/toggleAlt`，发完 `clearModifiers`）；`test/terminal/key_tag_input_test.dart` 7 项 |
| 1.7 | 中文 IME 组合态 | ✅ | `test/terminal/terminal_input_receiver_test.dart` 两项（组合态零发送 / 提交只发最终文本 / 组合态硬件键被吞） |
| 8.5 | 2.0× `textScaler` | ✅ | `test/terminal_screen_parity_test.dart` 三组同门限：noScaling 0.000% / 1.3 0.136% / 2.0 0.000%（不需改 painter） |
| 8.1 / 8.2 / 3.5 | 真实页旋转 / 贴底 / 滚动 | ❓（逐条说明见上表） | 下次先点掉首连教程浮层（「Ok I've got it!」，约 `(760,1355)`）再复核；截图与 sshd 日志都在 `.research/p2/`、`.research/sshd_rotate.log` |
