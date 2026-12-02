"""0.3.40 隔离运行验证：真实 KOReader + 只监听回环地址的临时 DAV。"""

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import threading
from email.utils import formatdate
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote
from xml.sax.saxutils import escape

BASE = Path("/home/nvidia/ib-review-0340-20261202-v5")
SOURCE = Path("/mnt/d/WORKTREE/opencode/月读/墨桥/旧开发/墨桥")
RUNTIME = Path("/mnt/d/WORKTREE/opencode/月读/Koreader/release-v2026.07.1/lib/koreader")
EVIDENCE = Path(__file__).resolve().parent
assert not BASE.exists(), "实验目录已存在，不覆盖"
BASE.mkdir()
requests, files, properties = [], {}, {}


def original_hashes():
    root = Path("/home/nvidia/koreader-dev")
    paths = [root / "settings.reader.lua", root / "history.lua"]
    paths += sorted((root / "plugins/inkbridge.koplugin").glob("*"))
    return {
        str(p.relative_to(root)): hashlib.sha256(p.read_bytes()).hexdigest()
        for p in paths
        if p.is_file()
    }


before = original_hashes()


def etag(path):
    value = '"' + hashlib.sha256(files[path]).hexdigest() + '"'
    return "W/" + value if path.startswith("/weak/") else value


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, code, body=b"", headers=None):
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def record(self, code):
        requests.append(
            {
                "method": self.command,
                "path": unquote(self.path),
                "code": code,
                "if_match": self.headers.get("If-Match"),
            }
        )

    def do_POST(self):
        assert self.path.startswith("/__fixture/")
        group = self.path.rsplit("/", 1)[1]
        value = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        count = 5 if group == "prune" else 1
        for i in range(count):
            data = dict(value, dl="Lab", t=1796200000 + i)
            path = f"/{group}/Lab-1202-12000{i}-Lab.{value['id'][:8]}.InkBridge.txt"
            files[path] = json.dumps(data, ensure_ascii=False).encode()
            properties[path] = 1796200000 + i
        if group == "safe":
            path = f"/safe/Collision-1202-120059-Lab.{value['id'][:8]}.InkBridge.txt"
            files[path] = json.dumps(
                dict(value, id=value["id"][:8] + "f" * 24)
            ).encode()
            properties[path] = 1796200006
        self.reply(204)

    def do_PROPFIND(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        root = unquote(self.path).rstrip("/")
        parts = ['<?xml version="1.0"?><d:multistatus xmlns:d="DAV:">']
        for path in [root + "/"] + sorted(p for p in files if p.startswith(root + "/")):
            data = files.get(path, b"")
            kind = "<d:collection/>" if path.endswith("/") else ""
            parts.append(
                f"<d:response><d:href>{escape(path)}</d:href><d:propstat><d:prop>"
                f"<d:resourcetype>{kind}</d:resourcetype><d:getcontentlength>{len(data)}</d:getcontentlength>"
                f"<d:getlastmodified>{formatdate(properties.get(path, 1796200000), usegmt=True)}</d:getlastmodified>"
                "</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
            )
        parts.append("</d:multistatus>")
        self.record(207)
        self.reply(207, "".join(parts).encode())

    def do_GET(self):
        path = unquote(self.path)
        code = 200 if path in files else 404
        self.record(code)
        self.reply(
            code, files.get(path, b""), {"ETag": etag(path)} if code == 200 else {}
        )

    def do_DELETE(self):
        path = unquote(self.path)
        if path.startswith("/race/"):
            files[path] += b" "
        if path not in files:
            code = 404
        elif self.headers.get("If-Match") != etag(path):
            code = 412
        else:
            code = 204
            del files[path]
        self.record(code)
        self.reply(code)

    def do_PUT(self):
        self.record(405)
        self.reply(405)


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
try:
    root = BASE / "profile"
    root.mkdir()
    shutil.copytree(SOURCE / "inkbridge.koplugin", root / "plugins/inkbridge.koplugin")
    probe = root / "plugins/reviewprobe.koplugin"
    probe.mkdir()
    shutil.copy2(EVIDENCE / "probe.lua", probe / "main.lua")
    (probe / "_meta.lua").write_text(
        'return {fullname="隔离审查探针",description="仅测试"}', encoding="utf-8"
    )
    text = "\n\n".join(
        f"这是隔离验证专用第{i}段。夜色中书桥连接了两岸，读者沿着清晰的正文继续前进。"
        "每次同步都应核对书籍身份，取消不改变阅读位置。"
        for i in range(1, 241)
    )
    (root / "test.txt").write_text(text, encoding="utf-8")
    settings = (
        'return {language="zh_CN",last_migration_date=20260731,inkbridge_home_auto=false,'
        "inkbridge_auto_check=false,inkbridge_moon_auto_push=false,inkbridge_auto_upload=false,"
        f'extra_plugin_paths={{"{root}/plugins"}},plugins_disabled={{book=true}}}}'
    )
    (root / "settings.reader.lua").write_text(settings, encoding="utf-8")
    env = dict(
        os.environ,
        KO_MULTIUSER="1",
        KO_HOME=str(root),
        DISPLAY=":0",
        SDL_VIDEODRIVER="x11",
        SDL_RENDER_DRIVER="software",
        LIBGL_ALWAYS_SOFTWARE="1",
        EMULATE_READER_W="605",
        EMULATE_READER_H="921",
        IB_LAB_URL=f"http://127.0.0.1:{server.server_port}",
        IB_PLUGIN_DIR=str(root / "plugins/inkbridge.koplugin"),
    )
    with (root / "runtime.log").open("wb") as log:
        result = subprocess.run(
            ["./luajit", "./reader.lua", str(root / "test.txt")],
            cwd=RUNTIME,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=log,
            stderr=subprocess.STDOUT,
            timeout=75,
        )
    data = json.loads((root / "evidence.json").read_text())
    assert result.returncode == 0 and "error" not in data, data
    assert len(data["checks"]) == 9, data
    deletes = [r for r in requests if r["method"] == "DELETE"]
    assert len(deletes) == 4 and all(
        r["if_match"] and r["if_match"].startswith('"') for r in deletes
    ), deletes
    assert all(r["method"] != "PUT" for r in requests)
    assert len([p for p in files if p.startswith("/safe/")]) == 1
    assert any("Collision-" in p for p in files if p.startswith("/safe/"))
    assert len([p for p in files if p.startswith("/weak/")]) == 1
    assert len([p for p in files if p.startswith("/race/")]) == 1
    assert len([p for p in files if p.startswith("/prune/")]) == 3
    assert original_hashes() == before, "原配置或原插件变化"
    data["http"] = requests
    data["remaining"] = sorted(files)
    data["original_profile_unchanged"] = True
    data["original_profile_file_count"] = len(before)
    data["runtime_exit_code"] = result.returncode
    (EVIDENCE / "audit.json").write_text(
        json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    for name in ["jump-confirm.png", "closed-guard.png"]:
        shutil.copy2(root / name, EVIDENCE / name)
    print(json.dumps(data, ensure_ascii=False, indent=2))
finally:
    server.shutdown()
    server.server_close()
