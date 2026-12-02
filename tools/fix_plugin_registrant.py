#!/usr/bin/env python3
"""构建前修补 `GeneratedPluginRegistrant.java`（Flutter 工具会把 dev 依赖写进去）。

背景：本仓 `dev_dependencies` 里的 `integration_test` 会被 `flutter pub get` /
`flutter test` 写进
`android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java`。
它的 Android 实现只在 debug 变体里存在，于是 `flutter build apk --release` 直接
编译失败：

    error: 找不到符号 dev.flutter.plugins.integration_test.IntegrationTestPlugin

而**把这个文件整个删掉**又会让引擎找不到注册类 → 所有插件不注册 → 启动白屏
（`MissingPluginException: getDatabasesPath`）。所以只能剔掉那一块 try/catch。

用法（每次 `pub get` / `flutter test` 之后、`flutter build` 之前跑一次）：

    python tools/fix_plugin_registrant.py
"""

from __future__ import annotations

import io
import sys

PATH = "android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java"

BLOCK = """    try {
      flutterEngine.getPlugins().add(new dev.flutter.plugins.integration_test.IntegrationTestPlugin());
    } catch (Exception e) {
      Log.e(TAG, "Error registering plugin integration_test, dev.flutter.plugins.integration_test.IntegrationTestPlugin", e);
    }
"""


def main() -> int:
    try:
        src = io.open(PATH, encoding="utf-8").read()
    except FileNotFoundError:
        print(f"skip: {PATH} 不存在（还没 pub get？）")
        return 0
    if BLOCK not in src:
        print("ok: 注册类里本来就没有 integration_test")
        return 0
    io.open(PATH, "w", encoding="utf-8", newline="\n").write(src.replace(BLOCK, "", 1))
    print("patched: 已剔掉 integration_test 注册块")
    return 0


if __name__ == "__main__":
    sys.exit(main())
