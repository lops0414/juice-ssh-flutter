# 折行基准：真实 Ubuntu MOTD（回归尺子）

> 用途：转屏 / reflow / 单元格宽度 / CJK 双宽的**唯一折行基准**。
> 禁止再用"205 字符假长行"之类的合成文本当主要证据（用户已否定）。
> 基准来源：同一台主机（`pi@opi`，Ubuntu 24.04.5 LTS，aarch64）的两次真实登录。

## 1. 基准截图

| 文件 | 来源 | 作用 |
|---|---|---|
| [portrait-phone-1080.jpg](assets/wrap-baseline/portrait-phone-1080.jpg) | 安卓复刻版竖屏（1080×2376，51 列） | **折行点基准**：窄屏怎么折 |
| [desktop-wide-ssh.png](assets/wrap-baseline/desktop-wide-ssh.png) | Windows PowerShell `ssh pi@opi.local` 宽屏 | **原文基准**：宽屏不折行时的逐行原文 |

> ⚠️ **来源诚实说明**：竖屏那张是**我们自己的复刻版（`df7281e`，build 3148）**打的，**不是原版 JuiceSSH**。
> 所以它的折行点只能当"当前行为基线 / 待解释的现象"，**不能**当成"原版正确行为"的证明。
> 原文（字符序列）由桌面宽屏那张确定，是可信的；折行点是否正确必须靠第 4 节的实测量判定。
> 若以后拿到原版 JuiceSSH 对同一台主机的截图，应替换此图并重跑基准。

## 2. 原文（逐字节，fixture 必须原样输出）

```
Welcome to Ubuntu 24.04.5 LTS (GNU/Linux 6.1.0-1027-rockchip aarch64)

 * Documentation:  https://help.ubuntu.com
 * Management:     https://landscape.canonical.com
 * Support:        https://ubuntu.com/pro

扩展安全维护（ESM）Applications 未启用。

2 更新可以立即应用。
要查看这些附加更新，请运行：apt list --upgradable

39 个额外的安全更新可以通过 ESM Apps 来获取安装。
可通过以下途径了解如何启用 ESM Apps: 在 https://ubuntu.com/esm

New release '26.04.1 LTS' available.
Run 'do-release-upgrade' to upgrade to it.

Last login: Fri Oct 30 22:53:00 2026 from 192.168.3.55

~ > 
```

**容易写错的细节（必须照抄）**：
- ` * Documentation:` 后 **2 个空格**；` * Management:` 后 **5 个空格**；` * Support:` 后 **8 个空格**（三者 URL 对齐同一列）。
- 中文用**全角**标点：`（ESM）`、`，`、`：`、`。`
- `ESM Apps: 在 https://ubuntu.com/esm` —— 冒号**半角**，后面 **1 个空格**。
- 行间空行必须保留；`~ > ` 结尾有 1 个尾随空格。
- `2 更新可以立即应用。` 就是原文（**不是**"有 2 个…"，此前误判已撤回）。

## 3. 折行基准（手机竖屏，51 列）

| 原文 | 竖屏折行结果 |
|---|---|
| `…(GNU/Linux 6.1.0-1027-rockchip aarch64)` | `…6.1.0-1027` ／ `-rockchip aarch64)` |
| `…ESM Apps: 在 https://ubuntu.com/esm` | `…https://ubu` ／ `ntu.com/esm` |
| `Last login: … from 192.168.3.55` | `…from 192.168.3` ／ `.55` |

竖屏完整渲染（基准，逐行）：

```
Welcome to Ubuntu 24.04.5 LTS (GNU/Linux 6.1.0-1027
-rockchip aarch64)

 * Documentation:  https://help.ubuntu.com
 * Management:     https://landscape.canonical.com
 * Support:        https://ubuntu.com/pro

扩展安全维护（ESM）Applications 未启用。

2 更新可以立即应用。
要查看这些附加更新，请运行：apt list --upgradable

39 个额外的安全更新可以通过 ESM Apps 来获取安装。
可通过以下途径了解如何启用 ESM Apps: 在 https://ubu
ntu.com/esm

New release '26.04.1 LTS' available.
Run 'do-release-upgrade' to upgrade to it.

Last login: Fri Oct 30 22:45:51 2026 from 192.168.3
.55
~ > 
```

## 4. 已定论：就是 51 列（此前文档数错了，已修正）

> 2026-10-30 深夜实测（`emulator-5554`，density 720）：`cols=51`、`cellWidth=21.06px`（1080/51=21.18）、
> 一个汉字墨迹 33–35px 占 **2 格**、行高 45px。三行都是 **51**：

| 行 | 长度 / 格数 | 下一字符 |
|---|---|---|
| `Welcome to Ubuntu 24.04.5 LTS (GNU/Linux 6.1.0-1027` | **51 字符** | 第 52 格才是 `-` |
| `Last login: Fri Oct 30 22:53:00 2026 from 192.168.3` | **51 字符** | 第 52 格是 `.` |
| `可通过以下途径了解如何启用 ESM Apps: 在 https://ubu` | 13 汉字×2 + 25 = **51 格** | 第 52 格是 `n` |

结论：`50 vs 51` 的矛盾**不存在**，是本文档作者把第一行少数了一个字符（把 `6.1.0-1027` 数成 9）。
CJK 宽度就是 2 格，列数就是 51。此后不要再按"50 列"去推任何东西。
## 5. 怎么用（回归步骤）

1. 夹具：`python tools/_sshd.py 2222 --motd`（`juice`/`juice`），**原样输出第 2 节文本**，不自动折行；
2. 竖屏打印完整 MOTD → 记录 `cols`、`chars`、`nowrapHash`、截图；
3. 与第 3 节折行点**逐条比对**（这是"1:1"的判据）；
4. 竖→横：`chars`、`nowrapHash` 不变；每条长行**填满右边缘**（不是右侧留白）；CJK 不错位；
5. 横→竖：`nowrapHash` 仍不变，截图与第 2 步逐字符一致；
6. 全程同一次运行，给 `WC 计数 / grid / pty / chars / nowrapHash` 表；
7. 夹具侧**不得**出现 `cols<20 || rows<5` 的 `WINDOW-CHANGE`。

## 6. 结论口径

- `nowrapHash`（去掉换行符后的字符序列哈希）必须前后相等 → 证明零丢失；
- 折行点必须与第 3 节一致 → 证明列数/字符宽度正确；
- 横屏长行贴右边缘 → 证明 reflow 真的按新宽度重排了。
三条同时满足才算"reflow 通过"。
