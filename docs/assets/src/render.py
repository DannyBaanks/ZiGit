"""Render ZiGit README assets at 2x with Playwright + system Chrome.

Usage: python3 docs/assets/src/render.py docs/assets
"""
import html, sys, pathlib
from playwright.sync_api import sync_playwright

OUT = pathlib.Path(sys.argv[1])
HERE = pathlib.Path(__file__).parent
OUT.mkdir(parents=True, exist_ok=True)

BASE_CSS = """
*{box-sizing:border-box;margin:0;padding:0}
body{background:#07080D;color:#E8E9EE;font-family:'Lato',sans-serif;-webkit-font-smoothing:antialiased}
.mono{font-family:'DejaVu Sans Mono',monospace}
:root{--amber:#F7A41D;--teal:#3DD9B4;--dim:#8A8FA3;--line:#1C1F2B;--panel:#0D0F16}
"""

def term(title, lines, w, h):
    body = []
    for raw in lines:
        esc = html.escape(raw)
        if raw.startswith("$ "):
            esc = '<span style="color:var(--amber)">$</span> <span style="color:#fff">' + html.escape(raw[2:]) + "</span>"
            if "#" in raw:
                cmd, _, com = raw[2:].partition("#")
                esc = '<span style="color:var(--amber)">$</span> <span style="color:#fff">' + html.escape(cmd) + '</span><span style="color:var(--dim)">#' + html.escape(com) + "</span>"
        elif raw.startswith("ok ") or " 0 failed" in raw or "fail=0" in raw or "bugs=0" in raw or raw.startswith("PASS") or raw.startswith("rc=0"):
            esc = esc.replace("ok", '<span style="color:var(--teal)">ok</span>', 1) if raw.startswith("ok ") else '<span style="color:var(--teal)">' + esc + "</span>"
        body.append(f"<div>{esc or '&nbsp;'}</div>")
    return f"""<html><head><style>{BASE_CSS}
.win{{position:absolute;inset:28px;border:1px solid var(--line);border-radius:14px;background:var(--panel);overflow:hidden;box-shadow:0 30px 80px rgba(0,0,0,.55)}}
.bar{{height:40px;border-bottom:1px solid var(--line);display:flex;align-items:center;padding:0 16px;gap:8px}}
.dot{{width:11px;height:11px;border-radius:50%;background:#2A2E3D}}
.t{{margin-left:12px;color:var(--dim);font-size:13px;letter-spacing:.02em}}
.c{{padding:18px 22px;font-size:13.5px;line-height:1.62;color:#C9CCD6;white-space:pre}}
</style></head><body style="width:{w}px;height:{h}px;position:relative">
<div class="win"><div class="bar"><span class="dot"></span><span class="dot"></span><span class="dot"></span><span class="t mono">{html.escape(title)}</span></div>
<div class="c mono">{''.join(body)}</div></div></body></html>"""

HERO = f"""<html><head><style>{BASE_CSS}
body{{width:1400px;height:580px;position:relative;overflow:hidden}}
.glow{{position:absolute;width:900px;height:900px;right:-260px;top:-320px;background:radial-gradient(circle,rgba(247,164,29,.16),transparent 62%)}}
.grid{{position:absolute;inset:0;background-image:linear-gradient(var(--line) 1px,transparent 1px),linear-gradient(90deg,var(--line) 1px,transparent 1px);background-size:56px 56px;opacity:.35;mask-image:linear-gradient(90deg,transparent,#000 60%)}}
.left{{position:absolute;left:84px;top:96px;width:660px}}
.kicker{{color:var(--amber);font-size:14px;letter-spacing:.22em;text-transform:uppercase;font-weight:700}}
h1{{font-size:108px;font-weight:900;letter-spacing:-.035em;line-height:1;margin-top:18px}}
h1 span{{color:var(--amber)}}
.tag{{font-size:26px;color:#C9CCD6;margin-top:18px;font-weight:300}}
.specs{{display:flex;gap:34px;margin-top:58px}}
.spec{{width:196px;border-top:2px solid var(--line);padding-top:14px}}
.spec b{{display:block;color:var(--amber);font-size:13px;letter-spacing:.14em}}
.spec p{{font-size:15.5px;line-height:1.45;color:#E8E9EE;margin-top:8px}}
.right{{position:absolute;right:70px;top:116px;width:560px}}
.card{{border:1px solid var(--line);border-radius:14px;background:var(--panel);padding:18px 22px;font-size:13px;line-height:1.7;color:#C9CCD6;box-shadow:0 30px 80px rgba(0,0,0,.6)}}
.card+.card{{margin-top:18px;margin-left:46px}}
.h{{color:var(--dim);font-size:11.5px;letter-spacing:.16em;text-transform:uppercase;margin-bottom:8px;font-family:'Lato'}}
.a{{color:var(--amber)}} .g{{color:var(--teal)}} .d{{color:var(--dim)}}
</style></head><body><div class="grid"></div><div class="glow"></div>
<div class="left"><div class="kicker">Git en Zig 0.16</div><h1>Zi<span>Git</span></h1>
<div class="tag">Same history. Different language.</div>
<div class="specs">
<div class="spec"><b>01</b><p>Sin dependencias: ni libgit2 ni git en tiempo de ejecución</p></div>
<div class="spec"><b>02</b><p>Cada capacidad, probada contra git 2.43 como oráculo</p></div>
<div class="spec"><b>03</b><p>Linux, macOS y Windows con el mismo <span class="mono" style="white-space:nowrap">zig build</span></p></div>
</div></div>
<div class="right">
<div class="card mono"><div class="h">misma entrada, dos binarios</div>
<span class="a">$</span> <span style="color:#fff">G=git</span>   <span class="d">sh caso.sh</span> <span class="d">&gt; a</span><br>
<span class="a">$</span> <span style="color:#fff">G=zigit</span> <span class="d">sh caso.sh</span> <span class="d">&gt; b</span><br>
<span class="a">$</span> <span style="color:#fff">cmp</span> <span class="d">stdout, exit, .git/</span>  <span class="g">iguales</span></div>
<div class="card mono"><div class="h">el oráculo revisa lo que escribe ZiGit</div>
<span class="a">$</span> <span style="color:#fff">zigit clone</span> <span class="d">ZiGit copia</span><br>
<span class="a">$</span> <span style="color:#fff">git fsck --full --strict</span><br>
<span class="g">exit 0</span></div>
</div></body></html>"""

ARCH = f"""<html><head><style>{BASE_CSS}
body{{width:1400px;height:600px;padding:50px 70px;position:relative}}
.h{{color:var(--amber);font-size:13px;letter-spacing:.22em;text-transform:uppercase;font-weight:700}}
h2{{font-size:34px;font-weight:800;margin-top:10px;letter-spacing:-.01em}}
.wrap{{display:flex;gap:40px;margin-top:34px}}
.stack{{flex:1;display:flex;flex-direction:column;gap:12px}}
.layer{{border:1px solid var(--line);background:var(--panel);border-radius:12px;padding:14px 18px;display:flex;align-items:center;gap:18px}}
.layer b{{width:160px;font-size:15px;color:#fff}}
.layer span{{font-size:13px;color:#AEB2C0;line-height:1.5}}
.layer i{{font-style:normal;margin-left:auto;font-size:11.5px;color:var(--dim);font-family:'DejaVu Sans Mono'}}
.l0{{border-color:rgba(247,164,29,.55)}}
.oracle{{width:380px;border:1px dashed rgba(61,217,180,.55);border-radius:14px;padding:22px 24px;background:rgba(61,217,180,.04)}}
.oracle .t{{color:var(--teal);font-size:12px;letter-spacing:.2em;text-transform:uppercase;font-weight:700}}
.oracle p{{font-size:14px;color:#C9CCD6;line-height:1.55;margin-top:12px}}
.oracle code{{font-family:'DejaVu Sans Mono';font-size:12.5px;color:#fff}}
</style></head><body>
<div class="h">Arquitectura</div><h2>Un binario, capas propias, git solo del lado de las pruebas</h2>
<div class="wrap"><div class="stack">
<div class="layer l0"><b>CLI</b><span>main, opciones globales, alias, ayuda en el stream que usa git</span><i>cli_*, cmd_*</i></div>
<div class="layer"><b>Porcelana</b><span>commit, merge, rebase, stash, worktree, submodule, am, blame, bisect</span><i>merge*, sub*</i></div>
<div class="layer"><b>Transporte</b><span>pkt-line, upload/receive-pack v0-v2, git://, SSH, smart HTTP, credenciales</span><i>transport, net*, pktline</i></div>
<div class="layer"><b>Repositorio</b><span>refs, reflog, config, índice, atributos, filtros, ignore</span><i>refs*, index, config*</i></div>
<div class="layer"><b>Objetos</b><span>loose y packs, deltas, MIDX, commit-graph, fsck</span><i>object, pack*, midx</i></div>
<div class="layer"><b>Base</b><span>std de Zig 0.16 e inflador zlib vendorizado (MIT); ninguna otra dependencia</span><i>vendor/flate</i></div>
</div>
<div class="oracle"><div class="t">Frontera de verificación</div>
<p>git 2.43.0 no se enlaza ni se invoca desde ZiGit. Solo vive en las pruebas:</p>
<p><code>zig build diff</code> &nbsp;mismo caso con git y zigit<br><code>zig build faults</code> &nbsp;fallos inyectados con strace<br><code>zig build upstream</code> &nbsp;tests oficiales de git<br><code>tests/fuzz_git.py</code> &nbsp;lector contra git<br><code>zig build selfhost</code> &nbsp;git fsck de lo que escribe</p>
<p style="color:var(--dim);font-size:13px;margin-top:18px">Lo que ninguna compuerta cubre queda como divergencia conocida o como skip con motivo en <code style="color:#C9CCD6">tests/upstream/skips.txt</code>.</p>
</div></div></body></html>"""

def main():
    s1 = (HERE / "s1.txt").read_text().splitlines()
    s2 = (HERE / "s2.txt").read_text().splitlines()
    s3 = (HERE / "s3.txt").read_text().splitlines()
    pages = {
        "hero.png": (HERO, 1400, 580),
        "architecture.png": (ARCH, 1400, 600),
        "screen-selfhost.png": (term("zigit se clona a sí mismo", s1, 960, 620), 960, 620),
        "screen-gates.png": (term("compuertas: diff, faults, fuzz", s2, 960, 620), 960, 620),
        "screen-upstream.png": (term("tests oficiales de git 2.43.0", s3, 960, 620), 960, 620),
    }
    with sync_playwright() as p:
        b = p.chromium.launch(executable_path="/usr/bin/google-chrome")
        for name, (doc, w, h) in pages.items():
            pg = b.new_page(viewport={"width": w, "height": h}, device_scale_factor=2)
            pg.set_content(doc)
            pg.wait_for_timeout(250)
            pg.screenshot(path=str(OUT / name), full_page=False)
            pg.close()
        b.close()
    print("ok", sorted(x.name for x in OUT.iterdir()))

main()
