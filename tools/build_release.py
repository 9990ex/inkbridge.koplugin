#!/usr/bin/env python3
"""build_release.py —— 打包 KOReader 插件发布 zip,并自校验内容一致。

结构(KOReader 解压后得到 inkbridge.koplugin/ 目录):
    LICENSE                       (GPL-3.0 全文)
    inkbridge.koplugin/           (插件文件及 THIRD_PARTY_NOTICES.md，排除 README.md)

命名有两层,别混:
    包内目录  `inkbridge.koplugin/`  —— **KOReader 靠它认插件**,永远不能改。
                                        改了老用户升级时要手动删旧目录,否则两个插件同时跑。
    发布包名  `inkbridge.moon.koplugin-v版本号.zip`，更新器按标签核对完整文件名。

用法:
    python tools/build_release.py                 # 按 _meta.lua 的版本号出包
    python tools/build_release.py --check         # 只对已存在的包做校验,不重新打
"""

import hashlib
import json
import re
import sys
import zipfile
from collections import Counter
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
PLUGIN_DIR = REPO / "inkbridge.koplugin"
LICENSE = REPO / "LICENSE"
OUT_DIR = REPO / "releases"
PLUGIN_NAME = "inkbridge.koplugin"  # 包内目录名(KOReader 的识别依据)
ASSET_PREFIX = "inkbridge.moon.koplugin"  # 发布包文件名前缀


def read_version() -> str:
    text = (PLUGIN_DIR / "_meta.lua").read_text(encoding="utf-8")
    m = re.search(r'version\s*=\s*"([^"]+)"', text)
    if not m:
        raise SystemExit("_meta.lua 里找不到 version")
    return m.group(1)


def asset_name(version: str) -> str:
    return f"{ASSET_PREFIX}-v{version}.zip"


def check_manual(version: str) -> str:
    """打包前核对说明书、插图和首页入口，避免沿用旧版文档。"""
    docs = REPO / "docs"
    manual = (docs / "manual.md").read_text("utf-8")
    readme = (REPO / "README.md").read_text("utf-8")
    title = f"墨桥 {version} 逐项图解说明书"
    if (
        not manual.startswith(f"# {title}\n")
        or f"{title}](docs/manual.md)" not in readme
    ):
        raise SystemExit("请对照新版菜单更新 docs/manual.md 和首页说明书入口")
    for name in [
        asset_name(version),
        f"inkbridge-manual-v{version}.html",
        f"inkbridge-manual-v{version}.pdf",
    ]:
        if f"/releases/download/v{version}/{name})" not in readme:
            raise SystemExit(f"首页下载链接缺失或版本不匹配：{name}")
    for image in re.findall(r"!\[.*?\]\(([^)]+)\)", manual):
        if not image.startswith("images/") or not (docs / image).is_file():
            raise SystemExit(f"说明书图片不可用：{image}")
    return manual


def collect():
    """返回 [(zip 内路径, 源文件 Path)],顺序与历史包一致。"""
    items = [("LICENSE", LICENSE)]
    items.append((PLUGIN_NAME + "/", None))  # 目录项
    resources = {
        "_meta.lua",
        "main.lua",
        "inkbridge-bridge.png",
        "inkbridge-ink.png",
        "THIRD_PARTY_NOTICES.md",
    }
    for f in sorted(PLUGIN_DIR.iterdir(), key=lambda p: p.name):
        if (
            f.is_file()
            and not f.is_symlink()
            and (f.name in resources or f.match("inkbridge_*.lua"))
        ):
            items.append((f"{PLUGIN_NAME}/{f.name}", f))
    return items


def sha(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def source_manifest() -> dict[str, str]:
    return {name: sha(src) for name, src in collect() if src is not None}


def build() -> Path:
    target = OUT_DIR / asset_name(read_version())
    items = collect()
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED) as z:
        for arcname, src in items:
            if src is None:
                z.writestr(zipfile.ZipInfo(arcname), b"")
            else:
                z.write(src, arcname)
    target.with_name(target.name + ".sha256").write_bytes(
        f"{sha(target)}  {target.name}\n".encode("ascii")
    )
    target.with_name(target.name + ".manifest.json").write_text(
        json.dumps(source_manifest(), ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
        newline="\n",
    )
    return target


def check(target: Path) -> int:
    print(f"包        : {target.name}")
    print(f"字节      : {target.stat().st_size}")
    archive_sha = sha(target)
    print(f"SHA-256   : {archive_sha}")
    print()
    checksum_path = target.with_name(target.name + ".sha256")
    expected_checksum = f"{archive_sha}  {target.name}"
    if (
        not checksum_path.is_file()
        or checksum_path.read_text(encoding="ascii").strip() != expected_checksum
    ):
        print(f"  {'校验失败':>8}  SHA-256 sidecar 缺失或不匹配")
        metadata_bad = True
    else:
        metadata_bad = False

    manifest_path = target.with_name(target.name + ".manifest.json")
    try:
        stored_manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        stored_manifest = None
    if stored_manifest != source_manifest():
        print(f"  {'校验失败':>8}  文件 SHA-256 清单缺失或不匹配")
        metadata_bad = True

    with zipfile.ZipFile(target) as z:
        bad = int(metadata_bad)
        expected = {name: src for name, src in collect()}
        actual = [info.filename for info in z.infolist()]
        actual_set = set(actual)
        duplicates = sorted(
            name for name, count in Counter(actual).items() if count > 1
        )
        for name in sorted(expected.keys() - actual_set):
            print(f"  {'缺失':>8}  {name}")
            bad += 1
        for name in sorted(actual_set - expected.keys()):
            print(f"  {'多余':>8}  {name}")
            bad += 1
        for name in duplicates:
            print(f"  {'重复':>8}  {name}")
            bad += 1

        for info in z.infolist():
            name = info.filename
            if name.endswith("/"):
                print(f"  {'<DIR>':>8}  {name}")
                continue
            src = expected.get(name)
            if src is None:
                continue
            if not src.is_file():
                print(f"  {'缺失源':>8}  {name}")
                bad += 1
                continue
            same = sha(src) == hashlib.sha256(z.read(name)).hexdigest()
            print(f"  {info.file_size:8d}  {'=' if same else '≠'}  {name}")
            if not same:
                bad += 1
        print()
        if bad:
            print(f"校验失败:{bad} 项与源文件不一致")
        else:
            print("校验通过:包内每个文件都与工作树逐字节一致")
        return 1 if bad else 0


def main() -> int:
    args = sys.argv[1:]
    check_manual(read_version())
    target = OUT_DIR / asset_name(read_version())
    if "--check" not in args:
        target = build()
        print(f"已生成:{target}\n")
    if not target.is_file():
        raise SystemExit(f"找不到包:{target}")
    return check(target)


if __name__ == "__main__":
    raise SystemExit(main())
