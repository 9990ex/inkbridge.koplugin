"""收集模拟器结果并恢复已备份的阅读配置；不回退已验证的0.3.36插件。"""

import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time

import android_audit as audit

BASE = Path(__file__).parent
REPO = audit.REPO
EVIDENCE = REPO / "research/evidence/reading-skin-android-2026-11-29"

if sys.argv[1] == "restore":
    audit.adb("shell", "am", "force-stop", audit.PKG)
    restored = {}
    for local, remote in [
        ("settings-before.lua", "/sdcard/koreader/settings.reader.lua"),
        ("history-before.lua", "/sdcard/koreader/history.lua"),
    ]:
        source = (BASE / local).read_bytes()
        audit.adb("push", BASE / local, remote)
        assert audit.adb("exec-out", "cat", remote) == source
        restored[remote.rsplit("/", 1)[1]] = hashlib.sha256(source).hexdigest()
    audit.verify_plugin("0.3.36")
    actual = (
        audit.adb(
            "shell", "find", "/sdcard/koreader/plugins/inkbridge.koplugin", "-type", "f"
        )
        .decode()
        .splitlines()
    )
    assert len(actual) == 29, len(actual)
    # 不保存整个系统logcat，以免夹带无关应用信息。
    log = audit.adb(
        "logcat", "-d", "-v", "threadtime", "-s", "KOReader", "AndroidRuntime"
    ).decode("utf-8", errors="replace")
    (BASE / "android-filtered.log").write_text(log, encoding="utf-8", newline="\n")
    crash = subprocess.run(
        [
            audit.ADB,
            "-s",
            audit.SERIAL,
            "pull",
            "/sdcard/koreader/crash.log",
            str(BASE / "crash-after.log"),
        ],
        capture_output=True,
    )
    (BASE / "crash-log-status.json").write_text(
        json.dumps(
            {
                "crash_log_existed_before": (BASE / "crash-before.log").exists(),
                "crash_log_exists_after": crash.returncode == 0,
            },
            indent=2,
        )
        + "\n",
        encoding="utf-8",
        newline="\n",
    )
    package = audit.adb("shell", "dumpsys", "package", audit.PKG).decode(
        "utf-8", errors="replace"
    )
    version = re.search(r"versionName=([^\s]+)", package).group(1)
    summary = {
        "serial": audit.SERIAL,
        "android": audit.adb("shell", "getprop", "ro.build.version.release")
        .decode()
        .strip(),
        "koreader": version,
        "display": audit.adb("shell", "wm", "size").decode().strip(),
        "restored_files_before_relaunch": restored,
        "installed_version": "0.3.36-alpha",
        "installed_files": 29,
        "sync_target_present_in_original": False,
        "test_book_directory": audit.REMOTE,
        "crash_log_exists_after": crash.returncode == 0,
    }
    (BASE / "device-final.json").write_text(
        json.dumps(summary, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
        newline="\n",
    )
    audit.adb("shell", "monkey", "-p", audit.PKG, "1")
    time.sleep(5)
    audit.capture("26-restored-original-reading")
    print(json.dumps(summary, ensure_ascii=False))
elif sys.argv[1] == "evidence":
    metrics = json.loads((BASE / "metrics.json").read_text(encoding="utf-8"))
    names = set(metrics["palettes"])
    for key in metrics["comparisons"]:
        names.update(key.split(" vs "))
    names.update(
        [
            "0.3.36-epub-images0-next",
            "txt-night-next",
            "txt-day-next",
            "txt-images1-next",
            "10-native-image-setting",
            "11-native-images-on",
            "12-native-images-off",
            "17-invalid-custom",
            "19-valid-custom-fields",
            "20-custom-saved-fields",
            "21-monochrome-menu",
        ]
    )
    EVIDENCE.mkdir(parents=True, exist_ok=True)
    for name in sorted(names):
        shutil.copy(BASE / (name + ".png"), EVIDENCE / (name + ".png"))
    for name in [
        "metrics.json",
        "device-final.json",
        "crash-log-status.json",
        "installed-0.3.35.json",
        "installed-0.3.36.json",
        "android_audit.py",
        "verify_results.py",
        "finalize.py",
    ]:
        shutil.copy(BASE / name, EVIDENCE / name)
    print("Saved", len(names), "original screenshots and verification data")
else:
    raise ValueError(sys.argv[1])
