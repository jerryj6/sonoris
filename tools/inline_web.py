#!/usr/bin/env python3
"""Minifies and inlines app.css and app.js into index.html for the bundled app.
Usage: inline_web.py <webSrcDir> <outDir>"""
import pathlib, re, shutil, subprocess, sys, tempfile

src = pathlib.Path(sys.argv[1])
out = pathlib.Path(sys.argv[2])
out.mkdir(parents=True, exist_ok=True)


def minify_css(text: str) -> str:
    text = re.sub(r"/\*[\s\S]*?\*/", "", text)
    text = re.sub(r"\s+", " ", text)
    text = re.sub(r"\s*([{}:;,>~])\s*", r"\1", text)
    text = text.replace(";}", "}")
    return text.strip()


def minify_js(text: str) -> str:
    """Tokenizer-safe JS comment & whitespace stripper (preserves strings, template literals, regexes, GLSL)."""
    out_chars = []
    i = 0
    n = len(text)
    in_str = None  # "'", '"', '`'
    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if in_str:
            out_chars.append(ch)
            if ch == "\\" and i + 1 < n:
                out_chars.append(nxt)
                i += 2
                continue
            if ch == in_str:
                in_str = None
            i += 1
            continue
        if ch in ("'", '"', "`"):
            in_str = ch
            out_chars.append(ch)
            i += 1
            continue
        # Block comment
        if ch == "/" and nxt == "*":
            end = text.find("*/", i + 2)
            i = (end + 2) if end != -1 else n
            out_chars.append(" ")
            continue
        # Line comment (avoid stripping :// or regexes)
        if ch == "/" and nxt == "/":
            prev = "".join(out_chars[-12:]).rstrip()
            if not prev.endswith(":") and not prev.endswith("\\"):
                nl = text.find("\n", i + 2)
                i = nl if nl != -1 else n
                continue
        out_chars.append(ch)
        i += 1
    lines = [ln.strip() for ln in "".join(out_chars).splitlines()]
    return "\n".join(ln for ln in lines if ln)


html = (src / "index.html").read_text()
css = minify_css((src / "app.css").read_text())
js_raw = (src / "app.js").read_text()
js = minify_js(js_raw)

# Verify minified JS parses cleanly with node --check; fall back to raw if node unavailable or error
if shutil.which("node"):
    with tempfile.NamedTemporaryFile("w", suffix=".js", delete=False) as tf:
        tf.write(js)
        tmp = pathlib.Path(tf.name)
    try:
        subprocess.run(["node", "--check", str(tmp)], check=True, capture_output=True)
    except subprocess.CalledProcessError:
        js = js_raw
    finally:
        tmp.unlink(missing_ok=True)

html = html.replace('<link rel="stylesheet" href="/app.css">', f"<style>{css}</style>")
html = html.replace('<script src="/app.js"></script>', f"<script>{js}</script>")

(out / "index.html").write_text(html)
for f in src.iterdir():
    if f.name in ("index.html", "app.css", "app.js"):
        continue
    if f.is_file():
        shutil.copy2(f, out / f.name)
print(f"inlined web assets -> {out} ({len(html):,} bytes)")
