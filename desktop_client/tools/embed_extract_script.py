#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 tools/extract_archive.py 同步进 lib/archive_tool.dart 的解压脚本常量。

Dart 不能在编译期嵌入外部文件，所以解压脚本以原始字符串常量的形式保存在
lib/archive_tool.dart 里；脚本改动后运行本脚本重新生成这一段，保持两边一致。

    python3 desktop_client/tools/embed_extract_script.py
"""

from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "tools" / "extract_archive.py"
TARGET = ROOT / "lib" / "archive_tool.dart"
BEGIN = "const extractScript = r'''"
END = "''';\n"


def main() -> int:
    script = SOURCE.read_text(encoding="utf-8")
    if "'''" in script:
        raise SystemExit("解压脚本里不能出现三个连续单引号，无法放进 Dart 原始字符串")
    text = TARGET.read_text(encoding="utf-8")
    start = text.index(BEGIN) + len(BEGIN)
    end = text.index(END, start)
    new = text[:start] + script + text[end:]
    TARGET.write_text(new, encoding="utf-8")
    print(f"已把 {len(script.splitlines())} 行脚本同步到 {TARGET.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
