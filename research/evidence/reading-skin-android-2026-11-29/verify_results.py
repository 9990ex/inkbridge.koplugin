"""检查本次实际安卓截图；不连接设备、不生成或替换测试画面。"""

import hashlib
import json
from pathlib import Path
import re

from PIL import Image

BASE = Path(__file__).parent
REGION = (0, 1120, 1440, 2490)
TOTAL = (REGION[2] - REGION[0]) * (REGION[3] - REGION[1])


def image(name):
    with Image.open(BASE / (name + ".png")) as source:
        assert source.size == (1440, 2560), (name, source.size)
        return source.convert("RGB").crop(REGION)


def rgb(value):
    return tuple(bytes.fromhex(value.removeprefix("#")))


results = {
    "region": REGION,
    "pixels": TOTAL,
    "palettes": {},
    "comparisons": {},
    "settings": {},
}
expected = {
    "0.3.35-epub-images0-cold": ("#DFDBD5", "#273347"),
    "0.3.35-epub-images0-reapply": ("#20242A", "#D8CCB8"),
    "0.3.36-epub-images0-cold": ("#20242A", "#D8CCB8"),
    "0.3.36-epub-images1-cold": ("#20242A", "#D8CCB8"),
    "0.3.36-epub-day": ("#E8E0D0", "#2B241C"),
    "epub-day-independent": ("#E8E0D0", "#2B241C"),
    "epub-day-preserved": ("#E8E0D0", "#2B241C"),
    "epub-night-custom": ("#242832", "#DED4C4"),
    "epub-custom-saved-restart": ("#242832", "#DED4C4"),
    "epub-color-device-off": ("#000000", "#FFFFFF"),
    "epub-color-device-on": ("#242832", "#DED4C4"),
    "epub-reset-night": ("#000000", "#FFFFFF"),
    "epub-reset-day": ("#FFFFFF", "#000000"),
    "0.3.36-txt-images0-cold": ("#20242A", "#D8CCB8"),
    "0.3.36-txt-images1-cold": ("#20242A", "#D8CCB8"),
    "txt-day": ("#E8E0D0", "#2B241C"),
}
for period in ["day", "night"]:
    for index, palette in enumerate(
        [
            ("#FFFFFF", "#000000"),
            ("#E8E0D0", "#2B241C"),
            ("#DCE8D5", "#253025"),
            ("#20242A", "#D8CCB8"),
        ]
    ):
        expected["epub-" + period + "-preset" + str(index)] = palette

for name, (background, foreground) in expected.items():
    colors = {color: count for count, color in image(name).getcolors(TOTAL)}
    bg, fg = colors.get(rgb(background), 0), colors.get(rgb(foreground), 0)
    assert bg > TOTAL * 0.6, (name, "background", bg)
    assert fg > 10000, (name, "foreground", fg)
    results["palettes"][name] = {
        "background": background,
        "background_pixels": bg,
        "foreground": foreground,
        "foreground_pixels": fg,
    }

pairs = [
    ("0.3.35-epub-images0-cold", "0.3.35-epub-images0-reapply", False),
    ("0.3.35-epub-images0-reapply", "0.3.36-epub-images0-cold", True),
    ("0.3.36-epub-images0-cold", "0.3.36-epub-images0-reapply", True),
    ("0.3.36-epub-images0-cold", "0.3.36-epub-images0-return", True),
    ("0.3.36-epub-images0-cold", "0.3.36-epub-night-return", True),
    ("0.3.36-epub-images0-cold", "0.3.36-epub-images-on-live", True),
    ("0.3.36-epub-images0-cold", "0.3.36-epub-images-off-live", True),
    ("0.3.36-epub-images0-cold", "0.3.36-epub-images0-saved-restart", True),
    ("0.3.36-epub-images1-cold", "0.3.36-epub-images1-reapply", True),
    ("epub-night-custom", "epub-custom-cancel", True),
    ("epub-night-custom", "epub-day-change-at-night", True),
    ("epub-night-custom", "epub-custom-night-return", True),
    ("epub-night-custom", "epub-color-device-on", True),
    ("epub-night-custom", "epub-custom-saved-restart", True),
    ("epub-reset-night", "epub-reset-night-return", True),
    ("0.3.36-txt-images0-cold", "0.3.36-txt-images0-reapply", True),
    ("0.3.36-txt-images0-cold", "txt-night-return", True),
    ("0.3.36-txt-images0-cold", "txt-night-saved-restart", True),
    ("txt-day", "txt-day-return", True),
    ("0.3.36-txt-images1-cold", "0.3.36-txt-images1-reapply", True),
    ("0.3.36-txt-images1-cold", "txt-images1-return", True),
]
for first, second, same in pairs:
    a, b = image(first).tobytes(), image(second).tobytes()
    assert (a == b) == same, (first, second)
    equal = (
        TOTAL
        if a == b
        else sum(a[i : i + 3] == b[i : i + 3] for i in range(0, len(a), 3))
    )
    results["comparisons"][first + " vs " + second] = {
        "equal_pixels": equal,
        "expected_same": same,
    }

# 要先真实翻到不同画面，才能把返回的相同画面认作翻页回归通过。
for first, next_page in [
    ("0.3.36-epub-images0-cold", "0.3.36-epub-images0-next"),
    ("0.3.36-txt-images0-cold", "txt-night-next"),
    ("txt-day", "txt-day-next"),
    ("0.3.36-txt-images1-cold", "txt-images1-next"),
]:
    assert image(first).tobytes() != image(next_page).tobytes(), (first, next_page)


def scalar(text, key):
    match = re.search(r'\["' + re.escape(key) + r'"\]\s*=\s*([^\n]+)', text)
    return match.group(1).rstrip(",").strip() if match else None


for label, kind, images in [
    ("images0-restart", "epub", "0"),
    ("custom-restart", "epub", "1"),
    ("reset-final", "epub", "1"),
    ("txt-restart", "txt", "0"),
]:
    settings = (BASE / (label + "-settings.lua")).read_text(encoding="utf-8")
    meta = (BASE / (label + "-" + kind + ".lua")).read_text(encoding="utf-8")
    assert scalar(meta, "copt_nightmode_images") == images
    assert scalar(settings, "night_mode") == "true"
    assert scalar(settings, "inkbridge_color_device") == "true"
    results["settings"][label] = {
        "night": True,
        "color_device": True,
        "images": int(images),
    }
    if label == "reset-final":
        assert '["inkbridge_reading_skin"]' not in settings
        results["settings"][label]["palette"] = None
    else:
        start = settings.index('["inkbridge_reading_skin"]')
        section = settings[start : settings.index('["keyboard', start)]
        day = re.search(r'\["day"\]\s*=\s*\{([^}]+)', section).group(1)
        night = re.search(r'\["night"\]\s*=\s*\{([^}]+)', section).group(1)
        assert "#E8E0D0" in day and "#2B241C" in day
        palette = (
            ("#242832", "#DED4C4")
            if label == "custom-restart"
            else ("#20242A", "#D8CCB8")
        )
        assert all(color in night for color in palette)
        results["settings"][label]["day"] = ["#E8E0D0", "#2B241C"]
        results["settings"][label]["night_colors"] = palette

results["package_sha256"] = hashlib.sha256(
    (
        Path("D:/WORKTREE/opencode/月读/墨桥/旧开发/墨桥")
        / "releases/inkbridge.moon.koplugin-v0.3.36-alpha.zip"
    ).read_bytes()
).hexdigest()
(BASE / "metrics.json").write_text(
    json.dumps(results, ensure_ascii=False, indent=2) + "\n",
    encoding="utf-8",
    newline="\n",
)
print(
    "PASS:",
    len(expected),
    "palette checks;",
    len(pairs),
    "image comparisons; 4 genuine page turns; 4 saved configurations",
)
print("Body region:", REGION, "pixels:", TOTAL)
