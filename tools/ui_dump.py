#!/usr/bin/env python3
"""uiautomator 语义树小工具：列节点 / 按文本精确点击。

背景：像素级自动化点不准（`adb shell input tap` 用物理像素 1440×3168，
而 `uiautomator dump` / `screencap` 是 0.75× 的 1080×2376，见 AGENTS.md §8）。
Flutter 默认不构建语义树，dump 出来只有一个空 `android.view.View`；
用 `--dart-define=SEMANTICS=true` 构建后（`main.dart` 里 `ensureSemantics()`），
每个控件的文本会落在 `content-desc`，bounds 可直接用。

用法：

    python tools/ui_dump.py list                 # 列出所有带文本的节点
    python tools/ui_dump.py tap "192.168.3.3"    # 点击第一个文本匹配的节点
    python tools/ui_dump.py tap --index 1 "192.168.3.3"

文本匹配是**子串**匹配；`--index` 选第几个匹配（0 起）。
"""

from __future__ import annotations

import re
import subprocess
import sys
import xml.etree.ElementTree as ET

ADB = r"D:\dev\android-sdk\platform-tools\adb.exe"
DEVICE_PATH = "/sdcard/ui.xml"
LOCAL_PATH = "ui_dump.xml"

# `uiautomator dump` 的 bounds 与 `input tap` 用的是**同一个坐标系**
# （当前覆盖分辨率，本机被 `wm size` 覆盖成 1080×2376），所以 1:1 直接点。
# 注意 AGENTS.md §8 的 4/3 换算只在**没有 override**（物理 1440×3168）时成立；
# 本机有 `Override size: 1080x2376`，按 4/3 换算会点进输入法键盘（实测点出两个「？」）。
DUMP_TO_TAP = 1.0


def adb(*args: str) -> str:
    return subprocess.run(
        [ADB, *args], capture_output=True, text=True, encoding="utf-8", errors="replace"
    ).stdout


def dump() -> ET.Element:
    adb("shell", "uiautomator", "dump", DEVICE_PATH)
    adb("pull", DEVICE_PATH, LOCAL_PATH)
    return ET.parse(LOCAL_PATH).getroot()


def nodes(root: ET.Element):
    for node in root.iter("node"):
        label = node.get("content-desc", "") or node.get("text", "")
        if not label.strip():
            continue
        bounds = re.findall(r"\d+", node.get("bounds", ""))
        if len(bounds) != 4:
            continue
        x1, y1, x2, y2 = (int(v) for v in bounds)
        yield {
            "label": label.strip(),
            "cls": node.get("class", ""),
            "clickable": node.get("clickable") == "true",
            "bounds": (x1, y1, x2, y2),
            "center": ((x1 + x2) // 2, (y1 + y2) // 2),
        }


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print(__doc__)
        return 2
    cmd = argv[1]
    root = dump()

    if cmd == "list":
        for i, n in enumerate(nodes(root)):
            x1, y1, x2, y2 = n["bounds"]
            flag = "TAP" if n["clickable"] else "   "
            print(f"[{i:2d}] {flag} {n['label']!r} bounds=({x1},{y1},{x2},{y2})")
        return 0

    if cmd == "tap":
        args = argv[2:]
        index = 0
        if "--index" in args:
            i = args.index("--index")
            index = int(args[i + 1])
            del args[i : i + 2]
        needle = " ".join(args)
        hits = [n for n in nodes(root) if needle in n["label"]]
        if not hits:
            print(f"未找到文本: {needle!r}")
            return 1
        if index >= len(hits):
            print(f"只有 {len(hits)} 个匹配，index={index} 越界")
            return 1
        target = hits[index]
        cx, cy = target["center"]
        px, py = int(round(cx * DUMP_TO_TAP)), int(round(cy * DUMP_TO_TAP))
        adb("shell", "input", "tap", str(px), str(py))
        print(f"tap {target['label']!r} dump=({cx},{cy}) tap=({px},{py})")
        return 0

    print(f"未知命令: {cmd}")
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
