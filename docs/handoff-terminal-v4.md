# 新会话交接：终端键盘/尺寸几何 + 转屏 reflow（v5）

> **代码已回退到 `df7281e`**（用户指定），工作区干净；文档保留并在其上修订。
> 代码工作树：`D:\dev\wt-rotate`，分支 `fix/terminal-v2` @ **`df7281e`**。
> 真机 `d36b8b5d` 已装 **build 3148 = `df7281e` 打出来的包**（用户要求直接看这一版）。
> **代码工作权归新会话**；外部 agent/人不得改工作树、不得构建、不得装设备。

---

## 0. 五条验收（唯一口径）

1. **进终端**：提示符只出现一次；启动体感不慢于现状。
2. **弹键盘**（点终端 / Hacker's Keyboard 键）：不双弹；键位条下面无空条；键位条**平滑跟手**不瞬移。
3. **转屏往返**：内容不丢；只多一个提示符；**历史内容按新列宽 reflow（横向填满，右侧不留白）**。
4. **键盘弹着转屏**：键盘不消失、键位条不错位、内容不丢、仍然只多一个提示符。
5. **退出**：返回→确认→主界面 **≤50ms**。

---

## 1. 不变量（冲突一律以此为准）

| 量 | 规则 |
|---|---|
| **resize 次数** | 一次用户动作 = **1 次 resize / 最多 1 个 window-change**；转屏、键盘显/隐同理 |
| **grid** | `grid.cols/rows` 必须严格等于 PTY 的 `cols/rows` |
| **内容完整性** | 转屏/reflow 后：`chars` 相等 **且 `nowrapHash` 相等**（去换行字符序列哈希）；**含换行 `hash` 会变，不作判据** |
| **键盘几何** | 布局高度 = 整屏 − **键盘终值**，第一帧即终值；动画中间帧不改布局 |
| **备用屏** | alt buffer（全屏程序）**不 reflow**，也不搬内容 |
| **退化尺寸** | `<20` 列 / `<5` 行忽略 |

---

## 2. 当前真实状态

| 项 | 值 |
|---|---|
| 代码工作树 | `D:\dev\wt-rotate`，`fix/terminal-v2` @ **`df7281e`**，工作区**干净** |
| 真机 `d36b8b5d` | **build 3148**（= `df7281e` 的包；本轮"修前"对照基线） |
| 模拟器 `emulator-5554` | build **3134**（旧实验版，可随时覆盖） |
| 归档分支（禁止捡回/合并） | `save/terminal-v2-cc26537`、`fix/rotate-reflow`（`93a5b27`） |
| 已作废的中间版本 | `75c2e2b`、`e675f18`（v4 + 位移）→ 用户判定**所有新会话均未解决**，全部弃用 |

协作纪律：不用 subagent 改代码；不 `git push`；不碰原版 `com.sonelli.juicessh`；不 `flutter clean`；
**必须中文思考、中文回复**（`AGENTS.md` 第 0 条）。

---

## 3. 已确认根因：键盘/尺寸（反编译实证）

- 原版 `TerminalEmulatorActivity` = `adjustResize` + **`targetSdk=29`** → Android 给 **legacy insets（键盘一次到位）**；
  `TerminalView.onSizeChanged → updateSize → PTY resize`，**无防抖**。原版"不重复画提示符"是系统行为。
- Flutter 即使 `targetSdk=29` 也把 `viewInsets` **逐帧插值**（实测 `14.5 → 144.8 → … → 336.0 → 312.4`）→ **布局只能用终值**。
- 基线病灶：`Scaffold` 默认 `resizeToAvoidBottomInset: true` → body 逐帧变高变矮 → 每帧 resize → 提示符多次重画。
- 详见 [original-juicessh-terminal-findings.md](original-juicessh-terminal-findings.md)。

---

## 4. 已确认根因：原版到底怎么"重排"（本轮新结论，权威）

**入口**：`UnicodeTranscript.resize(columns, rows, colorScheme)`。

1. **列数不变**：只调整行数（滚出/补行），**不碰字符**。
2. **列数变化**：该函数**直接返回 `false`**（它不负责重排），调用方据此走**慢速重建路径**：
   - `snapshot()` 取出**文本 + 颜色**（文本流 + 每字符颜色/属性，不是逐 cell 搬运）；
   - 用新尺寸**新建** transcript；
   - **逐字符 `emit(ch, color)` 重放**——重放走正常写入路径，**按新列宽自然折行**。
3. **环形缓冲不是元凶**：xterm 的 `clear()` 与 `push()` 行为正确；
   `replaceWith` 里那行多余循环只是**无害的重复 drop**。

**结论**：原版的"reflow"= **快照文本+颜色 → 按新尺寸重建 → 逐字符重放**。
我们"快照 → 改尺寸 → 重建"结构同源，**但重建没有走"按新列宽重新写入"这一步**，
所以才会"51 列维持原样、右侧空一片"。用户看到的"横屏填满"是**真实行为**——
旧说法"原版不 reflow"**作废**。

### 4.1 要实现的（照原版模型）

```
1. columns 未变 → 只改 rows（截断/补空行），不动字符            ← 与 UnicodeTranscript.resize 一致
2. columns 改变 →
   a. snapshot：按逻辑行（isWrapped 合并）取 文本 + 每字符颜色/属性
   b. 新建按新 cols 的空缓冲
   c. 逐字符重放（等价原版 emit(ch, color)），由写入路径按新列宽折行
   d. 光标：按"重排前绝对字符偏移 = 重排后绝对字符偏移"映射
   e. 视口：保持贴底（scrollOffset==0 不作为证据）
3. alt buffer 不重排
4. 校验：chars 相等 + nowrapHash 相等
5. 性能：只在宽度真变时做；万行 scrollback 需一帧内完成，必要时只重排可见区 + 一屏余量
6. 打点：REFLOW reflow cols=51->184 logical=… physical=… chars=… nowrapHash=…
```

**与 `AGENTS.md` 第 4 条的关系**：第 4 条禁的是 **xterm 自带 `Buffer.resize`/`replaceWith`**，
**自研"快照→重建→重放"正是规则要求的做法**，不冲突。

---

## 5. 待办（按优先级）

1. **按 §4.1 实现转屏 reflow**（最高优先）。
2. 键盘/几何：终值几何、1 次 resize、键位条与终端同盒、平滑跟手。
3. 五条验收全跑（§6）：真机以 3148（`df7281e`）为"修前"对照，模拟器负责截图。
4. 新版本构建号 **> 3148**。
5. 完成后提交（中文 message，不 push）。

---

## 6. 验收口径（唯一版本）

```powershell
$adb='D:\dev\android-sdk\platform-tools\adb.exe'
$env:JAVA_HOME='D:\dev\jdk17'; $env:ANDROID_HOME='D:\dev\android-sdk'
$env:Path="D:\dev\flutter\bin;D:\dev\jdk17\bin;$env:Path"
flutter build apk --release --build-number 3149 --dart-define=REFLOW_DIAG=true
& $adb -s d36b8b5d install -r -d build\app\outputs\flutter-apk\app-release.apk
& $adb -s d36b8b5d logcat -d -s flutter | Select-String REFLOW
```

| 项 | 通过标准 |
|---|---|
| 启动 | `windowChanges=0`；`shell opened` 同机 A/B 不慢于 3148；`chars` 只增长一份 |
| 弹键盘 | `applied+1`、`windowChanges+1`、`kbdshow n=1`；键位条下沿 == 键盘上沿（截图取色） |
| 收键盘 | `windowChanges+1` |
| 转屏往返 | 各 `+1`、`grid==pty`、`chars` 相等、`nowrapHash` 相等 |
| **转屏 reflow** | 51 列 banner → 横屏后填满新列宽（截图右侧无空白）；`chars`/`nowrapHash` 相等；alt buffer 未重排 |
| 键盘弹着转屏 | 键盘不消失、键位条不错位、`windowChanges+1`、内容不丢 |
| 退出 | `dismiss → home_frame ≤50ms` |

设备能力：真机终端页 `screencap` 全黑（原版同样黑）→ 视觉验证走**模拟器**；
模拟器 `input tap` 有 ~70px 向上偏移，`input swipe x y x y 120` 更可靠；
本地夹具 `python tools/_sshd.py 2222`（`juice`/`juice`，打印 `>>> WINDOW-CHANGE #N`），模拟器走 `10.0.2.2:2222`。

---

## 7. 已验证 / 未验证

- **当前基线**：真机 3148 = `df7281e`，**未做任何修复**，作为"修前"对照。
- **未验证**：reflow（未实现）、键盘几何（v4 已作废）、键盘弹着转屏、平台层 `TextInput.show` 次数、退出耗时。
- 历史数字（一次动作 1 WC、启动 0 WC 等）来自**已作废的中间版本**，只能参考，不能当结论。
