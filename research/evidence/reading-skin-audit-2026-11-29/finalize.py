import hashlib
import json
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import zipfile
import zlib

ROOT = Path("D:/WORKTREE/opencode/月读/墨桥/旧开发/墨桥")
BASE = Path("C:/Users/burn/AppData/Local/Temp/opencode/ib-skin-audit-20261129")
EVIDENCE = ROOT / "research/evidence/reading-skin-audit-2026-11-29"
EVIDENCE.mkdir(exist_ok=True, parents=True)

if sys.argv[1] == "evidence":
    names = [
        "before-cold.png",
        "before-reapply.png",
        "after-cold.png",
        "after-reapply.png",
        "after-images-on-cold.png",
        "after-images-on-reapply.png",
        "images-true.png",
        "images-false.png",
        "day-unset.png",
        "night-return.png",
        "before.json",
        "after.json",
        "after-images-on.json",
        "images-true.json",
        "images-false.json",
        "control.lua",
        "audit.py",
    ]
    for name in names:
        shutil.copy(BASE / name, EVIDENCE / name)
elif sys.argv[1] == "metrics":

    def pixels(name):
        data = (BASE / name).read_bytes()
        pos = 8
        blocks = []
        while pos < len(data):
            size = struct.unpack("!I", data[pos : pos + 4])[0]
            tag = data[pos + 4 : pos + 8]
            content = data[pos + 8 : pos + 8 + size]
            if tag == b"IHDR":
                width, height, depth, color = struct.unpack("!IIBB", content[:10])
                assert (depth, color) == (8, 2)
            if tag == b"IDAT":
                blocks.append(content)
            pos += size + 12
        raw = zlib.decompress(b"".join(blocks))
        stride = width * 3
        rows = []
        for y in range(60, height - 40):
            assert raw[y * (stride + 1)] == 0
            rows.append(raw[y * (stride + 1) + 1 : y * (stride + 1) + 1 + stride])
        return b"".join(rows)

    results = {}
    for first, second, same in [
        ("before-cold.png", "before-reapply.png", False),
        ("after-cold.png", "after-reapply.png", True),
        ("after-images-on-cold.png", "after-images-on-reapply.png", True),
        ("after-cold.png", "images-false.png", True),
        ("after-cold.png", "night-return.png", True),
    ]:
        a, b = pixels(first), pixels(second)
        assert len(a) == len(b)
        equal = sum(a[i : i + 3] == b[i : i + 3] for i in range(0, len(a), 3))
        assert (a == b) == same
        results[first + " vs " + second] = {
            "pixels": len(a) // 3,
            "equal": equal,
            "expected_equal": same,
        }
    (EVIDENCE / "pixel-comparisons.json").write_text(
        json.dumps(results, indent=2) + "\n", encoding="utf-8", newline="\n"
    )
    print(json.dumps(results, indent=2))
elif sys.argv[1] == "tests":
    result = subprocess.run(
        [
            "wsl.exe",
            "-d",
            "Nvidia_SDKM_Ubuntu_22.04_JetPack_6.2.3",
            "bash",
            "-lc",
            'cd "/mnt/d/WORKTREE/opencode/月读/墨桥/旧开发/墨桥" && sh tests/run_all.sh',
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    output = result.stdout.decode("utf-8")
    (EVIDENCE / "tests-final.txt").write_text(output, encoding="utf-8", newline="\n")
    print(output)
    assert result.returncode == 0
elif sys.argv[1] == "package":
    result = subprocess.run(
        [sys.executable, str(ROOT.parent / "墨桥-samples/build_release.py")],
        cwd=ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    output = result.stdout.decode("utf-8")
    (BASE / "build-output.txt").write_text(output, encoding="utf-8")
    print(output)
    assert result.returncode == 0
    path = ROOT / "releases/inkbridge.moon.koplugin-v0.3.36-alpha.zip"
    for file in (ROOT / "inkbridge.koplugin").glob("*.lua"):
        assert b"\r" not in file.read_bytes(), file
    with zipfile.ZipFile(path) as z:
        assert z.testzip() is None
        files = [i.filename for i in z.infolist() if not i.is_dir()]
        assert len(files) == 30, len(files)
    summary = {
        "version": "0.3.36-alpha",
        "bytes": path.stat().st_size,
        "files": len(files),
        "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
        "md5": hashlib.md5(path.read_bytes()).hexdigest(),
        "crc": "passed",
        "lua_lf": "passed",
    }
    (EVIDENCE / "package-check.json").write_text(
        json.dumps(summary, indent=2) + "\n", encoding="utf-8", newline="\n"
    )
    print(json.dumps(summary, indent=2))
