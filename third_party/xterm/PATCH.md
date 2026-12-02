# xterm（vendored，带一处补丁）

## 来源

- 包名：`xterm`
- 上游版本：**4.0.0**（pub.dev，`xterm-4.0.0`）
- 许可证：Apache-2.0（见同目录 `LICENSE`）
- 引入方式：`pubspec.yaml` 的 `dependency_overrides: xterm: {path: third_party/xterm}`

## 唯一改动

文件：`lib/src/ui/custom_text_edit.dart`，`CustomTextEdit.show()` 里构造
`TextInputConfiguration` 的那一处：

```diff
         autocorrect: false,
-        enableSuggestions: false,
+        enableSuggestions: true,
         enableIMEPersonalizedLearning: false,
```

**除这一行（外加解释性注释）之外，本目录与上游 4.0.0 完全一致。**

## 为什么改

Flutter 引擎在 Android 侧把 `TextInputConfiguration` 映射成 `InputType` 时，
会把 `enableSuggestions: false` 翻译成
`TYPE_TEXT_VARIATION_VISIBLE_PASSWORD`(0x90)，再叠加
`TYPE_TEXT_FLAG_NO_SUGGESTIONS`(0x80000)：

```
inputType = 0x80091   # TEXT(0x1) | VISIBLE_PASSWORD(0x90) | NO_SUGGESTIONS(0x80000)
```

ColorOS（OPPO/OnePlus）看到 `VISIBLE_PASSWORD` 就判定为"敏感输入"，
把当前输入法强制切成自带的安全键盘：

```
mCurId=com.oplus.securitykeyboard/.InputService
inputType=0x80091  packageName=com.juicessh.juice_ssh_flutter  fieldId=1
```

该安全键盘窗口带 `FLAG_SECURE`（`fl=... SECURE ...`），于是
`adb screencap` 抓到的整屏是黑的（真机实测 26 KB 纯黑 PNG），
终端画面完全无法用截图取证。这也解释了为什么在 `lib/` 里怎么搜都找不到
`TextInputType.visiblePassword` —— 它根本不在我们代码里。

改成 `enableSuggestions: true` 后：

```
inputType=0x1
mCurId=com.sohu.inputmethod.sogouoem/.SogouIME   # 系统默认输入法
```

安全键盘不再介入，`screencap` 能拍到终端内容。

**副作用**：输入法会显示联想/候选栏。终端并不需要联想，但这只是 UI 噪音，
不影响输入；如果上游将来提供"关闭联想但不触发 VISIBLE_PASSWORD"的方式，
应优先采用并撤掉本补丁。

## 升级 xterm 时如何重打补丁

1. 用新版本覆盖 `third_party/xterm/`（保留 `LICENSE` 与 `PATCH.md`）；
2. 在新版的 `lib/src/ui/custom_text_edit.dart` 里找到 `TextInputConfiguration(`
   的构造，把 `enableSuggestions: false` 改成 `true`；
3. 补回本节说明中那句注释；
4. `flutter pub get && flutter build apk`，用
   `adb shell dumpsys input_method | Select-String "inputType=0x"`
   确认终端页是 `0x1`（不是 `0x80091`）、`mCurId` 是系统默认输入法。
