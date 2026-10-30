# 终端几何 v4 实施计划（从 `bfaa3e9` 重做）

> 状态：**代码已回退到 `bfaa3e9`**（工作树 `D:\dev\wt-rotate`，分支 `fix/terminal-v2`，干净）。
> 所有 v2/v3 尝试已归档在分支 `save/terminal-v2-cc26537`，**不要再捡回来**。
> 用户明确要求：**不再用 subagent**，并且**键位条不要单独悬浮**，要和终端合并成同一个盒子。

## 用户提的五条验收

1. 进终端：提示符只出现一次；启动体感不慢于现状。
2. 弹键盘（点终端 / Hacker's Keyboard 键）：不双弹；键位条下面**不能有空条**。
3. 转屏（横→竖、竖→横）：内容不丢；只多一个提示符。
4. **键盘弹着转屏**（从未验证过，必须测）。
5. 退出：返回→确认→回主界面 **≤50ms**。

## 已确认的根因（不要重复调研）

- 原版 `TerminalEmulatorActivity` 是 `adjustResize` + `targetSdk=29`，Android 给 legacy insets
  （键盘高度一次到位）；`TerminalView.onSizeChanged → updateSize → PTY resize`，没有防抖。
  详见 `docs/original-juicessh-terminal-findings.md`。
- Flutter 即使 targetSdk 29 也会把 insets 逐帧插值，所以**几何必须只用终值**。
- 旧代码的问题链：`Scaffold` 默认 `resizeToAvoidBottomInset: true` → body 逐帧变高 →
  `LayoutBuilder` 逐帧改变终端盒子 → xterm 每帧 resize → 每帧一个 `window-change` → 提示符被重画多次。

## v4 实现（最小改动，锚点已给）

文件：`lib/terminal/terminal_page.dart`

1. **`Scaffold`（约 1042 行）加 `resizeToAvoidBottomInset: false`**，让 body 不再跟随 insets 动画。
2. **body 高度改成"终值几何"**：在 `body: Stack(...)`（约 1079 行）外面套一层
   ```
   LayoutBuilder(builder: (context, c) => SizedBox(
       height: c.maxHeight - _imeFinal,   // 键盘终值，见第 3 点
       child: Stack(...)))                 // 原来的 Stack 整体搬进来
   ```
   → 盒子在第一帧就跳到终值，终端内容立即重排；**键位条本来就在这个 Column 里**（约 1081 行），
   所以它和终端一起移动，天然合并、天然不留空条（这正是用户这次要的形态）。
3. **键盘终值 `_imeFinal` 的来源**（关键，别再用"峰值"）：
   - 持久化键：`terminal:ime_h_x10_portrait` / `terminal:ime_h_x10_landscape`（0.1dp 整数）；
   - 弹出：`viewInsets.bottom > 0` 的第一帧就用**缓存值**（没有缓存才用当帧值）；
   - 动画期间用一个 `_imeSeenMax = max(_imeSeenMax, raw)` 只做记录，
     在 insets 回落到 `<20dp` 时按 0 处理并结束本次动作；
   - 键盘收起：`_imeFinal = 0`，同时把 `_imeSeenMax` 四舍五入写回缓存。
4. **一次动作只结算一次**：`_imeFinal` 只在 0↔正 的跃迁时变，动画中间帧不改它 → 盒子不变 →
   `LayoutBuilder` 不再触发 → 天然 1 次 resize / 1 个 `window-change`。
5. **启动 0 次**：进终端默认会弹键盘，用缓存值在首帧就定几何；没有缓存时允许"先建 shell、
   首帧补 1 次"，**不允许**为此 `await` 任何东西（AGENTS 第 1 条）。
6. **零丢失**：沿用基底已有的 `reflowEnabled: false` + 自定义重建（不要动），转屏后核对
   `chars/hash` 一致。
7. **退出 ≤50ms**：确认框点「是/否」后先 `Navigator.pop`，会话清理 `unawaited` 放后面（AGENTS 第 6 条）。

## 验证脚本（改完照做，全部要可数证据）

```powershell
$adb='D:\dev\android-sdk\platform-tools\adb.exe'
# 安装：flutter build apk --release --build-number 313x --dart-define=REFLOW_DIAG=true
& $adb -s d36b8b5d install -r build\app\outputs\flutter-apk\app-release.apk
# 日志
& $adb -s d36b8b5d logcat -d -s flutter | Select-String REFLOW
```

| 验收 | 证据 |
|---|---|
| 启动 | `shell opened +NNNms`、`windowChanges=0`、提示符只出现一次（`chars` 只增长一份） |
| 弹键盘 | `applied/gridResize` +1、`windowChanges` +1、`kbdshow n=1`、键位条下沿 == 键盘上沿（截图取色） |
| 收键盘 | `windowChanges` +1 |
| 转屏往返 | 各 +1、`grid==pty`、`chars/hash` 不变 |
| 键盘弹着转屏 | 同上，且键盘不消失、键位条不错位 |
| 退出 | `dismiss t=no` → `home_frame` ≤50ms |

## 环境坑

- **不要 `flutter clean`**；`GeneratedPluginRegistrant.java` 构建后删除、不提交。
- **真机终端页 `adb screencap` 全黑**（键盘弹出时）；模拟器可以截图 → 视觉类验证走模拟器。
- 模拟器 tap 有 ~70px 系统性偏移；`input swipe x y x y 120` 比 `input tap` 可靠。
- 本地 SSH 夹具：`tools/_sshd.py 2222`（`juice`/`juice`），模拟器走 `10.0.2.2:2222`，
  会打印 `>>> WINDOW-CHANGE #N`，这是"发了几个 SIGWINCH"的客观计数。
