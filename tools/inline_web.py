#!/usr/bin/env python3
"""Inlines app.css and app.js into index.html for the bundled app.
Usage: inline_web.py <webSrcDir> <outDir>"""
import sys, pathlib, re, shutil

src = pathlib.Path(sys.argv[1])
out = pathlib.Path(sys.argv[2])
out.mkdir(parents=True, exist_ok=True)

html = (src / "index.html").read_text()
css = (src / "app.css").read_text()
js = (src / "app.js").read_text()

html = html.replace('<link rel="stylesheet" href="/app.css">',
                    '<style>\n' + css + '\n</style>')
html = html.replace('<script src="/app.js"></script>',
                    '<script>\n' + js + '\n</script>')

(out / "index.html").write_text(html)
for f in src.iterdir():
    if f.name in ("index.html", "app.css", "app.js"):
        continue
    if f.is_file():
        shutil.copy2(f, out / f.name)
print(f"inlined web assets -> {out}")
