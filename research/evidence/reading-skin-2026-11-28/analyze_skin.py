import collections
import hashlib
import json
import re
import subprocess
from pathlib import Path
from PIL import Image, ImageChops

ROOT = Path(__file__).parent
REPO = Path(r"D:\WORKTREE\opencode\月读\墨桥\旧开发\墨桥")
REFERENCE = Path(
    r"D:\WORKTREE\opencode\月读\appearance.koplugin\appearance.koplugin-master"
)
ADB = r"D:\WORKTREE\platform-tools-latest-windows\platform-tools\adb.exe"


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def image(name):
    return Image.open(ROOT / (name + ".png")).convert("RGB")


result = {
    "pixel_samples": [],
    "page_returns": [],
    "reference_sha256": {},
    "saved": {},
    "device_files": [],
}
for name, bg, fg in [
    ("27-day-applied", (232, 224, 208), (43, 36, 28)),
    ("33-night-reading", (32, 36, 42), (216, 204, 184)),
    ("35-restart-night", (32, 36, 42), (216, 204, 184)),
    ("41-custom-success", (36, 40, 50), (222, 212, 196)),
    ("44-off-night", (0, 0, 0), (255, 255, 255)),
    ("47-reenabled", (36, 40, 50), (222, 212, 196)),
    ("49-reset", (0, 0, 0), (255, 255, 255)),
    ("54-txt-night", (32, 36, 42), (216, 204, 184)),
    ("63-txt-green", (220, 232, 213), (37, 48, 37)),
]:
    counts = collections.Counter(image(name).crop((40, 100, 1400, 2460)).getdata())
    assert counts[bg] > 1000000, (name, "背景", counts[bg])
    assert counts[fg] > 10000, (name, "文字", counts[fg])
    result["pixel_samples"].append(
        {
            "image": name,
            "background": bg,
            "foreground": fg,
            "background_pixels": counts[bg],
            "foreground_pixels": counts[fg],
        }
    )
for before, after, different in [
    ("27-day-applied", "day-return", "day-next"),
    ("33-night-reading", "night-return", "night-next"),
    ("54-txt-night", "txt-return", "txt-next"),
]:
    box = (40, 100, 1400, 2460)
    first, returned, other = [image(n).crop(box) for n in (before, after, different)]
    same = ImageChops.difference(first, returned).getbbox() is None
    moved = ImageChops.difference(first, other).getbbox() is not None
    assert same and moved, (before, after, same, moved)
    result["page_returns"].append(
        {
            "before": before,
            "after": after,
            "different_page": different,
            "body_pixels_equal": same,
            "actually_changed_page": moved,
            "region": box,
        }
    )
for file in (
    "book/background_color.lua",
    "book/font_color.lua",
    "book/book.lua",
    "lib/common.lua",
    "LICENSE",
    "_meta.lua",
):
    result["reference_sha256"][file] = sha(REFERENCE / file)
for stem in ("before-restart", "after-reset", "txt-saved"):
    text = (ROOT / (stem + ".lua")).read_text(encoding="utf-8")
    match = re.search(r'\["inkbridge_color_device"\]\s*=\s*(true|false)', text)
    result["saved"][stem] = {
        "color_device": match.group(1) if match else None,
        "has_palette": '["inkbridge_reading_skin"]' in text,
    }
assert result["saved"]["before-restart"] == {
    "color_device": "true",
    "has_palette": True,
}
assert result["saved"]["after-reset"] == {"color_device": "true", "has_palette": False}
assert result["saved"]["txt-saved"] == {"color_device": "true", "has_palette": True}
for path in sorted((REPO / "inkbridge.koplugin").iterdir()):
    if path.is_file():
        raw = subprocess.run(
            [
                ADB,
                "-s",
                "emulator-5554",
                "exec-out",
                "cat",
                "/sdcard/koreader/plugins/inkbridge.koplugin/" + path.name,
            ],
            check=True,
            capture_output=True,
        ).stdout
        assert raw == path.read_bytes(), path.name
        result["device_files"].append({"name": path.name, "sha256": sha(path)})
raw = subprocess.run(
    [ADB, "-s", "emulator-5554", "exec-out", "cat", "/sdcard/koreader/crash.log"],
    check=True,
    capture_output=True,
).stdout
(ROOT / "crash-after.log").write_bytes(raw)
previous = (ROOT / "crash-before.log").read_bytes()
added = raw[len(previous) :] if raw.startswith(previous) else raw
assert b"inkbridge_reading_skin.lua:" not in added
assert b"inkbridge_reading_skin_ui.lua:" not in added
result["new_skin_traceback"] = False
result["material_unchanged"] = sha(REPO / "inkbridge.koplugin/inkbridge_material.lua")
assert (
    result["material_unchanged"]
    == "2c4e3bf0642a5cb8f2fc47f455aa2a253a2fdef8cacd82eb3346c377851a1b5d"
)
for path in list((REPO / "inkbridge.koplugin").glob("*.lua")) + list(
    (REPO / "tests").glob("*.lua")
):
    assert b"\r" not in path.read_bytes(), path.name
(ROOT / "metrics.json").write_text(
    json.dumps(result, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
)
print(
    json.dumps(
        {
            "pixel_scenes": len(result["pixel_samples"]),
            "page_returns": len(result["page_returns"]),
            "device_files": len(result["device_files"]),
            "saved": result["saved"],
            "metrics": str(ROOT / "metrics.json"),
        },
        ensure_ascii=False,
    )
)
