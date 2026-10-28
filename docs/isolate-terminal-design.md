# 终端仿真移入独立 isolate —— 设计与里程碑

> 触发原因：`tree` 这类洪峰输出时，按返回要"卡一下"。根因是 xterm 的解析
> **同步跑在 UI isolate 上**，洪峰期间事件循环被占满，输入只能排队。
> 原版 JuiceSSH 的终端解析在 Java 侧独立线程，UI 线程只负责绘制，所以能立刻打断。
> 洪峰保护（3076）只是缓解，用户要求根治：**终端仿真搬进独立 isolate，UI 只收屏幕差异**。

---

## 1. 目标

1. `tree` / `yes` 洪峰输出期间，**返回键、滑动、按键**的响应时间 < 1 帧（≤ 16 ms 排队）。
2. 屏幕内容与原实现**像素级一致**（同字体、同配色、同光标、同滚动位置）。
3. 不回退既有能力：滚动回看（scrollback）、复制、选择、旋转重排语义（`reflowEnabled: false`）、
   键盘/IME、鼠标上报（DECSET 1000/1002/1003）。

## 2. 架构

```
            ┌───────────────── UI isolate ─────────────────┐
远端 SSH ──▶│ SSH 读 socket（轻）+ 原始字节转发               │
   (轻)     │        │                                      │
            │        ▼   (SendPort: raw bytes)              │
            └────────┼──────────────────────────────────────┘
                     │
            ┌────────┴──────  Engine isolate  ──────────────┐
            │  xterm Terminal（唯一的 parser 实例）           │
            │  · write(bytes) 解析、维护 scrollback、reflow   │
            │  · 维护 cols/rows、光标、颜色、宽字符           │
            │  · 每 ~16ms 或「屏幕脏」时生成**屏幕差异**      │
            └────────┬──────────────────────────────────────┘
                     │  (ReceivePort: ScreenPatch)
            ┌────────▼──────────────────────────────────────┐
            │ UI：TerminalScreenView（自定义 painter）        │
            │  · 用 cells[] 直接画，不再跑第二次解析          │
            │  · 输入/滚动/选择 → 发命令回 engine             │
            └───────────────────────────────────────────────┘
```

### 2.1 协议（第一版，先求正确再求省）

| 方向 | 消息 | 说明 |
|---|---|---|
| UI → Engine | `init(cols, rows, maxLines)` | 建 Terminal |
| UI → Engine | `write(Uint8List)` | 远端原始字节（含 UTF-8 增量） |
| UI → Engine | `resize(cols, rows)` | 旋转/键盘 |
| UI → Engine | `scroll(delta)` / `scrollTo(line)` | 回看 |
| Engine → UI | `ScreenPatch{cols, rows, cursor, dirtyRows: Map<int, Row>}` | 只发脏行 |
| Engine → UI | `FullScreen{...}` | 初始化/尺寸变化/回看跳转 |
| UI → Engine | `requestFull()` | 需要整屏时（滚动后） |
| Engine → UI | `scrollMetrics{lines, viewportTop}` | 滚动条 |

`Row` 用 `Uint32List`（每 cell 一个打包的颜色 + `String` 文本 run）表示，
避免每个字符一个对象。

### 2.2 关键决策

* **只把解析搬走，SSH 不搬**：socket 读写很轻，留在 UI isolate；`dartssh2` 的解码
  若成为瓶颈，第二阶段再把整个 SSH 也搬走（协议不变）。
* **不做双向镜像**：UI 侧**不再持有 Terminal**，彻底消灭"两边都解析"的重复成本 ——
  这正是当前实现慢的根因（`TerminalView` 自己就是一套解析 + 绘制）。
* **滚动走查询**：scrollback 归 engine 所有；UI 滚动只发命令，拿回整屏或脏行。
  代价是滚动有 1 个往返（约 1–2 ms，可接受）。
* **复制/选择**：选择状态留在 UI（按屏幕坐标），复制时向 engine 要对应行文本。

## 3. 里程碑

| # | 内容 | 验收 |
|---|---|---|
| M1 | Engine isolate + 协议 + 无 UI 的 golden 测试（喂 ANSI 脚本，比对屏幕快照） | `flutter test` 全绿，快照与当前实现一致 |
| M2 | 自定义 `TerminalScreenView` painter（字体、配色、粗体/下划线/反显、宽字符、光标） | 与 `TerminalView` 逐像素对比截图 diff < 1% |
| M3 | 接进终端页（feature flag 双路可切），输入/滚动/选择/复制/IME 全通 | 手动用例全过 |
| M4 | 切换默认路径，删掉旧的 `TerminalView` 路径 | 无回归（旋转不丢内容、贴底、自动弹键盘） |
| M5 | 性能验收 | `tree` 洪峰中按返回：从按键到 dialog 出现 ≤ 50 ms（`dumpsys gfxinfo` + 手动计时） |

## 4. 风险

1. **像素对齐**：`TerminalView` 的字形/字距/宽字符处理是数年打磨的结果，自绘 painter
   要逐项对齐（字体 fallback、中文宽字符、Nerd Font 图标）。
2. **IME**：现在依赖 `TerminalView` 内建的隐藏输入框，自绘后要自己接：
   `TextInputConnection` + 组合串（composing）显示。
3. **滚动**：回看从"本地 ListView 滚动"变成"请求 engine"，惯性滚动（ballistic）会掉帧，
   需要本地缓存视口 + 预测滚动。
4. **洪峰期仍要丢弃**：电梯效应不变 —— isolate 解析再快也有限，保留 3076 的保尾策略作为兜底。

## 3.5 M2c 的替代方案（已执行）

原计划 M2c 是「离屏逐像素对比 xterm 的 `TerminalView`，不匹配 < 1%」。
实际推进情况：

* 离屏截图**可行**已被证明（`9dd9ca3`，`RepaintBoundary` + `runAsync(toImage)` + `rawRgba`）；
* 但把「两边渲染 + 逐像素比较 + 修 painter」交给 subagent 连续两轮都没有产出，
  第三次写出了 272 行又因未提交被判为卡住而丢弃（见 4.6 第 1 条）。

于是改为**人工在真机上看**（`ff880ca`，已装 build 3077）：

* 新增 `lib/terminal/engine/terminal_engine_demo_page.dart`，
  用 isolate 引擎渲染一段覆盖 SGR/256 色/反显/下划线/中文/树状输出的固定脚本；
* 页面里带「灌 200KB」按钮，用 `Stopwatch` 测**从点击到第一帧补丁到达**的毫秒数，
  这是"洪峰下交互响应"的指标，比像素百分比更贴近 M5 的验收目标；
* 用户肉眼判断"像不像原终端"，作为是否进入 M3 的闸门。

**没有放弃像素对比**：`test/terminal_screen_parity_test.dart`（离屏可行性那版）留在仓库里，
等 M3 之后有整块时间再补成真正的 diff 门槛。

## 4.5 xterm 4.0.0 的取 cell 接口（M2b 入口，已核对源码）

`BufferLine` **不**暴露 `BufferCell` 对象，而是填充式接口：

```dart
// lib/src/core/buffer/line.dart:64
void getCellData(int index, CellData cellData);
```

`CellData` 的字段是**裸整数**，不是解析后的颜色对象：

```dart
class CellData {
  int foreground;   // 调色板索引 / 打包后的颜色
  int background;
  int flags;        // 粗体、下划线、反显等位标志
  int content;      // 字符码位（宽字符占两个 cell，第二格通常为 0）
}
```

因此 M2b 的协议应当是「每 cell 四个 int」，由 UI 侧用 `TerminalTheme` 解析成实际颜色：

```dart
class CellSnapshot {
  final int content;   // 码位
  final int foreground; // 裸值，交给 painter 按主题解析
  final int background;
  final int flags;
}
```

这样跨 isolate 传递不产生对象膨胀（一行 = 一个 `Int32List`，按 4 个 int 一 cell 平铺），
也避免了在引擎侧解析颜色、在 UI 侧又解析一次的重复工作。

## 4.6 派发 subagent 的规矩（血泪版）

这套改造的执行方式：主会话上下文有限，实现交给 subagent，主会话只发指令、核对结果。
以下每一条都来自实际踩坑：

1. **分段提交**。agent 每完成一个可验证的小段就 `git add` + `git commit`。
   反例：一个 agent 写了 272 行测试但没提交，被判为"卡住"后回退，工作全丢。
   判活不能只看 `git log` / 已提交文件大小，**未提交改动要单独看 `git status`**。
2. **先落盘再研究**。提示词里必须写"第 1 步就把文件写出来（哪怕跑不通），第 2 步再跑"。
   否则 agent 会长时间读源码、零产出（本项目出现过两次）。
3. **给骨架**。能直接给的代码骨架（`RepaintBoundary` + `runAsync(toImage)` + `rawRgba`
   采样）就先写在提示词里，别让它自己摸索 —— 摸索是它们最容易发散的环节。
4. **限次 + 卡点回报**。给出工具调用上限（如 20–25 次）和"连续 3 次修改无进展就停下并贴
   报错原文"。没有这条，失败时你拿不到任何可诊断信息。
5. **禁止越界**。每次都显式列出不许改的文件：
   `lib/terminal/terminal_page.dart`、`lib/terminal/terminal_session.dart`、`android/`。
6. **验收命令写死**。`flutter analyze` 干净 + `flutter test` 全绿（给出当前基线项数），
   串行执行不许并发；真机安装只允许 `adb install -r` 到 `com.juicessh.juice_ssh_flutter`，
   禁止卸载、禁止装 debug 包。

## 5. 明确的取舍

这套改造是**重写终端表现层**，不是打补丁。它的价值是"交互永远优先"，代价是
M2/M3 的工作量与像素回归风险。若只是想缓解，3076 的洪峰保护已经能让返回**不再无限等待**；
本项目选择根治，因此按上面的里程碑推进。