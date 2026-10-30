# 原版 JuiceSSH 3.2.2 终端尺寸行为调查结论

> 目的：解释「为什么原版从不在启动/键盘/转屏时重复打印提示符」，并把它转成
> 我们这个 Flutter 克隆必须遵守的语义。结论来自**反编译已安装的原版 APK**（不是猜）。
>
> 调查日期：2026-10-29　设备：OnePlus 12 `d36b8b5d`（Android 15）　原版：`com.sonelli.juicessh` 3.2.2

---

## 1. 一句话结论

**原版之所以从不重复画提示符，不是因为它写了什么聪明的防抖/合并逻辑，而是因为它拿到的
键盘 insets 本来就只变一次。**

原版是 `targetSdk=29` 的原生应用，Android 对 `targetSdk < 30` 的应用走 **legacy insets**：
IME 弹出时窗口**一次性**resize 到终态，动画只是 IME 表面滑过，应用只收到**一次**
`onSizeChanged` → 一次 PTY resize。

而 Flutter（即使 `targetSdk` 也是 29）会把键盘 insets **逐帧插值**喂给 Dart 层：
我们自己的日志里能直接看到 `imeRaw=5.3 … ime=336.0` 这样的中间帧。

→ 所以"抄原版"在我们这里的正确含义是：**只用终值，永远不处理中间帧。**

---

## 2. 反编译证据链

### 2.1 原版用的就是 `adjustResize`

`AndroidManifest.xml`（apktool 解码后）：

```xml
<activity
    android:name="com.sonelli.juicessh.activities.TerminalEmulatorActivity"
    android:configChanges="mcc|mnc|locale|touchscreen|keyboard|keyboardHidden|navigation|orientation|screenLayout|uiMode|screenSize|smallestScreenSize"
    android:windowSoftInputMode="adjustResize" />
```

- `adjustResize`：键盘弹出时窗口被 resize（不是平移、不是覆盖）。
- `configChanges` 里含 `orientation|screenSize`：转屏**不会重建 Activity**，只会走一次
  `onSizeChanged`。

安装包信息：`targetSdkVersion=29`（`dumpsys package com.sonelli.juicessh` 与 manifest 一致）。

### 2.2 尺寸变化直接落到 PTY，没有任何防抖

`com/sonelli/juicessh/views/TerminalView.smali`：

```smali
.method public onSizeChanged(IIII)V
    invoke-super {p0, p1, p2, p3, p4}, Ljackpal/androidterm/emulatorview/EmulatorView;->onSizeChanged(IIII)V
    iget-object v0, p0, Lcom/sonelli/juicessh/views/TerminalView;->O:Lcom/sonelli/juicessh/views/TerminalView$OnResizeListener;
    if-eqz v0, :cond_0
    invoke-interface {v0, p1, p2, p3, p4}, Lcom/sonelli/juicessh/views/TerminalView$OnResizeListener;->a(IIII)V
    :cond_0
    return-void
.end method
```

`jackpal/androidterm/emulatorview/EmulatorView.smali`：

```smali
.method public onSizeChanged(IIII)V
    ...
    if-nez p1, :cond_0        # 会话还没建 → 记下来（mDeferInit）后返回
    iput-boolean p2, p0, ...->mDeferInit:Z
    return-void
    :cond_0
    iget-boolean p1, p0, ...->mKnownSize:Z
    if-nez p1, :cond_1
    iput-boolean p2, p0, ...->mKnownSize:Z
    invoke-direct {p0}, ...->initialize()V      # 首帧：用**当前**尺寸初始化
    goto :goto_0
    :cond_1
    const/4 p1, 0x0
    invoke-virtual {p0, p1}, ...->updateSize(Z)V # 之后每帧：updateSize(false)
    :goto_0
    ...
.end method

.method public updateSize(Z)V
    ...
    if-nez p1, :cond_0
    iget p1, ...->mVisibleWidth:I
    if-ne v0, p1, :cond_0          # 宽度没变
    iget p1, ...->mVisibleHeight:I
    if-eq v1, p1, :cond_1          # 高度也没变 → 直接返回
    :cond_0
    iput v0, ...->mVisibleWidth:I
    iput v1, ...->mVisibleHeight:I
    invoke-direct {p0, v0, v1}, ...->updateSize(II)V   # 只有"尺寸真的变了"才算
    :cond_1
    return-void
.end method
```

`TermSession.updateSize(II)` → `TerminalEmulator.updateSize(cols, rows)` → 通过
`OnResizeListener` 通知 SSH 层发 `window-change`。

**关键点**：整条链路里**没有** `postDelayed` / `Handler.sendMessageDelayed` / 防抖窗口
（`EmulatorView` 里确有 `Handler` 字段，但只用于 UI 刷新，不参与尺寸结算）。
原版就是"尺寸变一次 → PTY resize 一次"。它看起来稳，纯粹是**系统只喂它一次**。

---

## 3. Flutter 侧的差异（我们为什么会重复画）

同一台设备、同一个 IME，我们的 Flutter 应用收到的 `MediaQuery.viewInsets.bottom` 是**动画值**：

```
REFLOW layout[resize] grid=51x24 pty=51x24 dy=40.0 h=346.0 ... ime=336.0 imeEff=336.0 kbd=true
REFLOW keybar dy=386.0 h=70.0 bottom=456.0 screenH=792.0 imeTop=456.0 ime=336.0 imeRaw=5.3 above=true
                                                          ↑ 同一时刻的原始值还是 5.3（动画刚开始）
```

若每帧都按当前 `ime` 重算行列数，一次键盘弹出就会产生十几次 `Terminal.resize`，
远端 shell 收到十几次 `SIGWINCH`，于是提示符被重画十几遍 —— 用户看到的"多出来几行 `~ >`"。

---

## 4. 由此确定的正确语义（v2）

1. **几何唯一来源**：`行列数 = f(屏幕尺寸, 状态栏, 键位条高度, 键盘终值高度)`。
   键盘终值 = 持久化的上次稳定高度；没有历史时，`viewInsets.bottom > 0` 的**第一帧**即取该值。
2. **键盘弹出/收起**：第一帧就跳到终值，动画期间几何恒定 → 网格只变一次、PTY 只收 1 个
   `window-change`。
3. **转屏**：宽度变化只结算一次 → 1 次 resize、1 个 `window-change`。
4. **启动**：进入终端默认会弹键盘，所以建 shell 时就用"含键盘终值"的几何，预测命中时
   启动阶段 **0 个 window-change**；预测不准最多补 1 次。**禁止**为了预测而 `await` 布局稳定。
5. **零内容丢失**：宽度变化必须自己做"快照 → 改尺寸 → 重建"（`BufferLine.copyFrom` +
   `clear()/pushAll` + CUP），不能用 xterm 的 `Buffer.resize`（环形缓冲行序错位/null 洞）。
6. **网格必须等于 PTY**，并且忽略退化尺寸（`<20` 列 / `<5` 行）。

---

## 5. 反面教材：启动阶段连做 3 次 resize

旧方案（已废弃）在真机上的启动日志：

```
REFLOW shell open cols=80 rows=25 predicted=false waitMs=0     ← 没用上预测，按 80x25 建 shell
REFLOW layout[first] grid=80x24 pty=80x24 ...                  ← 首帧
REFLOW pty-notify #1 grid=51x53 pty=51x53                      ← 1 次 resize（80x25 → 51x53）
REFLOW request 51x48 (now 51x53) ...                           ← 2 次 resize（键位条出现）
REFLOW request 51x24 (now 51x48) ...                           ← 3 次 resize（键盘弹出）
REFLOW window-change #1 grid=51x24 pty=51x24
```

三次 `SIGWINCH` → zsh 画三次提示符。这就是用户报的**"终端启动怎么又多输出换行"**。
根因不是"键盘处理"，而是**建 shell 时用的尺寸与首帧最终尺寸不一致**。

---

## 6. 复现调查的方法（可重复）

```powershell
$adb='D:\dev\android-sdk\platform-tools\adb.exe'
# 1. 取原版 APK 并反编译
$apk = ((& $adb -s d36b8b5d shell "pm path com.sonelli.juicessh") -replace 'package:','').Trim()
& $adb -s d36b8b5d pull $apk .research\juicessh-original.apk
java -jar D:\dev\_dl\apktool_3.0.3.jar d -f -o .research\juicessh-orig .research\juicessh-original.apk
# 2. 看 manifest 的 windowSoftInputMode / targetSdk
Select-String .research\juicessh-orig\AndroidManifest.xml -Pattern 'TerminalEmulatorActivity'
# 3. 看尺寸链路
#    smali\com\sonelli\juicessh\views\TerminalView.smali  (onSizeChanged)
#    smali\jackpal\androidterm\emulatorview\EmulatorView.smali (onSizeChanged / updateSize)
#    smali\jackpal\androidterm\emulatorview\TermSession.smali (updateSize)
```

---

## 7. 两个附带结论（避免以后再走弯路）

1. **`adb screencap` 抓终端页全黑不是我们应用的 bug**：键盘弹出时**原版同样全黑**。
   这是该设备对安全表面的一致行为，验证终端行为只能靠日志（`REFLOW` 打点）。
2. **`targetSdk=29` 不等于"Flutter 也拿 legacy insets"**：Flutter 引擎会自己做 insets
   动画插值，所以 Dart 层看到的永远是连续值。"我们是 targetSdk 29 所以行为和原版一样"
   这个推断是错的。
---

## 8. 最终实现要点（v2/v3，分支 `fix/terminal-v2`）

| 关注点 | 做法 | 实测证据（emulator-5554, build 3129） |
|---|---|---|
| 几何唯一来源 | 只用 Flutter 窗口尺寸算 `cols/rows`；原生 `onConfigurationChanged` 只当"调整完成"信号，**不回传宽高** | 删掉双来源后 `keybarReal bottom == imeTop` |
| 键盘终值 | 动画停下取最后一帧 `raw`（85% 回落带内才结算），**不取峰值**；`<20dp` 残帧按 0 | 峰值 336.0 / 稳定 312.4 的旧 bug 已消除 |
| 一次动作一次 resize | 点击时先预测键盘终值，**只结算一次**；动画中间帧全部幂等 | 点终端一次 = 夹具 `WINDOW-CHANGE` +1，稳定后无第二次 |
| 启动 | 建 shell 就用预测几何；缓存异步加载时"每次结算可重试预测，拿到即停" | `shell opened +232ms`、`applied=1`、`windowChanges=0` |
| 零丢失 | 快照 → 改尺寸 → `copyFrom` + `clear/pushAll` + CUP 还原 | 转屏往返 `chars=1065 hash=92756` 全等 |
| 键位条 | 0.1dp 落盘（`terminal:ime_height_x10`） | 890.3==890.3 / 577.9==577.9 / 横屏 387.4==387.4；像素量得键位条下沿 1516px、键盘上沿 1517px |
| 一次动作一次 show | `kbdshow n=本动作内次数`；点终端走 `TerminalView._onTapDown` 单次触发 | `n=1`，`mInputShown=false→true`，insets 单条上升沿 |

**仍未验证**：真机（OnePlus 12）、键盘弹起状态下转屏、平台层 `TextInput.show` 的真实次数。
**验证方法限制**：真机终端页 `adb screencap` 全黑，只有模拟器能截图；`window-change` 计数用本地夹具
（`tools/_sshd.py`，会打印 `>>> WINDOW-CHANGE #N width= height=`）作为客观标尺。
