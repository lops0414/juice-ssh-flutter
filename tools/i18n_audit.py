#!/usr/bin/env python3
"""i18n 漏翻审计：找出「英文有、中文缺」的文案键。

`JuiceStrings.call(key)` 的取值顺序是：当前语言 → 英文回退 → 键名本身，
所以中文缺失时界面会**静默显示英文**，不会报错——只能靠对账发现。

用法：

    python tools/i18n_audit.py                      # 列出全部漏翻键
    python tools/i18n_audit.py settings             # 只看设置页相关（前缀/子串过滤）
    python tools/i18n_audit.py --file lib/screens/settings_screen.dart
                                                    # 只看某个 dart 文件里用到的键

退出码：0 = 没有漏翻；1 = 有漏翻（方便接 CI）。
"""

from __future__ import annotations

import io
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
EN = ROOT / "assets/i18n/strings_en.json"
ZH = ROOT / "assets/i18n/strings_zh.json"

# 页面里出现的字符串字面量；只保留"英文表里确实存在的键"，这样
# `titleKey: 'x'` / `_section(context, 'x', ...)` / `_actionRow(context, 'x')`
# 这些间接传参也能抓到，而不会混进非文案字符串。
LITERAL_RE = re.compile(r"""['"]([a-z0-9_]{3,60})['"]""")


def load(path: Path) -> dict[str, str]:
    with io.open(path, encoding="utf-8") as f:
        return json.load(f)


def keys_used_in(dart_path: Path, known: set[str]) -> set[str]:
    text = io.open(dart_path, encoding="utf-8").read()
    return {k for k in LITERAL_RE.findall(text) if k in known}


def main(argv: list[str]) -> int:
    en = load(EN)
    zh = load(ZH)
    missing = sorted(set(en) - set(zh))

    used: set[str] | None = None
    keyword: str | None = None
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--file" and i + 1 < len(argv):
            used = keys_used_in(ROOT / argv[i + 1], set(en))
            i += 2
            continue
        if not arg.startswith("-"):
            keyword = arg
        i += 1

    rows = missing
    if used is not None:
        rows = [k for k in rows if k in used]
    if keyword:
        rows = [k for k in rows if keyword in k]

    scope = []
    if used is not None:
        scope.append(f"file={len(used)} keys")
    if keyword:
        scope.append(f"filter={keyword!r}")
    print(f"en={len(en)} zh={len(zh)} missing={len(missing)}  ({', '.join(scope) or 'all'})")
    for k in rows:
        print(f"  {k}: {en[k]!r}")
    if not rows:
        print("  （无漏翻）")
    return 1 if rows else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
