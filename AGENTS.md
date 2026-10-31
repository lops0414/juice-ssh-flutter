# 工程硬规则（所有 agent / 人都必须遵守）

本文件是**不可协商的红线**。与它冲突的"优化"一律回退。

## 0. 语言：必须中文

- **思考过程必须用中文**（内部分析、推理、查证、权衡，全程中文）。
- **回复用户必须用中文**（包括结论、证据、报错说明、计划、交接文档正文）。
- 例外仅限：代码标识符、命令、文件路径、日志原文、第三方术语（如 `window-change`、`targetSdk`），
  这些保持原样，不要强行翻译。
- 提交信息（commit message）用中文；文档正文用中文。若引用英文原文证据，用引用块保留原样并附中文解释。

## 1. 启动速度：禁止任何人为启动延迟

- **禁止**在建连/建 shell/首帧渲染之前 `await` 布局稳定、防抖窗口、动画结束、超时兜底等任何等待。
  典型违规：`await terminal.waitForFirstSettle(timeout: 1200ms)` 之后再建 SSH 通道。
- 需要最终尺寸时，**用缓存/预测值立即开跑**（上一次稳定后的 `cols/rows`、屏幕高度 − 键位条 − 缓存键盘高度），
  预测不准时最多补 **1 次** window-change，不允许为此推迟建连。
- 任何"为了稳妥先等一会儿"的写法都视为 bug，评审时直接打回。
- 度量口径：**点连接 → 出现提示符**的毫秒数，改动前后必须给出对比，变慢即回退。

## 2. 转屏与键盘：只有两种状态，且"开始就跳"

- **尺寸调整中**：不动网格/缓冲/PTY（宽度变化的转屏期间尤其如此）。
- **尺寸调整完成**：只应用一次。
- 键盘弹出/收起属于"宽度不变"的尺寸变化：**动画一开始的那一帧就用终值跳到位**（不等待动画结束、不做过渡动画）；
  之后动画走到终值时必须幂等（结果相同 → 什么都不做）。
- 一次用户动作只允许 **1 次** resize、最多 **1 个** window-change；转屏同理。
  出现"重复提示符"就是多次 SIGWINCH 的指纹。
- 键盘动画期间终端视图的几何（`dy`/高度/网格）**必须恒定**；不允许"抬升再回落"。
  注意：`scrollOffset == 0` **不能**作为"没有跳动"的证据。

## 3. 尺寸必须恒等

- 发给 PTY 的 `cols/rows` **必须严格等于**当前可见网格的 `cols/rows`。
  排查时把两者打在同一行：`grid=51x24 pty=51x24`。
- 忽略退化尺寸（`<20` 列、`<5` 行）。

## 4. 内容零丢失

- 转屏/改尺寸后逐字符零丢失；scrollback 写满绕回、转屏时远端正在输出、内容在光标下方，都必须保持。
- 不要依赖 xterm 自带的 `Buffer.resize` 重排（`replaceWith` 在环形缓冲上有行序错位与 null 洞的已知缺陷）。
  现有实现：`reflowEnabled: false` + 自己"快照 → 改尺寸 → 重建"（`BufferLine.copyFrom` + `clear()/pushAll` + CUP 还原光标）。
- 禁止在渲染对象的 `performLayout` 中同步 `notifyListeners()`（会触发 `mutated in its own performLayout`），推到微任务之后。

## 5. 一次动作一次键盘

- 一次用户动作（进入终端、点击屏幕、用 Hacker's Keyboard 触发）只允许 **1 次** `TextInput.show()`。
- 用 `dumpsys input_method` 的 `mInputShown` / `mIsInputViewShown` / `mServedInputConnection` 作证据，不接受"看起来弹了"。

## 6. 退出必须立即

- 返回确认对话框点「否」/「是」后**先 `Navigator.pop`**，会话清理放 `pop` 之后（`unawaited`），
  不得在 `pop` 之前 `await` 清理。验收：点按 → 主界面首帧 ≤ 50 ms（`dismiss t=no` → `home_frame`）。

## 7. 证据纪律

- 任何"修好了"的结论必须附**可数证据**：次数、尺寸、毫秒数、逐帧序列、日志摘录、截图。
- 禁止用间接指标代替目标指标（例：用 `scrollOffset == 0` 证明没有视觉跳动）。
- 未在真机验证的结论必须标注**未验证**，不得表述为已修复。

## 8. worktree 构建纪律（血泪）

- **不要在 worktree 里跑 `flutter clean`**。它会删掉 `.flutter-plugins-dependencies`，而本机 `flutter pub get`
  因未开 Windows Developer Mode（symlink 支持）会失败 → 插件清单缺失 → App 启动即
  `MissingPluginException(No implementation found for method getDatabasesPath on channel com.tekartik.sqflite)` 白屏。
  救急办法：从主仓 `D:\contribute\juice-ssh-flutter` 复制 `.flutter-plugins-dependencies` 与
  `.dart_tool\package_config.json` 到 worktree，再 `flutter build`。
- **`android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java`（及 `.bak`）绝不能提交**，
  它会出现在源码目录；每次构建后删掉或加进 `.gitignore`。残留会顶掉 Gradle 生成的注册类 → 同样白屏崩溃。
- 独立 worktree 缺 `android/key.properties` 与 `android/app/juice-release.jks` 时会变成 debug 签名，
  覆盖安装会 `INSTALL_FAILED_UPDATE_INCOMPATIBLE`；从主仓只读拷贝、不要提交。
- 截图能力取决于**输入法**，不是设备：
  - **用 ColorOS 安全键盘（`com.oplus.securitykeyboard`）时**，`adb screencap` 抓终端页**全黑**（约 26 KB）——
    安全键盘窗口带 `FLAG_SECURE`，与被截应用无关（2026-10-31 实测 3172）。
  - **用普通输入法（Sogou 等）时，真机终端页可正常截屏**，键盘弹起也一样
    （2026-10-31 实测 3175：502,734 B，终端 + 键位条 + 键盘同框）。
  - 判据：`dumpsys input_method | grep mCurId` 看当前输入法；`inputType=0x80091`
    （含 `TYPE_TEXT_VARIATION_VISIBLE_PASSWORD`）时必被切安全键盘，见 `third_party/xterm/PATCH.md`。
- **坐标空间陷阱**：`adb shell input tap` 用**物理像素**（1440×3168），而 `uiautomator dump` / `screencap`
  输出是 **0.75×**（1080×2376）。换算 `物理 = dump × 4/3`。按 dump 坐标直接点会点错控件
  （实测：点键位条 ⌨ 变成点终端，误判为“命中区与绘制区不一致”）。
