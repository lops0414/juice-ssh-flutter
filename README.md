# JuiceSSH Flutter 复刻

用 Flutter 1:1 复刻 Android 上的 **JuiceSSH 3.2.2**（`com.sonelli.juicessh`）。

不是"照着截图重画一遍"，而是**反编译原版 APK 取权威数据**，再把原版和复刻装在
同一台模拟器上逐屏比对像素坐标。所有"原版到底怎么写的"结论都带出处（smali 行号、
资源 id、实测像素值），详见 [`docs/IMPLEMENTATION-NOTES.md`](docs/IMPLEMENTATION-NOTES.md)。

## 当前状态

| 项目 | 状态 |
|---|---|
| `flutter analyze` | 0 issues |
| `flutter test` | 13 passed |
| 真机（模拟器）运行 | 正常，全流程 `logcat` 无异常 |
| 首页卡片纵向位置 | 与原版逐张对齐，误差 ≤ 2px（8 张里 6 张 0~1px） |
| 通讯录标签条 / FAB / 空态 | 与原版对齐，多数 0~2px |

已实现：连接管理（SSH 会话、终端仿真、配色方案、字体、手势与扩展键）、身份与密钥
（RSA/ECDSA/Ed25519，含 PEM 导入导出）、端口转发（本地/远程/动态）、代码片段、
分组、已知主机、设置（约 20 项，含终端主题与字号）、PIN 锁。

未实现：云同步 / 团队共享 / 插件 / Pro 内购 / EC2 导入（原版需要账号体系与服务端），
以及 telnet / mosh / 本地设备三种非 SSH 通道。清单见实现笔记第 3 节。

## 环境

本机已经把工具链装在 `D:\dev`：

| 组件 | 路径 / 版本 |
|---|---|
| Flutter | `D:\dev\flutter`（3.47.7 stable / Dart 3.13.5） |
| JDK | `D:\dev\jdk17`（Temurin 17.0.20.1） |
| Android SDK | `D:\dev\android-sdk`（platform 36 / build-tools 36） |
| 模拟器 | AVD `juice_pixel`：Pixel 6，Android 16（SDK 36），1080×2400 @ 420dpi |

## 构建与运行

```powershell
$env:JAVA_HOME='D:\dev\jdk17'
$env:ANDROID_HOME='D:\dev\android-sdk'
$env:ANDROID_SDK_ROOT='D:\dev\android-sdk'
$env:Path = 'D:\dev\jdk17\bin;D:\dev\flutter\bin;D:\dev\android-sdk\platform-tools;D:\dev\android-sdk\emulator;' + $env:Path

# 启动模拟器（必须分离进程，否则 adb 会跟着被杀）
Start-Process 'D:\dev\android-sdk\emulator\emulator.exe' `
  -ArgumentList '-avd','juice_pixel','-no-boot-anim','-netdelay','none','-netspeed','full' `
  -PassThru -WindowStyle Minimized

flutter run                       # 或
flutter build apk --debug
adb install -r build\app\outputs\flutter-apk\app-debug.apk
adb shell am start -n com.juicessh.juice_ssh_flutter/.MainActivity
```

> `applicationId` 有意与原版不同（`com.juicessh.juice_ssh_flutter`），这样两个应用
> 能同时装在设备上，方便并排比对。

## 与原版并排比对

```powershell
# 1. 抓两边的层级
adb shell uiautomator dump /sdcard/x.xml ; adb pull /sdcard/x.xml .research\x.xml
adb shell screencap -p /sdcard/x.png     ; adb pull /sdcard/x.png .research\x.png

# 2. 数值比对
python tools/compare_dumps.py .research\orig_addrbook.xml .research\mine_addrbook.xml
python tools/_sample_colors.py .research\mine_home.png

# 文字带：矩形 x1 y1 x2 y2，默认按行扫（找纵向位置）
python tools/_text_bands.py .research\orig_addrbook.png 0 359 1080 2337

# 按列扫（找横向位置）；标签条里非当前标题是半透明的，用 --max 200 才数得全
python tools/_text_bands.py .research\orig_addrbook.png 0 292 1080 343 --axis cols --max 200
```

| 脚本 | 用途 |
|---|---|
| `tools/compare_dumps.py` | 两份 uiautomator 层级做标签序列 LCS 对齐后并排对照，带位置差；`--ids` 连容器一起列 |
| `tools/_read_ui_dump.py` | 单份层级，带 px→dp 换算 |
| `tools/_text_bands.py` | 截图里文字带所在的像素区间（本机模型看不了图，用数值代替）；`--axis cols` 量 x 坐标 |
| `tools/_sample_colors.py` | 采样指定矩形的颜色 |
| `tools/extract_from_apk.py` | 从 APK 抽字符串 / 尺寸 / 颜色 / 终端配色 / 字体 |
| `tools/check_schema.py` | 用 Python sqlite3 跑一遍 Dart 里的建表 SQL |
| `tools/check_i18n_keys.py` | 校验 Dart 里引用的文案键都存在 |

注意：`adb shell input text` **无法**输入到 Flutter 的文本框（它注入硬件按键事件，
而 Flutter 走 `InputConnection`）。需要造数据时，用
`adb exec-out run-as <pkg> cat databases/juicessh.db` 拉出库、用 Python 改写、再
`cp` 回去。

## 目录

```
lib/
  app/        主题、调色板、i18n、启动与 PIN 锁
  data/       模型、sqflite 数据库、密钥库、设置读写
  screens/    各页面
  terminal/   SSH 会话、终端控制器、扩展键、手势
  widgets/    卡片、列表、PagerTabStrip、终端视图等
assets/
  i18n/       从 APK 抽出的 strings_en.json / strings_zh.json
  data/       arrays / colors / dimens / 终端配色 / APK manifest 清单
  fonts/      8 个 Nerd Font + FontAwesome
docs/         实现笔记（必读）
reference/    原版 JuiceSSH.apk
tools/        上面那些分析脚本
```
