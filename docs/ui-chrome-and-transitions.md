# 系统栏与页面切换：状态栏"接管绘制"、切页不要刷白

> 与 `terminal-rotation-pitfalls.md` 同性质：写的是**已经付过代价的结论**，
> 标"禁止 / 必须"的地方不要再试。

---

## 1. 状态栏沉浸：接管绘制，而不是染色

### 1.1 错误做法（已在 build ≤3071 里存在过）

给状态栏刷一块**和目标颜色一样**的色块：

```kotlin
window.statusBarColor = color    // ❌ 二次粉饰
```

这样的结果是：状态栏一条 `#F0D235`，它下面的应用栏是 `#D5BA31`，
中间一条明显的深色接缝 —— 用户观感就是"没沉浸"。
而且终端页、连接页还得各配一次色，永远不会真正贴合。

### 1.2 正确做法

1. **状态栏透明**，让内容自己铺到屏幕顶端（Flutter 默认 `SystemUiMode.edgeToEdge`）：

```kotlin
// juicessh/system_ui 通道内
@Suppress("DEPRECATION")
window?.statusBarColor = android.graphics.Color.TRANSPARENT
```

2. **各页面自己的底色负责这条区域**：
   * 首页 → 应用栏底色 `#F0D235`（`JuicePalette.actionBarBackground`）；
   * 终端页 → `surfaceTheme.background`（深青）；
   * 连接页 → 黑。
3. 通道里只保留**图标明暗**（`APPEARANCE_LIGHT_STATUS_BARS`），不再管颜色。

### 1.3 那条"缝"的真正来源

不是状态栏颜色错，而是应用栏底色深了一档：

| 位置 | 改前 | 改后 |
|---|---|---|
| y=5..70（状态栏区） | (240,210,53) | (240,210,53) |
| y≥126（应用栏区） | **(213,186,49)** ← 缝 | **(240,210,53)** |

真机验证方法（不需要截图，直接采像素）：

```powershell
adb shell screencap -p /sdcard/h.png
adb pull /sdcard/h.png .research\h.png
# 取 x=540 纵向采样 y=5,20,40,70,90,110,126,140,180,230,270，应当全部相等
```

### 1.4 红线

1. **禁止**再把颜色写进 `window.statusBarColor`（除 `TRANSPARENT`）。
2. 新增页面时，页面根部的 Scaffold 底色必须覆盖状态栏区域（edge-to-edge 下它本来就会铺上去），
   不要给状态栏单独配一条色。
3. 改完必须用上面的纵向采样验证"整段同色"，不要只看截图观感。

---

## 2. 页面切换：滑动即可，不要缩放/淡入

### 2.1 症状

点进子页面时出现一下"刷白"的过渡。原因是 Flutter 默认的
`ZoomPageTransitionsBuilder`：新页面**从小放大 + 淡入**，过渡帧里露出底下的浅色。

### 2.2 做法

`lib/app/juice_theme.dart` 里给 `ThemeData` 设 `pageTransitionsTheme`，
所有平台统一用自定义的 `SlideInPageTransitionsBuilder`：

```dart
pageTransitionsTheme: const PageTransitionsTheme(
  builders: <TargetPlatform, PageTransitionsBuilder>{
    TargetPlatform.android: SlideInPageTransitionsBuilder(),
    ...
  },
),
```

实现（同文件底部）：新页面 `Offset(1,0) → Offset.zero` 滑入，曲线 `easeOutCubic`，
**没有 fade、没有 scale** —— 就是原版那种子页面直接从右侧切出。

### 2.3 红线

1. **禁止**依赖默认 `PageTransitionsTheme`（即 Zoom 过渡），否则"刷白"会回来。
2. 新增自定义路由时，要么用主题里的过渡，要么显式用 `SlideInPageTransitionsBuilder` 的语义，
   不要写 `FadeTransition`。
3. 验收方式：慢速（0.5x 动画）点进设置页，看过渡帧里有没有整屏泛白/缩放。

---

## 3. 相关文件

| 文件 | 作用 |
|---|---|
| `android/.../MainActivity.kt` | `juicessh/system_ui` 通道：透明状态栏 + 图标明暗 |
| `lib/app/juice_colors.dart` | `actionBarBackground`（首页应用栏底色，`#F0D235`） |
| `lib/app/juice_theme.dart` | `pageTransitionsTheme` + `SlideInPageTransitionsBuilder` |
| `lib/app/system_ui.dart` | Dart 侧通道封装（只发图标明暗，不发颜色） |
