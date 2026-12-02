# 交接：zsh Tab 候选后「收键盘 → 整屏文字离奇消失」

> 写于 2026-12-02 18:30。给下一个会话用，读完这一篇就能接手。
>
> **2026-12-02 20:50 更新：已修复并在真机验证通过（versionCode 2010/2011）。**
> 本文第 3 节的"视觉锚点"方案是**错误方向**，已被用户否决并移除；真正的根因链与修法
> 见 [`docs/STATE.md`](STATE.md) 第 22 节。下面保留原文作为排查记录，凡与 STATE.md 冲突处，
> 以 STATE.md 为准。
>
> 一句话结论：高度变化一律**贴底**（变高露出更多历史、内容贴顶、空白只在末尾），
> 不补锚点；裁剪尾部空行只允许发生在**宽度变化（转屏）**之后，且许可必须在任何提前返回之前消费。

---

## 0. 一句话现状

根因已定位、代码已改、单测已绿（39 条全过），但**修复版从未成功装到手机上验证过**。
手机上现在装的是**带缺陷的中间版本（versionCode 2005）**，所以用户「实测未修复」是预期内的 ——
真正的修复（2006）在构建时被用户中断，磁盘上也没有产物。

---

## 1. 现象与复现

**现象**：进入终端 → 连按 Tab 弹出 zsh 补全候选 → 按 Esc 取消候选 → 立刻点键位条上的
⌨ 图标收起输入法（三步间隔必须很短，慢了不容易复现）→ 屏幕上的 MOTD / 提示符**大片消失**。

**环境**：目标服务器默认 shell 是 `zsh`（`pi@192.168.3.3`）。手机通过 adb 连接。

**素材**：
- `screenshots/record1.mp4`（约 620 帧）、`screenshots/record2.mp4`（约 220 帧，1080×2376）
- 关键帧：record2 第 150（正常，有候选列表）→ **163–165（约 3.26 s 内容骤降）** → 190 后部分恢复
- 已导出可复用的对照图：`screenshots/cmp_1.png`（消失前）、`cmp_2.png`（第 165 帧，空白）、
  `cmp_3.png`（第 200 帧，内容回来一部分）

**抽帧命令**（ffmpeg 在 `tools/` 或系统 PATH 里）：

```bash
cd screenshots
ffprobe -v error -show_entries stream=width,height,nb_frames -of default=nw=1 record2.mp4
ffmpeg -v error -i record2.mp4 -vf "select='eq(n\,150)+eq(n\,165)+eq(n\,200)'" -vsync 0 -y cmp_%d.png
```

亮度骤降定位（快速找"内容没了"的那一帧）：

```bash
ffmpeg -v error -i record2.mp4 -vf "crop=872:1200:0:230,scale=87:120,format=gray" \
  -f rawvideo -pix_fmt gray -y t.raw
python -c "
d=open('t.raw','rb').read(); N=87*120
for i in range(len(d)//N):
    b=d[i*N:(i+1)*N]; print(i+1, sum(1 for x in b if x>120))
"
```

---

## 2. 根因（已用真机字节级日志证实）

一句话：**收键盘时屏幕变高，我们的视口起点跟着变了，而 zsh 是按"SIGWINCH 之前记下的屏幕行号"
做绝对定位重绘的，于是它的 `ESC[J` 擦在了真实内容上。**

三段证据，逐层推进：

### 2.1 原版 JuiceSSH 不计较这个（"抄标答"的依据）

`.research/juicessh-orig/smali/jackpal/androidterm/emulatorview/UnicodeTranscript.smali`
的 `resize`（约 1784–2062 行）：**屏幕变高时只移动视口起点（`mScreenTop`）向下、
在底部补空白行，屏幕内容与光标位置一律不动**，不做任何重排。
`TranscriptScreen.fastResize`（约 1014–1120 行）同理 —— 纯高度变化走"加/删尾行"的快路径。

对照：`third_party/xterm/lib/src/core/buffer/buffer.dart:83` 把视口定义成
`scrollBack = lines.length - viewHeight`，也就是"屏幕 = 缓冲区最后 N 行"。
**屏幕一变高，`scrollBack` 自动变小 → 回滚内容被拉进视口 → 整屏内容在屏幕上跳了一大截。**
这就是与原版的语义差异。

### 2.2 真机日志（PTY_TRACE 构建，2026-12-02 18:24）

```
geom[] cols=.. rows=50 lines=62 scrollBack=12 ...     ← 补行生效，视口起点仍 12（对）
geom[] cols=.. rows=50 lines=62 scrollBack=12 ...     ← 同尺寸又跑一遍布局
geom[] cols=.. rows=50 lines=50 trimmed=12 scrollBack=0 ← 裁剪把 12 行锚点全删了
   → 视口起点 12 → 0，屏幕上内容整体跳了 12 行
   → 随后 zsh 发 `\r\r\e[J`，按它自己记的行号擦屏，nonEmpty 18 → 9（MOTD 尾部被擦掉）
```

结论：**修复方向（保住视口起点）是对的，但第一次实现把"底部锚点"做成"只用一次、用完即清"，
第二次布局又把锚点裁了。** 这就是 2005 版实测仍失败的原因。

### 2.3 为什么"内容后来还能回来一点"

record2 第 190 帧后内容部分恢复 → 说明**不是 buffer 被清空**，而是"内容还在、视口位置错了"，
后续 zsh 再次重绘时补回了一部分。所以判据必须区分三件事（日志里的 `nonEmpty / range / pixels / max`）：

| 现象 | nonEmpty | pixels vs max |
|---|---|---|
| 内容真丢 | 变小 | — |
| 内容还在但被滚出视口 | 不变 | `pixels != max` |
| 内容在视口内但没画出来 | 不变 | 相等 |

---

## 3. 已做的修改（当前工作区，未提交）

分支 `main`（`fix/terminal-v2` 已于本轮合入，merge commit `148d875`，零冲突）。
`git status` 有 7 改 3 新增，全部**未提交**。

### 3.1 修复主体

**`lib/terminal/terminal_reflow.dart`**（`TerminalReflow.rebuild`，约 241 行起）
纯高度变高时，把缓冲区末尾补空行补到 **`视口起点 = lines.length - viewHeight` 与变高前完全相等**：

```dart
final grew = newRows - snapshot.rows;
final scrollBackBefore = math.max(0, snapshot.lines.length - snapshot.rows);
final anchorTarget =
    (grew > 0 && newCols == snapshot.cols) ? scrollBackBefore + newRows : out.length;
final keepBottom = math.max(0, anchorTarget - out.length);
// 补 keepBottom 个空 BufferLine
```

要点：**不能只按"变高了几行"补**。前面的"至少一屏"补行会改变 `out.length`，
直接加 `grew` 会把起点推到 `scrollBackBefore` 之外（实测 20 行内容 / 17 行屏：起点 3 → 13）。
只对**纯高度变化**生效，转屏（列数也变）必须整屏重排。
补出来的行数通过 `TerminalReflowStats.bottomPad` → `ReflowingTerminal.lastBottomPad` 暴露给页面层。

**`lib/terminal/terminal_page.dart`**（`_trimTrailingBlankLines`，约 704 行）
`lastBottomPad > 0` 时**这一轮完全不裁**（`return 0`），且**不清零**。
备用屏（alt buffer）不走这条，仍然强制裁到正好一屏（htop/vim 的滚动条问题，见 3.3）。

### 3.2 诊断设施（构建期开关，进包后是零开销）

- **`lib/terminal/pty_trace.dart`**（新增）：`--dart-define=PTY_TRACE=true` 时，
  把入站 PTY 字节块、`RESIZE[pty]`、以及布局几何打进 `logcat`（tag `flutter`，前缀 `PTYTRACE`）。
- `lib/terminal/terminal_page.dart` 的 `_traceGeometry()`：一行内打出
  `cols/rows/lines/trimmed/nonEmpty/range/cursor/scrollBack/pixels/max/stuck/alt` —— **这就是判据**。
- `lib/terminal/reflow_diag.dart`：`ReflowDiag.log` 改成 `REFLOW_DIAG` 与 `PTY_TRACE` 任一开启都打印；
  `_measure`（chars/hash 逐字符度量）同理，走编译期常量，防止 release 里白跑。

抓日志：

```bash
adb logcat -c && adb logcat -s flutter | grep PTYTRACE
```

### 3.3 顺带保留的既有逻辑（别改坏）

`_trimTrailingBlankLines` 里 alt buffer 那段必须保留：备用屏**必须正好一屏**，
否则 xterm 内层 `Scrollable` 的 `maxScrollExtent > 0`，用户能上下拖（历史 bug：
"htop 不能滑动（很好），但一旋转到横屏又能滑了"）。根因在 `buffer.dart:437-477` 的缩容分支
先 `_cursorY--` 而不是 `lines.pop()`。

### 3.4 测试（新增 2 个文件，39 条全过）

- **`test/terminal/height_resize_anchor_test.dart`**：锚点不变量。核心断言：
  20 行内容 / 17 行屏 → `scrollBack == 3`；变高到 30 行后 **起点仍必须是 3**，总行数 33。
  这条在修复前是失败的（起点掉到 0），**是本次回归的第一道闸**。
- **`test/terminal/zsh_tab_escape_reflow_test.dart`**：端到端复现 zsh 序列
  （Tab 候选 → Esc → `\r\r\e[J` → 逐帧 resize 动画），断言内容逐字符不变。

跑法：

```powershell
Set-Location D:\contribute\juice-ssh-flutter
& "D:\dev\flutter\bin\flutter.bat" test test\terminal test\xterm_rotate_refow_test.dart
```

---

## 4. 必须知道的当前状态（别踩）

| 项 | 状态 |
|---|---|
| 手机上的包 | **versionCode 2005**，18:21 安装 —— 这是"一次性锚点"的**缺陷版**，实测失败属正常 |
| 磁盘上的 APK | `build/app/outputs/flutter-apk/app-release.apk`，18:20，**也是 2005**（旧代码） |
| 2006 构建 | 已启动，被用户中断，**无产物**。当前代码 → 必须重新构建 |
| 手机连接配置 | 中途因签名不匹配卸载重装过一次，**原连接配置（192.168.3.3）已丢**，需要重新添加 |
| 签名 | 现在是 **release 签名**（`android/key.properties` 已恢复原状，未删）。不要再动它 |

> 历史坑：手机原装包是**另一台机器生成的 debug key** 签的，本机没有私钥，
> 无法覆盖升级 → 当时卸载重装，代价是连接配置丢失。**现在装的是自己的 release 签名，
> 后续可以直接 `adb install -r`。**

---

## 5. 下一步（按顺序做）

### 5.1 先补一个安全阀（建议，5 分钟）

当前 `keepBottom > 0 → return 0` 是**永久跳过裁剪**。锚点空行会一直留到下一次 resize。
风险：长时间运行后尾部空白行缓慢累积（`lines.length` 持续增长，回滚缓冲被挤占）。
建议改成"锚点有效期内跳过，且仅当锚点行数没被远端写掉"：

- 记录 `lastBottomPad` 的时间戳 / 或在下一次**写入**（`_handleTerminalOutput` 写入新字节）时把它归零；
- 归零后第一帧裁剪可以正常执行（那时 zsh 的重绘已经落在锚点行上了）。

判据：修完仍要保证 `height_resize_anchor_test.dart` 全绿，且"连按 Tab → Esc → 收键盘"三步
在真机上不丢内容。

### 5.2 重新构建（**注意三个坑**）

```powershell
# 坑 1：Flutter 引擎 ABI jar 从 storage.googleapis.com 拉，本机网络会被重置。
#       临时指向官方中国镜像 —— 同样是**本机绕法**，不是项目配置，别写进仓库。
$env:FLUTTER_STORAGE_BASE_URL = "https://storage.flutter-io.cn"

# 坑 2：GeneratedPluginRegistrant.java 会被 pub/build 重新生成，里面带 integration_test
#       （dev_dependency），直接编会失败；删整个文件又会白屏（插件全没注册）。
#       正确做法：剔除那一段注册代码
Set-Location D:\contribute\juice-ssh-flutter
python tools/fix_plugin_registrant.py
# 校验：应该是 0 个 integration_test、若干 getPlugins().add
grep -c integration_test android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java

# 坑 3：versionCode 必须 > 已装的 2005，否则 adb install 报降级失败
& "D:\dev\flutter\bin\flutter.bat" build apk --release `
    --dart-define=PTY_TRACE=true --no-pub --build-number=2006 `
    2>&1 | Tee-Object -FilePath build_trace.log
```

**关于构建源**：`android/` 下那三处改动（`settings.gradle.kts` / `build.gradle.kts` 前置阿里云仓库、
`gradle.properties` 收短 HTTP 超时）是**为了绕过当前这台机器网络不通而临时加的**，
**不属于本次修复，也不该提交进仓库**。项目本身依赖标准的 `google()/mavenCentral()/gradlePluginPortal()`。

所以顺序是：

1. 先用它们把包装出来（否则本机构建会卡在「socket 已建连但永远读不到响应头」或 TLS 中断）；
2. 提交时只提交 `lib/`、`test/`、`tools/`、`docs/`，**把 `android/` 这三处还原**：

```bash
git checkout -- android/build.gradle.kts android/settings.gradle.kts android/gradle.properties
```

3. 如果下一个会话换到网络正常的机器，直接跳过这三处改动即可，不要预先加镜像。

### 5.3 装 + 验证

```bash
export PATH="/d/dev/android-sdk/platform-tools:$PATH"
adb install -r build/app/outputs/flutter-apk/app-release.apk
adb shell am start -W -n com.juicessh.juice_ssh_flutter/.MainActivity
```

**若连接配置还在**（`192.168.3.3`），直接连；不在就重建一条。
然后按第 1 节的三步复现，同时抓日志：

```bash
adb logcat -c && adb logcat -s flutter | grep PTYTRACE
```

**判据**（对照第 2.2 节那段日志）：
- 收键盘那一次 resize 之后，`scrollBack` **必须保持不变**，`trimmed` 必须是 `0`；
- 之后 zsh 的 `\e[J` 前面那段 `geom` 里 `nonEmpty` **不能下降**；
- 若 `scrollBack` 又被裁掉 → 说明还有第三条裁剪路径，`grep -rn "_trimTrailingBlankLines\|buffer.lines.pop" lib/` 找出来。

### 5.4 通过后

1. 把 `--dart-define=PTY_TRACE=true` 去掉，构建正式包（versionCode 2007+）装回手机；
2. **先把 `android/` 那三处临时镜像还原**（见 5.2 的 `git checkout`），再提交
   `lib/`、`test/`、`tools/`、`docs/`（`docs/` 也补一条结论）；
3. 更新 `docs/STATE.md`、`docs/handoff-terminal-v4.md` 的"已知问题"段。

---

## 6. 文件清单

**新增**
```
lib/terminal/pty_trace.dart                      诊断：PTY 字节流 + 几何
test/terminal/height_resize_anchor_test.dart     锚点不变量（第一道闸）
test/terminal/zsh_tab_escape_reflow_test.dart    端到端复现
tools/fix_plugin_registrant.py                   剔除 integration_test 注册块
docs/handoff-zsh-completion-vanish.md            本篇
```

**修改**
```
lib/terminal/terminal_reflow.dart    锚点补行 + _measure 双开关
lib/terminal/terminal_page.dart      _trimTrailingBlankLines 让路 + _traceGeometry
lib/terminal/terminal_session.dart   resize 路径打点（7 行）
lib/terminal/reflow_diag.dart        PTY_TRACE 也开启度量
android/{build,settings}.gradle.kts  临时加了镜像仓库（**本机绕法，勿提交，验证后还原**）
android/gradle.properties            HTTP 超时收紧（**本机绕法，勿提交，验证后还原**）
```

**参考资料**
```
.research/juicessh-orig/smali/jackpal/androidterm/emulatorview/UnicodeTranscript.smali   resize 标答
.research/juicessh-orig/smali/jackpal/androidterm/emulatorview/TranscriptScreen.smali    fastResize
third_party/xterm/lib/src/core/buffer/buffer.dart:83                                    scrollBack 定义
docs/original-juicessh-terminal-findings.md                                             原版行为结论
docs/terminal-rotation-pitfalls.md                                                      转屏 reflow 历史坑
AGENTS.md §8                                                                            GeneratedPluginRegistrant 坑
screenshots/{record1,record2}.mp4 + cmp_*.png                                           证据素材
```

---

## 7. 一句话提醒下一个我

**别再从"渲染 / 布局 insets"方向查了** —— 那条路已经被三次实测证伪（`db8a6cf`）。

修复后的正确模型（2026-12-02 20:50 定稿，替代本文第 3 节的锚点方案）：

1. **高度变化一律贴底**：屏幕 = 缓冲区最后 `viewHeight` 行，变高时视口自然上移、顶部露出更多
   历史、空白补在末尾。原版 `UnicodeTranscript.resize` 的 `mScreenFirstRow -= N` 就是这个语义，
   用户验收口径"内容顶部对齐、第一行贴顶、空白只在末尾"也是这个意思。
   **不要**补空行把视口起点钉死 —— 那样内容会停在滚动位置，用户必须手动往上滑，验收不通过。
2. **尾部空行只在宽度变化（转屏）之后裁一次**：裁剪会让视口起点前移，远端仍按旧行号发
   `ESC[J` 就会擦在真实内容上。许可（`ReflowingTerminal.takeWidthResizePermit()`）必须在
   `_trimTrailingBlankLines` 的**任何提前返回之前**消费，否则连接时留下的许可会在菜单
   撑高缓冲区时突然生效 —— 这正是 2009 版失败的直接原因。
3. 判据仍然是 `geom[]`：`nonEmpty` 不下降、`trimmed=0`、`scrollBack` 合理（贴底后为 0）、
   `chars/nowrapHash` 前后一致。
