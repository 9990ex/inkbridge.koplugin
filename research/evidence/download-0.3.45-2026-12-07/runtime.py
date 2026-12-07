"""真实WSL KOReader与回环HTTP测试；仅使用新建隔离配置。"""

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote

SOURCE = Path("/mnt/d/WORKTREE/opencode/月读/墨桥")
RUNTIME = SOURCE.parent / "Koreader/release-v2026.07.1/lib/koreader"
EVIDENCE = Path(__file__).resolve().parent
BASE = Path("/home/nvidia/ib-download-0345-20261207-v4")
assert not BASE.exists(), "不覆盖已有实验目录"
BASE.mkdir()
requests = []


def original_hashes():
    root = Path("/home/nvidia/koreader-dev")
    paths = [root / "settings.reader.lua", root / "history.lua"]
    paths += sorted((root / "plugins/inkbridge.koplugin").glob("*"))
    return {
        str(p): hashlib.sha256(p.read_bytes()).hexdigest() for p in paths if p.is_file()
    }


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        path = unquote(self.path)
        requests.append({"method": "GET", "path": path})
        body = (
            b"hello world\n"
            if path.endswith("正常书籍.txt")
            else b"x" * (200000 if path.endswith("slow.txt") else 50000)
        )
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            if path.endswith("slow.txt"):
                for start in range(0, len(body), 1000):
                    self.wfile.write(body[start : start + 1000])
                    self.wfile.flush()
                    time.sleep(0.05)
            else:
                self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
before = original_hashes()
try:
    root = BASE / "profile"
    root.mkdir()
    shutil.copytree(SOURCE / "inkbridge.koplugin", root / "plugins/inkbridge.koplugin")
    probe = root / "plugins/downloadprobe.koplugin"
    probe.mkdir()
    shutil.copy2(EVIDENCE / "probe.lua", probe / "main.lua")
    (probe / "_meta.lua").write_text(
        'return {fullname="下载隔离验证",description="仅测试"}', encoding="utf-8"
    )
    (root / "test.txt").write_text(
        "\n\n".join("这是隔离验证的正文，不修改用户书籍。" for _ in range(200)),
        encoding="utf-8",
    )
    (root / "settings.reader.lua").write_text(
        'return {language="zh_CN",last_migration_date=20260731,inkbridge_home_auto=false,'
        "inkbridge_auto_check=false,inkbridge_auto_upload=false,inkbridge_moon_auto_push=false,"
        f'extra_plugin_paths={{"{root}/plugins"}},plugins_disabled={{book=true}}}}',
        encoding="utf-8",
    )
    env = dict(
        os.environ,
        KO_MULTIUSER="1",
        KO_HOME=str(root),
        DISPLAY=":0",
        SDL_VIDEODRIVER="x11",
        SDL_RENDER_DRIVER="software",
        LIBGL_ALWAYS_SOFTWARE="1",
        GALLIUM_DRIVER="llvmpipe",
        EMULATE_READER_W="605",
        EMULATE_READER_H="921",
        IB_PLUGIN_DIR=str(root / "plugins/inkbridge.koplugin"),
        IB_LAB_URL=f"http://127.0.0.1:{server.server_port}",
    )
    with (root / "runtime.log").open("wb") as log:
        result = subprocess.run(
            ["./luajit", "./reader.lua", str(root / "test.txt")],
            cwd=RUNTIME,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=log,
            stderr=subprocess.STDOUT,
            timeout=60,
        )
    data = json.loads((root / "evidence.json").read_text())
    assert result.returncode == 0 and "error" not in data, data
    assert len(data["checks"]) == 7, data
    assert len(requests) == 3, requests
    assert original_hashes() == before, "用户原配置发生变化"
    settings = (root / "settings.reader.lua").read_text()
    assert "inkbridge_library_downloads" in settings and "正常书籍.txt" in settings
    data.update(
        http=requests,
        original_profile_unchanged=True,
        original_profile_files=len(before),
        runtime_exit_code=result.returncode,
        binding_saved=True,
    )
    (EVIDENCE / "audit.json").write_text(
        json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    shutil.copy2(root / "library.png", EVIDENCE / "library.png")
    # 仓库保留去行尾空白的日志，原始字节仍在隔离KO_HOME中。
    (EVIDENCE / "runtime.log").write_text(
        "\n".join(
            line.rstrip() for line in (root / "runtime.log").read_text().splitlines()
        )
        + "\n",
        encoding="utf-8",
    )
    print(json.dumps(data, ensure_ascii=False, indent=2))
finally:
    server.shutdown()
    server.server_close()
