# 项目状态卡（当前真相，一句话读完整）

> 本文件是**活的状态**，比交接文档更短更新。任何 agent/人接手先读这里，再读
> [handoff-terminal-v4.md](handoff-terminal-v4.md)（计划）与 [AGENTS.md](../AGENTS.md)（硬规则）。
> 最后更新：`main` @ 本次提交。

---

## 1. 仓库/分支（照抄即可）

| 位置 | 值 |
|---|---|
| 主仓 | `D:\contribute\juice-ssh-flutter`，分支 `main` @ `0e62269` |
| 代码工作树 | `D:\dev\wt-rotate`，分支 `fix/terminal-v2` @ **`df7281e`**（用户指定回退版），**工作区干净** |
| 归档分支（禁止捡回/合并） | `save/terminal-v2-cc26537`（v2/v3 全量实验）、`fix/rotate-reflow`（`93a5b27`，早期被否的并窗方案） |
| 基线含义 | `bfaa3e9` = 老终端 `df7281e` + `AGENTS.md`；**这就是本轮重做的起点** |

## 2. 设备状态

| 设备 | 当前安装 | 说明 |
|---|---|---|
| 真机 `d36b8b5d`（OnePlus 12，Android 15） | build **3148**（= `df7281e`，本轮"修前"对照基线） | 用户手动测试用；终端页 `screencap` **全黑** |
| 模拟器 `emulator-5554` | build **3134**（旧实验版） | 终端页**可截图**，视觉验证用它 |
| PC 夹具 | `python tools/_sshd.py 2222 --many-lines`（`pid 39720`，`juice`/`juice`） | 打印 `>>> WINDOW-CHANGE #N`，是"SIGWINCH 次数"的客观标尺；模拟器走 `10.0.2.2:2222` |

下次构建用 **3149+**（真机当前 3148）。

## 3. 今天定下的决策（不要再动摇）

1. **禁用 subagent**：用户明确"越修越烂"，此后由主 agent 亲自改。
2. **键位条不许单独悬浮 overlay**，必须与终端**合并成同一个盒子**（`Column[终端 Expanded, 键位条 70dp]`）。
3. **几何只用终值**：键盘高度按 0.1dp 持久化（横竖屏分开），只在 `0 ↔ 正` 的跃迁时生效；
   动画中间帧**一律不碰几何** → 一次动作 1 次 resize / 1 个 window-change。
4. **屏幕高度只能有一个来源**（Flutter 窗口尺寸）；原生 `onConfigurationChanged` 只当"调整完成"信号，不回传宽高。
5. **加载/失败/对话框层必须整屏覆盖**（`Positioned.fill`，四边无缝），层序：终端 → 键位条（同盒）→ 覆盖层。
6. **不取峰值**：键盘高度取稳定值（实测 312.4dp），峰值（336.0dp）会导致"键位条下面空一条"。
7. 已废弃的加载页宽度 336→312.4 之类旧常量一律清掉。

## 4. 已确认根因（反编译实证，勿重复调研）

- 原版 `TerminalEmulatorActivity`：`adjustResize` + **`targetSdk=29`** → Android 给 legacy insets（键盘一次到位）；
  `TerminalView.onSizeChanged → updateSize → PTY resize`，**无任何防抖**。
- Flutter 即使 `targetSdk=29` 也把 insets **逐帧插值**（实测 `14.5 → 144.8 → … → 336.0 → 312.4`）→ 几何必须只用终值。
- 基线病灶：`Scaffold` 默认 `resizeToAvoidBottomInset: true` → body 逐帧变高变矮 → 每帧 resize → 提示符重画多次。
- 细节与 smali 路径见 [original-juicessh-terminal-findings.md](original-juicessh-terminal-findings.md)。

## 5. 用户五条验收（当前目标）

1. 进终端：**提示符只出现一次**；启动体感不变慢。
2. 弹键盘（点终端 / Hacker's Keyboard 键）：**不双弹**；键位条下面**没有空条**。
3. 转屏往返：**内容不丢**；只多一个提示符；**历史内容必须按新宽度 reflow（横向填满）**。
4. **键盘弹着转屏**（历史从未验证）。
5. 退出：返回→确认→主界面 **≤50ms**。

## 6. 待办（按顺序，含锚点）

0. **实现转屏 reflow**（逻辑行合并→按新 cols 折行→光标按字符偏移映射；alt buffer 不重排；校验用 nowrapHash）。

全部在 `lib/terminal/terminal_page.dart`（`bfaa3e9` 版，2070 行）：

1. `Scaffold`（~1042 行）加 `resizeToAvoidBottomInset: false`；
2. `body: Stack(...)`（~1079 行）外套 `LayoutBuilder → SizedBox(height: c.maxHeight - _imeFinal)`；
3. 新增 `_imeFinal` 状态 + `terminal:ime_h_x10_{portrait,landscape}` 持久化（0.1dp 整数）；
   只在 `0↔正` 跃迁时赋值，动画期间只记 `max` 供落盘；
4. 加载层挪到 `Stack` 最外层 `Positioned.fill`；
5. 退出路径核对：确认后**先 pop**，清理 `unawaited`；
6. 打点：`REFLOW shell opened +NNNms …`、`layout grid/pty/applied`、`window-change #N`、
   `kbdshow n=…`、`before/after chars + nowrapHash`；
7. 构建 **3135+** → 装真机 + 模拟器 → 跑五条验收 → 提交（中文 message，不 push）。

## 7. 五条验收的可数证据口径

| 项 | 目标值 |
|---|---|
| 启动 | `windowChanges=0`；`shell opened` 不慢于基线（基线同条件 437~640ms，取同机 A/B 对比） |
| 弹键盘 | `applied+1`、`windowChanges+1`、`kbdshow n=1`；键位条下沿 == 键盘上沿（截图取色） |
| 收键盘 | `windowChanges+1` |
| 转屏往返 | 各 `+1`、`grid==pty`、`chars` + `nowrapHash`（去换行哈希）相等 |
| 键盘弹着转屏 | 同上，键盘不消失、键位条不错位 |
| 退出 | `dismiss → home_frame ≤50ms` |

## 8. 环境坑（血泪，已在 AGENTS.md 第 8 条）

- **不要 `flutter clean`**；`GeneratedPluginRegistrant.java` 构建后删、不提交。
- 真机终端页截图全黑（原版同样黑）→ 视觉验证走模拟器。
- 模拟器 `input tap` 有 **~70px 向上偏移**；`input swipe x y x y 120` 更可靠。
- 夹具一个端口只许一个进程；日志用 `*> .research\fixture.log` 再读文件。
- 构建环境：`$env:JAVA_HOME='D:\dev\jdk17'; $env:ANDROID_HOME='D:\dev\android-sdk'; $env:Path="D:\dev\flutter\bin;D:\dev\jdk17\bin;$env:Path"`

## 9. 已验证 vs 未验证

- **已验证（模拟器，build 3129/3130，但代码已废弃）**：一次动作 1 个 WC、启动 0 WC、转屏往返 1 WC、
  `chars` + `nowrapHash`（去换行哈希）相等、键位条 0.1dp 相等。**这些数据只作参考，代码已回退，v4 要做出来才算数。**
- **未验证**：真机全部结论、键盘弹着转屏、平台层 `TextInput.show` 真实次数、v4 本身。

---

## 10. 夜间进展（2026-10-30 22:00 ~ 现在，用户睡眠期间）

**代码工作树 `D:\dev\wt-rotate`（`fix/terminal-v2`）**

已提交（均未 push）：
- `e48712d` 终端转屏 reflow 接回项目已有实现 `ReflowingTerminal`
- `ed5bde0` 键盘几何按终值预测 + window-change 收敛到 1 次
- `6f5bcda` 消除退化尺寸穿透 —— 横屏+键盘时键位条主动让位
- `91e46d4` 键盘被系统返回键收起时几何不再预留高度

进行中（未提交，3 个文件）：`ime_geometry.dart`、`terminal_session.dart`、`tools/_sshd.py`
—— 正在按代码审查意见改：`_grid*` 与 `_pty*` 双状态（去重比 PTY 实际值）、
`grid==pty` 改真比较、退化分支不增 `_resizeApplied`、建 shell 时同步 `_pty*`。

**模拟器 `emulator-5554`**：已装 `versionCode=3156`；`build/app/outputs/flutter-apk/app-release.apk` 时间 22:53。

**真机 `d36b8b5d`**：用户已断开，**夜间未对它执行任何 adb 操作**；仍为 `df7281e`(3148)。

**夜间评审发现并已打回的三个问题**（都在 `terminal_session.dart`）：
1. 去重与"最后观测值"比 → 退化尺寸后会多发一次 window-change；
2. `grid==pty=` 用刚赋值的字段自比 → 恒真，证据无效；
3. 建 shell 用 `_grid*` 但 `_pty*` 未同步 → 启动日志会打 `pty=80x25 same=false` 的假象。

**尚未达标**：三处折行点比对（`50 vs 51` 的列数/CJK 宽度矛盾）仍需实测量；
`cols<20||rows<5` 穿透已修但未拿到"转屏全程只有 1 个正确 WC"的单次连续证据。

**用户醒来后的动作**：见 [phone-verification-checklist.md](phone-verification-checklist.md)。

---

## 11. 转屏压力测试要求（用户 2026-10-30 深夜新增，硬性）

> 原话："我必须测试 20 次（最终目标任意次）横竖切换，内容不丢才行。我之前只测 1 到 2 次是好的，但是多重复几次就不行了，避免假阳性。"

- **单次/两次转屏的通过不算数**：必须循环 **≥20 个完整往返**（竖→横→竖 = 1 次），每次都要满足
  `chars` 与 `nowrapHash` 不变、每次动作 `WC==1` 且 `grid==pty`、提示符增量 `==1`、横屏长行贴右边缘。
- 20 次全过后再加做 **30 次**（共 50），确认不是"刚好没触发"。
- 其中挑 5 次**键盘弹着**做往返（键盘不消失、键位条不错位）。
- 失败必须如实记录：第几次、方向、当时的 `chars/nowrapHash/WC/grid/pty`、截图。
- 典型病因（按优先级排查）：多次 reflow 后 `isWrapped` 边界错乱、每次 reflow 累积偏移、
  光标绝对偏移累计、`buffer.lines.length` 越转越长、远端收到多次 resize 而重复打印提示符。

---

## 12. 交付结果（2026-10-30 23:30，构建 3163）

**代码**：`fix/terminal-v2` @ `e1fddac`（`55655c0`、`91e46d4`、`6f5bcda`、`ed5bde0`、`e48712d` 为其前置），工作区干净，未 push。
**APK**：`D:\dev\wt-rotate\build\app\outputs\flutter-apk\app-release.apk`，`versionCode=3163`，模拟器已装该版本。

### 本轮真正修掉的三个 bug（都是实测抓到的，不是猜的）

1. **键盘收放会真丢内容**：`ReflowingTerminal.resize` 原来只在**宽度**变化时 capture/rebuild，纯高度变化交给 xterm
   `Buffer.resize`，它缩小是**直接删顶部行**且该 buffer 无 scrollback 余量 → 实测 `chars` 491→343→69 且转不回来。
   改为"高度变小也走重排"，超出行留在 `lines` 里。
2. **`grid==pty` 是自证**：`_columns/_rows` 刚赋值就拿来比，恒 true。拆成 `_grid*`（网格，含退化值）/
   `_pty*`（最后一次真发给 PTY 的），去重只跟后者比，`same=` 在 `resize()` 之后真比较。
3. **键位条与键盘不同帧**：键位条 70dp 先占位 → 先来一个"只减键位条"的 resize（48→41），再来第二个（→14）。
   判据加 `imeTarget > 1` 后，启动/弹出/收起各 **1** 次。

### 验收数据（模拟器 density 720，同一次运行）

| 项 | 结果 |
|---|---|
| 启动 | `shell opened +817ms`，`windowChanges=0`，夹具侧 WC=0，`grid==pty` |
| 弹出/收起键盘 | 各 1 次 WC，`kbdshow n=1`，行数 48→21→48，键位条贴键盘上沿无空条 |
| 转屏 reflow | `cols=51 ↔ 107`，`chars=491`、`nowrapHash=1165744385` 全程不变 |
| **压力测试** | 20 次往返 0 失败；追加 30 次 0 失败；键盘弹着 5 次 0 失败；`bufferLines` 不增长 |
| 退出 | `dismiss pop → home_frame +7ms`，清理 +28ms（在 home 之后） |
| 静态检查 | `flutter analyze` → `No issues found!` |

### 已定论

`50 vs 51` 的矛盾**不存在**：两行 ASCII 都是 **51 字符**（此前文档少数了 `6.1.0-1027` 一个字符），
`cols=51`、`cellWidth=21.06px`、一个汉字占 2 格。见 [terminal-wrap-baseline.md](terminal-wrap-baseline.md) 第 4 节（已修正）。

### 未验证（不许当已修）

真机（density/输入法/省电策略不同）；alt buffer 不重排（夹具无 vim/top）；"横屏长行贴右边缘"本语料物理上做不到
（最长 51 格 < 107 列，能证明的是"折行消失 + hash 不变"）；首次安装的无缓存补偿路径；启动 A/B（vs 3148/3154）。

---

## 13. 交付结果（2026-10-30 23:36，构建 3164，最终版）

**代码**：`fix/terminal-v2` @ `7357143`（"行首不留贴边缘 + 键位条标签不再被裁"），工作区干净，未 push。
**APK**：`D:\dev\wt-rotate\build\app\outputs\flutter-apk\app-release.apk`，`versionCode=3164`（70.4MB，23:35:39），模拟器已装。

### 本轮修复（我自己截图复核后打回的两处）

| 缺陷 | 根因 | 修法 | 证据 |
|---|---|---|---|
| B 键位条标签被裁（`Ho`/`PgU`/`PgD`） | 每键 `Expanded` 等分，模拟器 density 720（逻辑宽 240dp）时每键仅 30dp，`Home` 需 ~30.4dp → `clip` 截断 | `_Key` 的 `Text` 套 `FittedBox(scaleDown)`，放不下等比缩小，标签永远完整 | `.research/fixB-kbd2.png`（已复原 `Home/End/PgUp/PgDn`） |
| A 行首贴边 | **经像素比对不是回归**：3148 基准图行首同样 x=0（字形左 bearing 为 0） | 横向余量改为左右平分，行首墨迹 x=0→2 | `.research/fixA-portrait.png` / `cmp-front.png` |

### 已复核的验收数据（模拟器 density 420 = 与手机同 411dp，1080×2400）

- 启动：`shell opened +787ms`、`windowChanges=0`、`same=true`；夹具侧 WC=0
- 键盘弹/收：各 1 WC；`kbdshow n=1`；行数 48↔14；键位条贴键盘上沿、标签完整
- 转屏：`cols=51 ↔ 107`，`chars=491` 恒定、`nowrapHash=1165744385` 恒定，`reflow … intact=true`
- 压力：20 次往返 0 失败、追加 30 次 0 失败、键盘弹着 5 次 0 失败（构建 3161 测得，reflow/状态机本轮未改）
- 退出：`home_frame +7ms`；`flutter analyze` 无问题

### 未验证

真机（OnePlus 12 / density 420）实际观感与输入法高度；alt buffer 不重排（夹具无 vim/top）；
"横屏长行贴右边缘"本语料物理上做不到（最长 51 格 < 107 列）；首次安装无缓存补偿路径；启动 A/B（vs 3148）。

---

## 14. 真机验收失败记录（2026-10-31 09:33~09:37，构建 3164）

> 真机 `d36b8b5d`（OnePlus 12，**density 640 / 360dp**，1440×3168）装上 3164 后，用户实测 **4 条不合格**。
> 这一节是"模拟器全绿、真机一眼就挂"的原始记录，**任何"已修好"的结论都不能绕过它**。

| # | 现象（用户原话/观察） | 真机证据 | 根因归类 |
|---|---|---|---|
| 1 | 进终端**内容贴底**，上方约 33 行空白；转屏同样 | `resize send grid=51x53 before pty=51x24 (window-change #1)`；`resize-no-reflow cols=51->51 rows=24->53` | 纯高度变化走 xterm `Buffer.resize`（变高时把内容锚到底部），违反 AGENTS 第 4 条 |
| 2 | 键盘一收，**Hacker 键位条也跟着消失/收缩** | 键位条可见性绑定在 IME 可见性上 | 可见性判据错误（应与 `viewInsets` 解耦，键盘收起仍留在底部） |
| 3 | 进终端键盘自动弹出但**打不了字**，必须再点一下终端才激活 | 现象确认；`dumpsys input_method` 的 `mServedInputConnection` 取证待补 | "假弹出"：`TextInput.show()` 早于焦点/输入连接 attach |
| 4 | 转屏后屏幕上**只剩首行 + 提示符**，中间 18 行不见 | `reflow cols=51->106 logical=48 physical=48 bufferLines=48 chars=506->506 nowrapHash=1091972536->1091972536 intact=true` | **数据没丢**，是行落点/视口原点错位（非空行不连续、非顶部对齐） |

### 4.1 验收方法自身的三个漏洞（必须一起改）

1. **只校验 `chars`/`nowrapHash`**：只能证明"缓冲里没丢字"，**证明不了"屏幕上看得到"**。缺陷 4 就是这样漏过去的
   → 必须增加**行位置诊断**（`row=i len=.. head=..`），判据：非空行**连续、从 row=0 开始、无空洞**。
2. **模拟器环境与真机不同**：模拟器 density 420（411dp）vs 真机 density 640（360dp），行数/键宽/键盘高度全不同
   → 结论只能以**真机**为准，模拟器只作形状参考。
3. **真机终端页截图必黑**：`adb screencap`/`screenrecord` 抓终端页是全黑（主界面/设置页正常）
   → 真机视觉证据只能**用户手动截屏**；`exec-out` 经 PowerShell `>` 重定向还会损坏 PNG。

### 4.2 已知但未修的旧账

- 启动 A/B（vs 3148）没做过对比，只有绝对值 `+787ms`(模拟器)
- alt buffer 不重排未验证（夹具无 vim/top）
- "横屏长行贴右边缘"本语料物理上做不到（最长 51 格 < 106 列）
- 首次安装"无缓存键盘高度"的补偿路径未验证

---

## 15. 键盘交互的正确语义（用户 2026-10-31 当场纠正、2026-12-03 补全，**权威**）

> 我此前写成"单击终端 = 显示/隐藏输入法键盘"，**这是错的**，用户原话："放屁"。

用户给出的正确语义（按 **IME 当前状态** 分两条，2026-12-03 用户再次确认并补全）：

1. **输入法键盘（IME）没弹出时**：单击终端 → **弹出输入法键盘**
   （原版教程原文就是「点击终端以显示弹出键盘」）。弹出后
   `mInputShown` 变为 `true`。
2. **输入法键盘（IME）已经弹出时**：单击终端 → 切换 **Hacker 键位条的显示/隐藏**；
   **不改变 IME 状态**（`mInputShown` 必须全程 `true`）。
3. **IME 的收起**：只能通过 Hacker 键位条上的键盘图标（⌨）或系统手势；
   ⌨ 仍然可以在任意时刻切换 IME。
4. 两条共用的时序：**按下不产生任何副作用，抬手才响应**；
   长按（≥500ms）弹上下文菜单，且**弹出/关闭菜单全程不改变 IME 状态**
   （2026-12-03 修复：菜单改由不抢焦点的 Overlay 承载，并贴屏幕顶端显示，
   避免键盘弹着时菜单下半截被 IME 遮挡）。

### 15.1 必须实测（真机 `d36b8b5d`）

**场景 A：IME 已弹出，点终端 10 次交替**

| 检查 | 判据 |
|---|---|
| IME 不受影响 | `dumpsys input_method` 的 `mInputShown` 全程 `true` |
| 键位条交替 | `keybar visible` 严格 `true→false→true…`，共 10 次 |
| 尺寸 | 键位条切换导致的 resize **恰好 1 个 window-change**，`grid==pty`；键位条隐藏时终端下沿铺到屏幕底部、无空条 |
| 免点击打字 | 全程 `mServedInputConnection` 非 null，`input text` 有回显 |

**场景 A2：IME 已收起，点终端 1 次**

| 检查 | 判据 |
|---|---|
| 弹出键盘 | `mInputShown` 从 `false` 变为 `true`，`mServedInputConnection` 非 null |
| 键位条不闪 | 只弹键盘，不额外切换键位条显隐 |

**场景 B：用键位条上的 ⌨ 图标 toggle IME**

| 检查 | 判据 |
|---|---|
| 每次只切一次 | `mInputShown` 严格交替；每次动作 `kbdshow` 1 条 |
| 弹起即可打字 | 不点屏幕，`input text "echo kbd"` 回显；`mServedInputConnection` 非 null |
| 键位条不消失 | IME 收起后 `keybar visible=true`（键位条是 IME 的控制器，不能一起消失） |

### 15.2 目前五条待过项（同一版必须全过）

| # | 项 | 判据 |
|---|---|---|
| 1 | 内容顶部对齐 | 第一行贴顶，空白只在末尾；转屏后同样 |
| 2 | 键位条不随 IME 消失 | IME 收起后 `keybar visible=true`，终端铺到键位条上沿 |
| 3 | 免点击能打字 | `mServedInputConnection` 非 null，`input text` 回显 |
| 4 | 转屏行连续 | `row=` 诊断非空行连续、从 0 开始；真机 20 次往返 |
| 5 | 点终端按 IME 状态分派 | IME 弹着 → 只切键位条（`mInputShown` 全程 shown）；IME 收起 → 弹键盘（`mInputShown` false→true） |


---

## 16. 3175 真机验收通过记录（2026-10-31 10:08~10:16，主 agent 亲自实测）

真机 `d36b8b5d`（density 640 / 360dp），构建 **3175**（`--dart-define=REFLOW_DIAG=true`），提交 `52ca18f` / `d974f91` / `d764f04`。

### 16.1 安全键盘（黑图）— 根因与修法

| 项 | 3172（上游 xterm） | 3175（vendored xterm） |
|---|---|---|
| `inputType` | `0x80091`（含 `0x90` = `TYPE_TEXT_VARIATION_VISIBLE_PASSWORD`） | **`0x1`** |
| 当前输入法 `mCurId` | `com.oplus.securitykeyboard/.InputService` | **`com.sohu.inputmethod.sogouoem/.SogouIME`** |
| 键盘弹起时 `screencap` | 26,289 B（全黑） | **502,734 B（终端 + 键位条 + 键盘都可见）** |

根因：xterm 4.0.0 的 `custom_text_edit.dart` 把 `enableSuggestions` 写死为 `false`，Flutter 引擎把它映射成
`TYPE_TEXT_VARIATION_VISIBLE_PASSWORD`；ColorOS 据此判定"密码输入"，强制切自带安全键盘，而该键盘窗口带 `FLAG_SECURE` → 截屏全黑。
修法：`third_party/xterm/`（xterm 4.0.0 原版，**仅 1 行** `false→true`）+ `dependency_overrides`。

### 16.2 五条真机实测（主 agent 亲自跑）

| 项 | 结果 | 证据 |
|---|---|---|
| A1 输入法/类型 | ✅ | `mCurId=…SogouIME`、`inputType=0x1`、`mInputShown=true` |
| A2 键盘弹起可截图 | ✅ | `.research/me-t1.png` 491KB（终端+键位条+键盘同框） |
| A3 免点击打字 | ✅ | `input text` 后字符直接出现在提示符后（`.research/me-t2.png`） |
| A4 键位条贴合 | ✅ | `.research/me-t3.png`：键位条两行紧贴 IME 上沿，无空条（候选栏态同） |
| B 点终端只切键位条 | ✅ | 4 次 tap：`KEYBAR visible=false/true/false/true`，`mInputShown` 全程 true（注：这是 **IME 已弹着** 时的行为；IME 收起时点终端应弹键盘，完整规则见第 15 节 2026-12-03 补全版） |
| C 转屏 20 次 | ✅ | 40 条 `reflow`（每轮 2 条）全部 `intact=true`；`scrollBack=0` 20/20；`rows=0:` 20/20；`chars` 恒为 221、`nowrapHash` 恒为 1560796430 |

### 16.3 转屏 20 次测试的正确姿势（踩过的坑）

1. **必须先 `settings put system accelerometer_rotation 0`**，否则 `user_rotation` 不生效（前两次 0 日志的原因）；
2. 每轮 `logcat -c` 再抓，避免 4096 行环形缓冲冲掉早期日志；
3. 判据用 `intact=true` + `scrollBack=0` + `rows=0:` + `chars/nowrapHash` 不变；
   不要用 `cursorOk`（该字段判据写严了，正常终端光标就停在提示符那行）。

---

## 17. 键位条 ⌨ 开关输入法"混乱/弹两次"——根因（2026-10-31）

用户报："点击 hacker keyboard 键盘图标，输入法键盘弹出/隐藏混乱，有时候弹出两次。"

**根因在我们自己的实现**（不是事件穿透、不是动画不可打断）：

1. `_showSoftKeyboard()` 里有 **两个** `TextInput.show()`：`requestFocus→80ms→unfocus→60ms→requestFocus→120ms→show`，
   再 `600ms→requestFocus→80ms→show`。一次点击请求两次显示 → 表现为"偶尔弹两次"。
2. 中间的 `unfocus()→requestFocus()` 让 IME 先收后弹，动画重启 → "闪/抖"。
3. `_toggleSoftKeyboard()` 决策前 `await JuiceSystemUi.isImeVisible()`（平台通道，异步）→ 连点时读到**过期状态**，
   而第一次的补 show 还在路上 → "刚收起来又弹出"。
4. 80/60/120/600ms 全是猜时序，转屏/动画期间被打断就错乱。

**修法（3177，commit `b81b9ef`）**：删掉 600ms 补 show 与毫秒延迟；`unfocus→refocus` 改为**两帧同步**
（`endOfFrame` 推进，零毫秒）；toggle 只读同步记账、不再 await 平台通道；加 `_kbBusy` 重入保护；
诊断行 `kbd toggle visible=a->b insets=.. shows=n hides=n`。

**保留 unfocus/refocus 的原因（实测对照）**：只 `requestFocus()` 时焦点节点长期"已聚焦"→ 引擎不重新 attach →
`mInputShown=true` 但 `mServedInputConnection=null`（键盘弹着、打不了字）。必须有一次真实焦点变化。

## 18. adb 坐标空间陷阱（导致"键位条命中区不对"的误判）

`adb shell input tap` 用**物理像素**（1440×3168），`uiautomator dump` / `screencap` 输出 **0.75×**（1080×2376）。
`物理 = dump × 4/3`。按 dump 坐标点 ⌨ 会命中终端（误以为命中区与绘制区不一致）。

实测（3177）：`input tap 1340 1540` → `kbd toggle visible=true->false … shows=3 hides=4`（命中）；
`input tap 1005 1155` → `KEYBAR visible=true/false …`（命中终端）。

## 19. ⌨ 开关输入法 1:1 实测通过（2026-10-31 10:33，3177）

用户真机手动连点 ⌨ **正好 10 次**，主 agent 全程 `logcat` 录制（`.research/kbd-manual.log`，257 行）：

```
kbd toggle visible=true->false  insets=906.0 shows=1 hides=3
kbd toggle visible=false->true  insets=0.0   shows=2 hides=3
…（共 10 条，严格交替）…
kbd toggle visible=false->true  insets=0.0   shows=6 hides=7
```

| 指标 | 结果 |
|---|---|
| 点击次数 : 切换次数 | **10 : 10**（1:1） |
| show 增量 / hide 增量 | **+5 / +5**（每次点击仅 1 次 show 或 hide） |
| 方向 | 严格交替，无同向连发 |
| 异常 | Exception/ANR/FATAL **0 行** |
| 结束后 | `mCurId=SogouIME`、`mInputShown=true`、`mServedInputConnection` 非 null（能打字） |

日志中 3 处"同一秒两条 toggle"经用户确认为**快速连点**（确实点了 10 次），不是单次点击双触发。

结论：3177 的键盘 toggle 修复（删两次 show、去毫秒延迟、同步记账、重入保护）**真机验证通过**。

## 20. Fn 键无效的根因 + 震动反馈（2026-10-31，3178）

### 20.1 根因：双重 toggle 互相抵消

```dart
// 修前 hacker_keyboard.dart（Fn 键）
onPressed: (tag) {
  onToggleFunctionKeys?.call();   // toggle #1：键位条自己切页
  _press(tag);                    // 又转发 KeyTag.fn → terminal_page: case KeyTag.fn → toggle #2
}
```

两次 toggle 抵消 → 点 Fn 界面零变化。功能键页的返回箭头（`backToMain`）同一写法，一并坏。
修法（`abe0524`）：Fn 与返回箭头只调 `onToggleFunctionKeys()`，不再转发 tag。

排除项（逐条查过）：`KeyTag` 取值互异（`fn=-3`/`backToMain=-7`/`toggleKeyboard=-5`/`firstFunctionKey=-11..-22`）、
switch 无穿透、F1–F12 的 tag 正常、`showingFunctionKeys` 无第三处写入。

### 20.2 真机验证（用户手动）

- 点 Fn → 切到 F1–F12 功能键页；返回箭头可切回（用户确认"已实机验证确认通过"）。
- 主 agent 侧客观证据：单次点 Fn（物理坐标 `1351,1395`）前后截图 md5 由 `D650C1733352` → `2397434472B0`（界面确实变化）。

### 20.3 震动反馈

每个键按一次发一次 `HapticFeedback.selectionClick()`（官方 API，未引第三方包、未写 Kotlin 通道），
长按连发由 `_Key` 控件节流。用户真机确认有感。

### 20.4 3178 转屏回归（主 agent 跑）

20 轮往返：**53 条 reflow 全部 `intact=true`**、`cols=51->106` 20 次全部捕获、
`chars` 恒 638、`nowrapHash` 恒 1868893619、`rows=0:` 53/53；`scrollBack=0` 33 次，
另 20 次为横屏（内容 26 行 > 视口 17 行，滚到底属正常）。

## 21. 归档 TODO：冷启动 resize 级联（用户决定暂缓，2026-10-31）

用户决定："先放开这个验收，目前使用暂时没问题，当成归档 todo。"

### 现象（真机 3179，冷启动）
```
reflow cols=80->51 rows=24->53    ← 首帧默认 80x24
reflow cols=51->51 rows=53->48 → 48->46 → 46->44 → 44->38 → 38->34
       → 34->32 → 32->30 → 30->29 → 29->28 → 28->27
```
一次冷启动 **11 次** `ReflowingTerminal.resize`（内容不丢：`intact=true`、`chars/nowrapHash` 不变），
违反规则 2"键盘动画期间终端几何必须恒定"，理论上会产生多次 window-change。

### 已查明的根因链
1. 这些 reflow 由 **`TerminalView` 在布局时 resize buffer** 触发（不是 PTY 侧），
   所以加在 `_handleTerminalResize` 的 40ms 防抖无效（`72e159e` 实测仍 11 次）。
2. 修法需要布局层把 `TerminalView` 的约束在动画期间定住；但"预测终值"依赖**上次键盘高度缓存**，
   冷启动时缓存为空（`insets` 从 0 涨到终值，一帧都不稳定 → 3 帧稳定检测永远不触发），
   公式退化成恒等 → 无改善（该版已 revert，未留半成品）。

### 待选方案（恢复处理时从这里接）
- **A 持久化**：稳定后写 `SharedPreferences`，下次启动建连前同步读（需实测读盘耗时 <5ms，否则弃用）。
- **B 经验值 + 自校准**：无缓存时 `屏高 × 0.486`（真机键盘 385dp / 屏高 792dp），稳定后异步写入缓存供下次使用。
- **C 原生终值**：Kotlin 通道问 `WindowInsets.getInsets(Type.ime())`（最准，但新增原生代码）。

### 恢复条件
用户再次提到"启动慢/启动重复提示符/启动闪一下"时重启此项；验收口径沿用：
冷启动 5 次每次 `reflow` ≤ 2 行、无 `rows=X->Y` 阶梯、启动耗时不慢、终端贴顶不被键盘遮挡。

---

## 22. zsh 补全后「Esc → 收键盘」整屏内容消失（2026-12-02，已修复）

现场：`pi@192.168.3.3`（zsh）→ 连按 Tab 弹补全候选 → Esc 取消 → 立刻点键位条 ⌨ 收键盘，
MOTD 只剩前 10 行。原交接见 [`docs/handoff-zsh-completion-vanish.md`](handoff-zsh-completion-vanish.md)。

### 22.1 根因（三条叠在一起，按出现顺序）

1. **裁剪器在"远端输出撑高缓冲区"时误裁**。zsh 弹菜单写了 16 行，缓冲区从 29 行涨到 41 行；
   `_trimTrailingBlankLines` 把末尾 12 行空行裁掉 → `scrollBack 12 → 0`，屏幕内容整体上移 12 行。
2. **过期裁剪许可**。`_widthResizePending` 在连接时（80→55 列）置位，但之后每帧都走
   `lines.length <= viewHeight` 提前返回、没被消费；等菜单撑高缓冲时它突然生效 —— 这就是第 1 条误裁的直接扳机。
3. **裁剪同时把光标绝对行改错**。xterm 的 `cursorY` 是相对视口的：裁剪 12 行后 `scrollBack 12 → 0`
   而 `cursorY` 不变，光标绝对行从 23 掉到 11；收键盘重建时按错误位置恢复光标，
   zsh 随后的 `ESC[J` 正好从第 11 行擦到屏幕底部 —— `nonEmpty 18 → 9`，MOTD 尾部真丢。

### 22.2 修复

| 文件 | 改动 |
|---|---|
| `lib/terminal/terminal_reflow.dart` | 移除"视觉锚点"（不再补行钉住视口起点），高度变化一律**贴底**：变高露出更多历史、内容贴顶、空白只在末尾（原版 `UnicodeTranscript.resize` 的 `mScreenFirstRow -= N` 语义） |
| `lib/terminal/terminal_reflow.dart` | 新增 `_widthResizePending` + `takeWidthResizePermit()`：裁剪许可只发给**宽度变化（转屏）**后的那次布局 |
| `lib/terminal/terminal_page.dart` | `_trimTrailingBlankLines`：许可在**任何提前返回之前**消费；主屏无许可直接 `return 0` |
| `lib/main.dart` | 新增 `--dart-define=SEMANTICS=true` 诊断开关（`ensureSemantics()`），让 `uiautomator dump` 能看到控件文本，替代像素盲点 |
| `tools/ui_dump.py` | 语义树列节点 / 按文本精确点击（`wm size` 有 override 时 1:1，不套 4/3） |

### 22.3 真机验收（2010，`PTY_TRACE` + `SEMANTICS` 构建，设备 `d36b8b5d`）

三步极限快速复现（`input tap` 连续脚本，间隔 60~350ms）：

| 检查 | 判据 | 结果 |
|---|---|---|
| 内容不丢 | `nonEmpty` 恒定 | 18 → 18（修复前 18 → 9） |
| 不误裁 | `trimmed` | 全程 **0**（修复前 12） |
| 视口贴顶 | `scrollBack` | 0，内容 `range=0..23` 贴顶 |
| 内容完整 | `chars/nowrapHash` | `641 → 641`、`intact=true` |
| 自动落回 | 截图 | 收键盘后 MOTD 从 Welcome 到 Last login 全可见，无需滚动 |
| 弹收键盘 | 截图 | 一轮 29↔52 行往返后内容仍完整、贴顶 |
| 转屏 | `reflow cols=55->116 / 116->55` | `intact=true`，横竖屏内容完整、首行不被切 |

正式包 **2011**（无诊断开关）已安装到真机。

