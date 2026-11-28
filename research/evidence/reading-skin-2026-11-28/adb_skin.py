import hashlib
import json
import re
import subprocess
import shutil
import sys
import time
import urllib.parse
from pathlib import Path
from PIL import Image

ROOT = Path(__file__).parent
REPO = Path(r"D:\WORKTREE\opencode\月读\墨桥\旧开发\墨桥")
ADB = r"D:\WORKTREE\platform-tools-latest-windows\platform-tools\adb.exe"
PKG = "org.koreader.launcher.fdroid"


def adb(*args):
    return subprocess.run(
        [ADB, "-s", "emulator-5554", *map(str, args)], check=True, capture_output=True
    ).stdout


def capture(name):
    p = ROOT / (name + ".png")
    p.write_bytes(adb("exec-out", "screencap", "-p"))
    Image.open(p).resize((720, 1280)).save(ROOT / (name + "-720.png"))
    print(str(p))


def setting(text, key, value):
    encoded = str(value).lower() if isinstance(value, bool) else json.dumps(value)
    pattern = r'\["' + re.escape(key) + r'"\]\s*=\s*(?:"[^"\n]*"|true|false),'
    replacement = '["' + key + '"] = ' + encoded + ","
    if re.search(pattern, text):
        return re.sub(pattern, lambda _: replacement, text, count=1)
    return text.replace("return {", "return {\n" + replacement, 1)


action = sys.argv[1]
if action == "stage":
    adb("shell", "am", "force-stop", PKG)
    for remote, local in [
        ("/sdcard/koreader/settings.reader.lua", "reader-before.lua"),
        ("/sdcard/koreader/crash.log", "crash-before.log"),
    ]:
        path = ROOT / local
        if not path.exists():
            path.write_bytes(adb("exec-out", "cat", remote))
    original = (ROOT / "reader-before.lua").read_text(encoding="utf-8")
    assert "inkbridge_webdav_server" not in original, "测试环境已有同步目标，应先隔离"
    text = original
    for k, v in {
        "inkbridge_color_device": False,
        "inkbridge_auto_check": False,
        "start_with": "last",
        "night_mode": False,
    }.items():
        text = setting(text, k, v)
    path = ROOT / "reader-test.lua"
    path.write_text(text, encoding="utf-8", newline="\n")
    adb("push", path, "/sdcard/koreader/settings.reader.lua")
    staged = ROOT / "inkbridge.koplugin"
    shutil.copytree(REPO / "inkbridge.koplugin", staged, dirs_exist_ok=True)
    adb("push", staged, "/sdcard/koreader/plugins/")
    adb("shell", "monkey", "-p", PKG, "1")
    time.sleep(4)
    capture("01-staged")
elif action == "deploy":
    adb("shell", "am", "force-stop", PKG)
    staged = ROOT / "inkbridge.koplugin"
    shutil.copytree(REPO / "inkbridge.koplugin", staged, dirs_exist_ok=True)
    adb("push", staged, "/sdcard/koreader/plugins/")
    adb("shell", "monkey", "-p", PKG, "1")
    time.sleep(4)
    capture("deployed")
elif action == "open-epub":
    text = (ROOT / "reader-before.lua").read_text(encoding="utf-8")
    match = re.search(r'\["lastfile"\]\s*=\s*"([^"\n]+)"', text)
    assert match
    uri = "file://" + urllib.parse.quote(match.group(1))
    adb(
        "shell",
        "am",
        "start",
        "-W",
        "-a",
        "android.intent.action.VIEW",
        "-d",
        uri,
        "-t",
        "application/epub+zip",
        "-p",
        PKG,
    )
    time.sleep(3)
    capture(sys.argv[2])
elif action == "isolate":
    adb("shell", "am", "force-stop", PKG)
    adb("shell", "mkdir", "-p", "/sdcard/ib-skin-0335")
    adb(
        "shell",
        "mv",
        "/sdcard/koreader/plugins/appearance.koplugin",
        "/sdcard/ib-skin-0335/appearance.koplugin",
    )
    adb("shell", "monkey", "-p", PKG, "1")
    time.sleep(4)
    capture("02-isolated")
elif action == "tap":
    adb("shell", "input", "tap", sys.argv[2], sys.argv[3])
    time.sleep(0.8)
    capture(sys.argv[4])
elif action == "key":
    adb("shell", "input", "keyevent", sys.argv[2])
    time.sleep(0.8)
    capture(sys.argv[3])
elif action == "shot":
    capture(sys.argv[2])
elif action == "restart":
    adb("shell", "am", "force-stop", PKG)
    adb("shell", "monkey", "-p", PKG, "1")
    time.sleep(4)
    capture(sys.argv[2])
elif action == "saved":
    path = ROOT / (sys.argv[2] + ".lua")
    path.write_bytes(adb("exec-out", "cat", "/sdcard/koreader/settings.reader.lua"))
    print(str(path))
elif action == "display":
    for x, y in [(720, 80), (60, 60), (1000, 250), (720, 1040)]:
        adb("shell", "input", "tap", x, y)
        time.sleep(0.5)
    capture(sys.argv[2])
elif action == "exit":
    for x, y in [(720, 80), (1375, 60), (160, 1165)]:
        adb("shell", "input", "tap", x, y)
        time.sleep(0.6)
    time.sleep(1)
    capture(sys.argv[2])
elif action == "night-menu":
    for x, y in [(720, 80), (845, 60)]:
        adb("shell", "input", "tap", x, y)
        time.sleep(0.5)
    capture(sys.argv[2])
elif action == "custom":
    for y, color in [(1215, sys.argv[2]), (1340, sys.argv[3])]:
        adb("shell", "input", "tap", "500", y)
        adb("shell", "input", "keyevent", "123")
        adb("shell", "input", "keyevent", *(["67"] * 9))
        adb("shell", "input", "text", color)
    adb("shell", "input", "tap", "1000", "1480")
    time.sleep(1)
    capture(sys.argv[4])
elif action == "custom-clear":
    # 从第一个输入框的剪贴板面板开始；使用 KOReader 原生“删除全部”。
    adb("shell", "input", "tap", "440", "1525")
    adb("shell", "input", "text", sys.argv[2])
    adb("shell", "input", "swipe", "500", "1340", "500", "1340", "1200")
    time.sleep(0.4)
    adb("shell", "input", "tap", "440", "1525")
    adb("shell", "input", "text", sys.argv[3])
    adb("shell", "input", "tap", "1000", "1480")
    time.sleep(1)
    capture(sys.argv[4])
elif action == "turn":
    adb("shell", "input", "tap", "1370", "1300")
    time.sleep(1)
    capture(sys.argv[2] + "-next")
    adb("shell", "input", "tap", "70", "1300")
    time.sleep(1)
    capture(sys.argv[2] + "-return")
    print("翻页及返回完成")
else:
    raise ValueError(action)
