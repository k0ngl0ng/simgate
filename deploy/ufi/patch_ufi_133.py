#!/usr/bin/env python3
"""UFI-TOOLS 1.3.3-r15 前端补丁（畅行60 / UNISOC UMS9620 的 QCI 适配）。

问题：原版页面发 `AT+CGEQOSRDP=1`，这颗基带会返回 `Phone failure`，首页
「QCI等级」为空、点「签约速率」报错。

补丁（幂等，可重复执行）：
  1. main.js：`AT+CGEQOSRDP=1` -> `AT+CGEQOSRDP`（全部出现处）
  2. main.js：重写 `parseCGEQOSRDP()`：解析所有 +CGEQOSRDP 行，跳过 QCI 5（IMS），
     取默认数据承载（cid 2）的 QCI / 下行 AMBR / 上行 AMBR
  3. index.html：`<script src="/script/main.js">` 加 `?p1` 破浏览器缓存
原文件首次备份为同目录 `*.ufi133-orig`。

用法（设备上，root）：
    python3 patch_ufi_133.py            # 应用/修复补丁
    python3 patch_ufi_133.py --revert   # 从 *.ufi133-orig 还原

在设备上留一份 `/etc/e5/ufi-patch-1.3.3.py`（`/etc/e5` 固件更新时保留），
插件重装后直接跑它即可；仓库位置 `deploy/ufi/patch_ufi_133.py`。
"""
import io
import os
import re
import sys

WWW = "/usr/share/ufi-tools/www"
MAIN = WWW + "/script/main.js"
INDEX = WWW + "/index.html"

NEW_FN = (
    "function parseCGEQOSRDP(input) {\n"
    "        const list = [...String(input).matchAll(/\\+CGEQOSRDP:\\s*([0-9,]+)/g)].map(m => m[1].split(',').map(Number));\n"
    "        if (!list.length) {\n"
    "            return input\n"
    "        }\n"
    "        const parts = list.find(p => p.length >= 8 && p[1] !== 5) || list[0];\n"
    "        if (parts.length < 8) {\n"
    "            return input\n"
    "        }\n"
    "        return `QCI：${parts[1]} ⬇️ ${+parts[6] / 1000}Mbps ⬆️ ${+parts[7] / 1000}Mbps`\n"
    "    }"
)


def backup(path):
    bak = path + ".ufi133-orig"
    if not os.path.exists(bak):
        with open(path, "rb") as src, open(bak, "wb") as dst:
            dst.write(src.read())
        print("backup:", bak)
    return bak


def read(path):
    with io.open(path, encoding="utf-8") as f:
        return f.read()


def write(path, text):
    with io.open(path, "w", encoding="utf-8", newline="") as f:
        f.write(text)


def patch_main():
    s = read(MAIN)
    orig = s
    n_cmd = s.count("AT+CGEQOSRDP=1")
    s = s.replace("AT+CGEQOSRDP=1", "AT+CGEQOSRDP")

    m = re.search(r"function parseCGEQOSRDP\(input\) \{.*?\n    \}", s, re.S)
    if m is None:
        print("WARN: parseCGEQOSRDP not found; skipped function rewrite")
    elif "p[1] !== 5" in m.group(0):
        pass  # already patched
    else:
        s = s[:m.start()] + NEW_FN + s[m.end():]

    if s != orig:
        backup(MAIN)
        write(MAIN, s)
    print("main.js: cmd_replaced=%d changed=%s" % (n_cmd, s != orig))


def patch_index():
    s = read(INDEX)
    orig = s
    if '/script/main.js?p1' not in s and '/script/main.js"' in s:
        s = s.replace('/script/main.js"', '/script/main.js?p1"')
    if s != orig:
        backup(INDEX)
        write(INDEX, s)
    print("index.html: changed=%s" % (s != orig))


def revert():
    for p in (MAIN, INDEX):
        bak = p + ".ufi133-orig"
        if os.path.exists(bak):
            with open(bak, "rb") as src, open(p, "wb") as dst:
                dst.write(src.read())
            print("reverted:", p)
        else:
            print("no backup:", bak)


if __name__ == "__main__":
    if "--revert" in sys.argv:
        revert()
    else:
        patch_main()
        patch_index()
    print("done")
