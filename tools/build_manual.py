"""从同一份图解说明书生成 GitHub Release 的离线网页和 PDF。"""

import base64
import re
import tempfile
from pathlib import Path

import pymupdf
from markdown_it import MarkdownIt
from playwright.sync_api import sync_playwright

from build_release import REPO, OUT_DIR, check_manual, read_version


def embed(match):
    data = (REPO / "docs" / match[1]).read_bytes()
    return 'src="data:image/png;base64,' + base64.b64encode(data).decode() + '"'


def render(version, manual):
    parts = re.split(r'<a id="s\d+"></a>', manual)
    count = len(parts)
    if count < 2 or re.findall(r'<a id="(s\d+)"></a>', manual) != [
        f"s{i:02}" for i in range(1, count)
    ]:
        raise SystemExit("请按 s01、s02 的顺序编号各节")
    css = Path(__file__).with_name("manual.css").read_text("utf-8")
    md = MarkdownIt("commonmark", {"html": True})
    html = f"""<!doctype html><html lang="zh-CN"><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <title>墨桥 {version} 逐项图解说明书</title><style>{css}</style><body>"""
    for i, body in enumerate(parts):
        key = f"s{i:02}" if i else "top"
        title = f"第 {i:02} 节" if i else "使用目录"
        nav = '<a href="#top">返回目录</a>' if i else "图解说明书"
        prev = f'<a href="#s{i - 1:02}">上一节</a>' if i > 1 else "墨桥"
        nxt = f'<a href="#s{i + 1:02}">下一节</a>' if i < count - 1 else "完"
        html += f'''<section id="{key}"><header><b>墨桥　/　{version}</b>{title}　·　{nav}</header>
        <article>{md.render(body)}</article><footer>{prev}<span>{i + 1} / {count}</span>{nxt}</footer></section>'''
    return re.sub(r'src="(images/[^" ]+)"', embed, html) + "</body></html>", count


def main():
    version = read_version()
    html, count = render(version, check_manual(version))
    OUT_DIR.mkdir(exist_ok=True)
    stem = f"inkbridge-manual-v{version}"
    with tempfile.TemporaryDirectory(dir=OUT_DIR) as tmp:
        web, pdf = (Path(tmp) / (stem + ext) for ext in (".html", ".pdf"))
        web.write_text(html, encoding="utf-8", newline="\n")
        with sync_playwright() as pw:
            browser = pw.chromium.launch(channel="msedge", headless=True)
            page = browser.new_page(
                viewport={"width": 360, "height": 760}, offline=True
            )
            page.goto(web.as_uri())
            page.evaluate("document.fonts.ready")
            if not page.evaluate("""Array.from(document.links).every(a=>!!document.querySelector(a.hash))
                && Array.from(document.images).every(i=>i.naturalWidth>0) && document.body.scrollWidth<=360"""):
                raise SystemExit("请检查目录、图片和窄屏排版")
            page.emulate_media(media="print")
            page.set_viewport_size({"width": 794, "height": 1123})
            # 一节一页，过长时要求重新分节，避免字太小或正文压住页脚。
            fits = page.evaluate("""()=>Array.from(document.querySelectorAll('section')).every(s=>{
                const a=s.querySelector('article'), f=s.querySelector('footer');
                for(let size=19.5;size>=16;size-=0.25){
                    a.style.fontSize=size+'px';
                    a.style.setProperty('--pic',(305-(19.5-size)*20)+'px');
                    if(f.getBoundingClientRect().top-a.getBoundingClientRect().bottom>=12)return true;
                }
                return false;
            })""")
            if not fits:
                raise SystemExit("内容过长，请调整分节或插图")
            page.pdf(
                path=str(pdf),
                prefer_css_page_size=True,
                print_background=True,
                outline=True,
                tagged=True,
            )
            browser.close()
        with pymupdf.open(pdf) as doc:
            if len(doc) != count or {a.get("page") for a in doc[0].get_links()} != set(
                range(1, count)
            ):
                raise SystemExit("PDF 页数或目录跳转不完整")
            for i, page in enumerate(doc):
                if f"{i + 1} / {count}" not in page.get_text():
                    raise SystemExit(f"请检查第 {i + 1} 页排版")
        for file in (web, pdf):
            file.replace(OUT_DIR / file.name)
            print(file.name, "检查通过")


if __name__ == "__main__":
    main()
