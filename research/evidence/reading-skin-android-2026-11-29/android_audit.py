"""本轮安卓模拟器配色验证；仅操作固定测试目录与已备份的模拟器插件配置。"""

import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
import zipfile

from PIL import Image

BASE = Path(__file__).parent
REPO = Path("D:/WORKTREE/opencode/月读/墨桥/旧开发/墨桥")
ADB = "D:/WORKTREE/platform-tools-latest-windows/platform-tools/adb.exe"
SERIAL = "emulator-5554"
PKG = "org.koreader.launcher.fdroid"
REMOTE = "/sdcard/ib-android-audit-0336"
DISTRO = "Nvidia_SDKM_Ubuntu_22.04_JetPack_6.2.3"


def adb(*args, check=True):
    result = subprocess.run(
        [ADB, "-s", SERIAL, *map(str, args)], capture_output=True, check=check
    )
    return result.stdout


def capture(name):
    path = BASE / (name + ".png")
    path.write_bytes(adb("exec-out", "screencap", "-p"))
    with Image.open(path) as image:
        image.resize((720, round(image.height * 720 / image.width))).save(
            BASE / (name + "-720.png")
        )
    print(path)


def tap(x, y):
    size = adb("shell", "wm", "size").decode()
    width = int(re.findall(r"(\d+)x\d+", size)[-1])
    scale = width / 720
    adb("shell", "input", "tap", round(float(x) * scale), round(float(y) * scale))
    time.sleep(0.6)


def display_menu():
    for x, y in [(360, 40), (30, 30), (500, 125), (360, 520)]:
        tap(x, y)


def preset(index, night=True):
    display_menu()
    tap(570 if night else 360, 570)
    tap(*[(148, 570), (360, 570), (570, 570), (148, 665)][index])


def native_night_toggle():
    for x, y in [(360, 40), (355, 30), (120, 215), (50, 704)]:
        tap(x, y)


def setting(text, key, value):
    encoded = (
        str(value).lower()
        if isinstance(value, bool)
        else json.dumps(value, ensure_ascii=False)
    )
    pattern = r'\["' + re.escape(key) + r'"\]\s*=\s*(?:"[^"\n]*"|true|false|\d+),'
    replacement = '["' + key + '"] = ' + encoded + ","
    if re.search(pattern, text):
        return re.sub(pattern, lambda _: replacement, text, count=1)
    return text.replace("return {", "return {\n" + replacement, 1)


def deploy(version):
    package = REPO / ("releases/inkbridge.moon.koplugin-v" + version + "-alpha.zip")
    staged = BASE / ("stage-" + version)
    with zipfile.ZipFile(package) as archive:
        assert archive.testzip() is None
        for info in archive.infolist():
            if info.filename.startswith("inkbridge.koplugin/"):
                archive.extract(info, staged)
    adb("push", staged / "inkbridge.koplugin", "/sdcard/koreader/plugins/")
    verify_plugin(version)


def verify_plugin(version):
    package = REPO / ("releases/inkbridge.moon.koplugin-v" + version + "-alpha.zip")
    results = {}
    with zipfile.ZipFile(package) as archive:
        for info in archive.infolist():
            if info.is_dir() or not info.filename.startswith("inkbridge.koplugin/"):
                continue
            relative = info.filename.split("/", 1)[1]
            actual = adb(
                "exec-out",
                "cat",
                "/sdcard/koreader/plugins/inkbridge.koplugin/" + relative,
            )
            expected = archive.read(info.filename)
            assert actual == expected, relative
            results[relative] = hashlib.sha256(actual).hexdigest()
    (BASE / ("installed-" + version + ".json")).write_text(
        json.dumps(results, indent=2) + "\n", encoding="utf-8", newline="\n"
    )
    print("Installed package verified:", version, len(results), "files")


def prepare():
    assert not (BASE / "settings-before.lua").exists(), "已有备份，不重复覆盖"
    current = adb("exec-out", "cat", "/sdcard/koreader/settings.reader.lua")
    assert b"inkbridge_webdav_server" not in current, (
        "已有同步目标，必须先重新设计隔离方法"
    )
    (BASE / "settings-before.lua").write_bytes(current)
    for remote, local in [
        ("/sdcard/koreader/history.lua", "history-before.lua"),
        ("/sdcard/koreader/crash.log", "crash-before.log"),
    ]:
        result = subprocess.run(
            [ADB, "-s", SERIAL, "pull", remote, str(BASE / local)], capture_output=True
        )
        print(local, "saved" if result.returncode == 0 else "absent")
    adb("pull", "/sdcard/koreader/plugins/inkbridge.koplugin", BASE / "plugin-before")
    capture("00-before")
    adb("shell", "am", "force-stop", PKG)
    adb("shell", "mkdir", "-p", REMOTE + "/test.sdr")
    for source, target in [
        ("test.epub", "test.epub"),
        ("test.sdr/metadata.epub.lua", "metadata-base.lua"),
    ]:
        subprocess.run(
            [
                "wsl.exe",
                "-d",
                DISTRO,
                "cp",
                "/home/nvidia/ib-skin-audit-20261129/" + source,
                "/mnt/c/Users/burn/AppData/Local/Temp/opencode/ib-android-audit-0336/"
                + target,
            ],
            check=True,
        )
    adb("push", BASE / "test.epub", REMOTE + "/test.epub")
    text = "".join(
        "第%d段：这是墨桥阅读配色的安卓模拟器测试。正文用于核对日间夜间颜色、翻页返回和重启保存。\n\n"
        % i
        for i in range(1, 240)
    )
    (BASE / "test.txt").write_text(text, encoding="utf-8", newline="\n")
    adb("push", BASE / "test.txt", REMOTE + "/test.txt")
    print("Backup and isolated book copies ready")


def cold(version, images, kind="epub"):
    adb("shell", "am", "force-stop", PKG)
    deploy(version)
    text = (BASE / "settings-before.lua").read_text(encoding="utf-8")
    for key, value in {
        "start_with": "last",
        "lastfile": REMOTE + "/test." + kind,
        "night_mode": True,
        "inkbridge_color_device": True,
        "inkbridge_home_auto": False,
        "color_rendering": True,
        "inkbridge_auto_check": False,
    }.items():
        text = setting(text, key, value)
    palette = '\n["inkbridge_reading_skin"] = { day={background="#E8E0D0",foreground="#2B241C"}, night={background="#20242A",foreground="#D8CCB8"} },\n'
    # 删除旧两时段配色块后放入确定的测试配置，保留所有其他设置。
    start = text.find('["inkbridge_reading_skin"]')
    if start >= 0:
        begin = text.index("{", start)
        depth, end = 0, begin
        for end in range(begin, len(text)):
            if text[end] == "{":
                depth += 1
            elif text[end] == "}":
                depth -= 1
                if depth == 0:
                    break
        text = text[:start] + text[end + 2 :]
    text = text.replace("return {", "return {" + palette, 1)
    settings_path = BASE / "settings-test.lua"
    settings_path.write_text(text, encoding="utf-8", newline="\n")
    adb("push", settings_path, "/sdcard/koreader/settings.reader.lua")
    if kind == "epub":
        meta = (BASE / "metadata-base.lua").read_text(encoding="utf-8")
        meta = setting(meta, "copt_nightmode_images", int(images))
    else:
        meta = (
            'return { ["copt_nightmode_images"]='
            + str(images)
            + ', ["percent_finished"]=0, }\n'
        )
    metadata_path = BASE / ("metadata." + kind + ".lua")
    metadata_path.write_text(meta, encoding="utf-8", newline="\n")
    adb("push", metadata_path, REMOTE + "/test.sdr/metadata." + kind + ".lua")
    adb("shell", "monkey", "-p", PKG, "1")
    time.sleep(5)
    capture(version + "-" + kind + "-images" + str(images) + "-cold")


if __name__ == "__main__":
    command = sys.argv[1]
    if command == "prepare":
        prepare()
    elif command == "cold":
        cold(
            sys.argv[2], int(sys.argv[3]), sys.argv[4] if len(sys.argv) > 4 else "epub"
        )
    elif command == "tap":
        tap(sys.argv[2], sys.argv[3])
        capture(sys.argv[4])
    elif command == "key":
        adb("shell", "input", "keyevent", sys.argv[2])
        time.sleep(0.7)
        capture(sys.argv[3])
    elif command == "shot":
        capture(sys.argv[2])
    elif command == "verify":
        verify_plugin(sys.argv[2])
    elif command == "saved":
        for remote, local in [
            ("/sdcard/koreader/settings.reader.lua", sys.argv[2] + "-settings.lua"),
            (REMOTE + "/test.sdr/metadata.epub.lua", sys.argv[2] + "-epub.lua"),
            (REMOTE + "/test.sdr/metadata.txt.lua", sys.argv[2] + "-txt.lua"),
        ]:
            data = adb("exec-out", "cat", remote, check=False)
            if data:
                (BASE / local).write_bytes(data)
        print("Saved settings and isolated metadata")
    elif command == "restart":
        adb("shell", "am", "force-stop", PKG)
        adb("shell", "monkey", "-p", PKG, "1")
        time.sleep(5)
        capture(sys.argv[2])
    elif command == "preset":
        preset(int(sys.argv[2]), sys.argv[3] == "night")
        capture(sys.argv[4])
    elif command == "turn":
        tap(680, 650)
        capture(sys.argv[2] + "-next")
        tap(35, 650)
        capture(sys.argv[2] + "-return")
    else:
        raise ValueError(command)
