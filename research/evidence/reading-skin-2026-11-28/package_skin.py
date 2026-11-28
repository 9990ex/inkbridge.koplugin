import hashlib
import importlib.util
import json
import shutil
import zipfile
from pathlib import Path

ROOT = Path(__file__).parent
REPO = Path(r"D:\WORKTREE\opencode\月读\墨桥\旧开发\墨桥")
BUILDER = REPO.parent / "墨桥-samples/build_release.py"
spec = importlib.util.spec_from_file_location("ib_release_builder", BUILDER)
builder = importlib.util.module_from_spec(spec)
spec.loader.exec_module(builder)
target = builder.build()
assert builder.check(target) == 0
with zipfile.ZipFile(target) as z:
    assert z.testzip() is None
    for name in z.namelist():
        if name.endswith(".lua"):
            assert b"\r" not in z.read(name), name
result = {
    "package": str(target),
    "bytes": target.stat().st_size,
    "sha256": hashlib.sha256(target.read_bytes()).hexdigest(),
    "md5": hashlib.md5(target.read_bytes()).hexdigest(),
    "files": len(builder.source_manifest()),
    "zip_crc": True,
    "lua_lf": True,
    "manifest_and_sidecar": True,
    "source_files_equal": True,
}
(ROOT / "package-check.json").write_text(
    json.dumps(result, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
)
evidence = REPO / "research/evidence/reading-skin-2026-11-28"
evidence.mkdir(parents=True, exist_ok=True)
metrics = json.loads((ROOT / "metrics.json").read_text(encoding="utf-8"))
names = {row["image"] for row in metrics["pixel_samples"]}
for row in metrics["page_returns"]:
    names.update([row["before"], row["after"], row["different_page"]])
names.update(
    [
        "07-eink-display",
        "08-native",
        "15-conflict",
        "43-checked",
        "45-eink-hidden",
        "67-small-advanced",
        "69-small-presets",
        "75-final-custom-labels",
        "76-final-small-custom",
        "80-fixed-small-custom",
        "85-final-beige",
    ]
)
for name in sorted(names):
    shutil.copy2(ROOT / (name + ".png"), evidence / (name + ".png"))
for name in (
    "metrics.json",
    "package-check.json",
    "tests-final.txt",
    "analyze_skin.py",
    "adb_skin.py",
    "reading-skin-test.txt",
):
    shutil.copy2(ROOT / name, evidence / name)
print(json.dumps(result, ensure_ascii=False))
for artifact in evidence.iterdir():
    if artifact.suffix in (".json", ".txt", ".py", ".md"):
        artifact.write_text(
            artifact.read_text(encoding="utf-8"), encoding="utf-8", newline="\n"
        )
