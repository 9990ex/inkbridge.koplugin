import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

BASE = Path("/mnt/c/Users/burn/AppData/Local/Temp/opencode/ib-skin-audit-20261129")
LAB = Path("/home/nvidia/ib-skin-audit-20261129")
REPO = Path("/mnt/d/WORKTREE/opencode/月读/墨桥/旧开发/墨桥")
RUNTIME = Path("/mnt/d/WORKTREE/opencode/月读/Koreader/release-v2026.07.1/lib/koreader")
OLD = Path("/home/nvidia/ib-skin-wsl-20261129")


def request(code):
    response = BASE / "response.json"
    response.unlink(missing_ok=True)
    tmp = BASE / "request.tmp"
    tmp.write_text(code, encoding="utf-8")
    tmp.replace(BASE / "request.lua")
    for _ in range(150):
        if response.exists():
            try:
                result = json.loads(response.read_text())
                break
            except json.JSONDecodeError:
                pass
        time.sleep(0.1)
    else:
        raise RuntimeError("Isolated runtime did not respond")
    assert result["ok"], result
    return result.get("result")


def shot(name):
    capture = Path("/mnt/c/Users/burn/AppData/Local/Temp/opencode/ib-wsl-skin-20261129")
    subprocess.run(
        ["python3", str(capture / "ui.py"), "shot", "audit-" + name], check=True
    )
    shutil.copy(capture / ("audit-" + name + ".png"), BASE / (name + ".png"))


def start(label):
    if not LAB.exists():
        (LAB / "plugins").mkdir(parents=True)
        (LAB / "patches").mkdir()
        shutil.copy(OLD / "test.epub", LAB / "test.epub")
        shutil.copytree(OLD / "test.sdr", LAB / "test.sdr")
        metadata = LAB / "test.sdr/metadata.epub.lua"
        text = metadata.read_text().replace(
            '["copt_nightmode_images"] = 1', '["copt_nightmode_images"] = 0'
        )
        assert '["copt_nightmode_images"] = 0' in text
        metadata.write_text(text)
        (LAB / "settings.reader.lua").write_text(
            'return { language="zh_CN", color_rendering=true, inkbridge_color_device=true, inkbridge_home_auto=false, night_mode=true, inkbridge_reading_skin={night={background="#20242A",foreground="#D8CCB8"}} }\n'
        )
    shutil.copytree(
        REPO / "inkbridge.koplugin",
        LAB / "plugins/inkbridge.koplugin",
        dirs_exist_ok=True,
    )
    shutil.copy(BASE / "control.lua", LAB / "patches/2-audit-control.lua")
    if len(sys.argv) > 3:
        value = int(sys.argv[3])
        assert value in (0, 1)
        metadata = LAB / "test.sdr/metadata.epub.lua"
        text = metadata.read_text()
        for old_value in (0, 1):
            text = text.replace(
                '["copt_nightmode_images"] = ' + str(old_value),
                '["copt_nightmode_images"] = ' + str(value),
            )
        metadata.write_text(text)
    env = dict(
        os.environ,
        KO_MULTIUSER="1",
        KO_HOME=str(LAB),
        DISPLAY=":0",
        SDL_VIDEODRIVER="x11",
        SDL_RENDER_DRIVER="software",
        LIBGL_ALWAYS_SOFTWARE="1",
        GALLIUM_DRIVER="llvmpipe",
        EMULATE_READER_W="605",
        EMULATE_READER_H="921",
    )
    with open(LAB / (label + ".log"), "wb") as log:
        p = subprocess.Popen(
            ["./luajit", "./reader.lua", str(LAB / "test.epub")],
            cwd=RUNTIME,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=log,
            stderr=log,
            start_new_session=True,
        )
    (BASE / "pid.txt").write_text(str(p.pid))
    state = request("return IBAUDIT.state()")
    print(json.dumps(state, ensure_ascii=False))
    (BASE / (label + ".json")).write_text(
        json.dumps(state, ensure_ascii=False, indent=2)
    )
    shot(label + "-cold")
    request("IBAUDIT.ui().typeset:onApplyStyleSheet(); return IBAUDIT.state()")
    time.sleep(0.5)
    shot(label + "-reapply")


if sys.argv[1] == "start":
    start(sys.argv[2])
elif sys.argv[1] == "quit":
    print(request("return IBAUDIT.quit()"))
elif sys.argv[1] == "exercise":
    for on in ("true", "false"):
        state = request(
            "local u=IBAUDIT.ui(); assert(u.typeset:onToggleNightmodeImages("
            + on
            + ") == true); return IBAUDIT.state()"
        )
        time.sleep(0.5)
        (BASE / ("images-" + on + ".json")).write_text(
            json.dumps(state, ensure_ascii=False, indent=2)
        )
        shot("images-" + on)
    state = request(
        'IBAUDIT.ui():handleEvent(require("ui/event"):new("SetNightMode", false)); return IBAUDIT.state()'
    )
    time.sleep(0.5)
    shot("day-unset")
    print(json.dumps(state, ensure_ascii=False))
    state = request(
        'IBAUDIT.ui():handleEvent(require("ui/event"):new("SetNightMode", true)); return IBAUDIT.state()'
    )
    time.sleep(0.5)
    shot("night-return")
    print(json.dumps(state, ensure_ascii=False))
elif sys.argv[1] == "eval":
    print(json.dumps(request(sys.argv[2]), ensure_ascii=False))
