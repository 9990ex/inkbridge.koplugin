"""WSL 真实 KOReader 短时验证，隔离配置、回环 HTTP、无真实账号。"""

import json
import os
import shutil
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

repo = Path(__file__).resolve().parents[1]
runtime = Path(os.environ.get("KOREADER_RUNTIME", "")).resolve()


def verify(mode):
    base = Path.home() / "inkbridge-tests"
    base.mkdir(exist_ok=True)
    home = Path(tempfile.mkdtemp(prefix="power-", dir=base))
    print(mode, home, flush=True)
    plugins = home / "plugins"
    probe = plugins / "ibpowerprobe.koplugin"
    probe.mkdir(parents=True)
    (probe / "_meta.lua").write_text(
        'return {fullname="IB power probe",description="local"}'
    )
    shutil.copyfile(repo / "tests/runtime_power.lua", probe / "main.lua")
    shutil.copytree(repo / "inkbridge.koplugin", plugins / "inkbridge.koplugin")
    books = home / "books"
    books.mkdir()
    book = books / "sample.txt"
    book.write_text("墨桥测试书籍。\n" * 500)
    requests = []

    class Server(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def respond(self, code, body):
            self.send_response(code)
            self.send_header("ETag", '"v1"')
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            try:
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass  # 预期：休眠时 Worker 提前断开。

        def do_PROPFIND(self):
            requests.append((self.command, self.path))
            self.rfile.read(int(self.headers["Content-Length"]))
            if mode == "reopen":
                self.respond(207, b'<d:multistatus xmlns:d="DAV:"></d:multistatus>')
                return
            if self.path == "/slow/":
                time.sleep(1)
            short = (home / "bookid").read_text()[:8]
            names = [
                f"target.{short}.InkBridge.txt",
                f"collision.{short}.InkBridge.txt",
            ]
            names.extend(f"other-{n}.deadbeef.InkBridge.txt" for n in range(1000))
            items = "".join(
                f"<d:response><d:href>{self.path}{name}</d:href><d:propstat><d:prop>"
                "<d:resourcetype/><d:getcontentlength>100</d:getcontentlength>"
                "</d:prop></d:propstat></d:response>"
                for name in names
            )
            self.respond(
                207, f'<d:multistatus xmlns:d="DAV:">{items}</d:multistatus>'.encode()
            )

        def do_GET(self):
            requests.append((self.command, self.path))
            if mode == "reopen":
                self.respond(404, b"")
                return
            identity = (home / "bookid").read_text()
            if "collision" in self.path:
                identity = identity[:8] + "f" * 24
            self.respond(
                200,
                json.dumps(
                    {"sv": 1, "id": identity, "p": 0.5, "ta": "sample"}
                ).encode(),
            )

        def do_PUT(self):
            requests.append((self.command, self.path))
            self.rfile.read(int(self.headers["Content-Length"]))
            if mode == "reopen" and self.headers.get("If-None-Match") == "*":
                (home / "conditional").touch()
                self.respond(201, b"")
            else:
                self.respond(403, b"")

    with ThreadingHTTPServer(("127.0.0.1", 0), Server) as server:
        (home / "settings.reader.lua").write_text(
            'return {language="en",start_with="filemanager",'
            f"inkbridge_auto_check={str(mode == 'reopen').lower()},"
            f'home_dir="{books}",inkbridge_library_local_folder="{books}",extra_plugin_paths={{"{plugins}"}},'
            'inkbridge_webdav_server={type="webdav",url="/sync",username="local",password="local",'
            f'address="http://127.0.0.1:{server.server_port}"}}}}'
        )
        env = dict(
            os.environ,
            KO_MULTIUSER="1",
            KO_HOME=str(home),
            IB_MODE=mode,
            SDL_VIDEODRIVER="x11",
            SDL_RENDER_DRIVER="software",
            LIBGL_ALWAYS_SOFTWARE="1",
            EMULATE_READER_W="1072",
            EMULATE_READER_H="1448",
            LC_ALL="C.UTF-8",
        )
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            with (home / "runtime.log").open("wb") as log:
                result = subprocess.run(
                    [
                        "xvfb-run",
                        "-a",
                        "-s",
                        "-screen 0 1400x1600x24",
                        "timeout",
                        "20",
                        "./luajit",
                        "./reader.lua",
                        str(books if mode == "library" else book),
                    ],
                    check=False,
                    cwd=runtime,
                    env=env,
                    stdin=subprocess.DEVNULL,
                    stdout=log,
                    stderr=log,
                )
        finally:
            server.shutdown()
            thread.join()
    print(requests[:8], "count:", len(requests))
    if (home / "failure").exists():
        raise RuntimeError((home / "failure").read_text())
    assert (home / "success").exists() and result.returncode == (
        85 if mode in ("restart", "pending") else 0
    ), result.returncode
    if mode == "reopen":
        assert sorted(m for m, _ in requests) == ["GET", "PROPFIND", "PUT"]
        assert (home / "conditional").exists()
    elif mode in ("restart", "exit", "pending"):
        assert not requests
    else:
        short = (home / "bookid").read_text()[:8]
        assert sorted(requests) == sorted(
            [
                ("PROPFIND", "/sync/"),
                ("PROPFIND", "/slow/"),
                ("GET", f"/sync/target.{short}.InkBridge.txt"),
                ("GET", f"/sync/collision.{short}.InkBridge.txt"),
            ]
        )
    assert not list((home / "settings/inkbridge/staging").glob("*")), "遗留暂存文件"
    print("PASS", (home / "success").read_text())


if __name__ == "__main__":
    if not os.environ.get("KOREADER_RUNTIME") or not all(
        (runtime / name).is_file() for name in ("luajit", "reader.lua")
    ):
        raise SystemExit(
            "请将 KOREADER_RUNTIME 指向包含 luajit 和 reader.lua 的 KOReader 运行目录。"
        )
    for scenario in ("library", "restart", "exit", "reopen", "pending"):
        verify(scenario)
