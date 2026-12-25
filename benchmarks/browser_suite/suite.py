#!/usr/bin/env python3
import argparse
import hashlib
import http.server
import json
import socketserver
import subprocess
import sys
import threading
import time
from urllib.parse import urlparse

GATE_TIMEOUT_SECONDS = 300

def overlay_html(title, body, extra_css="", script=""):
    return (
        "<!doctype html><html><head><meta charset='utf-8'>"
        f"<title>{title}</title>"
        "<style>"
        "html,body{margin:0;padding:0;width:100%;height:100%;overflow:hidden;background:transparent;"
        "font-family:Inter,system-ui,-apple-system,sans-serif;color:#ebe5da;}"
        f"{extra_css}"
        "</style></head><body>"
        f"{body}"
        f"<script>{script}</script></body></html>"
    )


def build_overlays():
    return {
        "01-css-alert": overlay_html(
            "CSS Keyframes Alert",
            "<div class='card'><div class='tag'>NEW FOLLOWER</div><div class='name'>LXXVII</div></div>",
            ".card{position:absolute;left:80px;top:60px;padding:18px 28px;border:1px solid #9b2c3f;"
            "background:rgba(20,19,17,0.88);border-radius:2px;animation:pulse 1.2s ease-in-out infinite alternate;}"
            ".tag{font-size:12px;letter-spacing:2px;color:#c8435a;}.name{font-size:28px;font-weight:600;}"
            "@keyframes pulse{from{transform:translateY(0) scale(1);opacity:0.85;}to{transform:translateY(-8px) scale(1.03);opacity:1;}}",
        ),
        "02-canvas-particles": overlay_html(
            "Canvas 2D Particles",
            "<canvas id='c'></canvas>",
            "canvas{width:100%;height:100%;display:block;}",
            "const c=document.getElementById('c'),x=c.getContext('2d');"
            "function resize(){c.width=innerWidth||640;c.height=innerHeight||360;}"
            "resize();addEventListener('resize',resize);"
            "const pts=Array.from({length:64},(_,i)=>({x:(i*37)%640,y:(i*53)%360,vx:1+(i%5),vy:1+((i*3)%4)}));"
            "let f=0;function step(){f++;x.clearRect(0,0,c.width,c.height);"
            "for(const p of pts){p.x=(p.x+p.vx)%c.width;p.y=(p.y+p.vy)%c.height;"
            "x.fillStyle=f%2?'rgba(155,44,63,0.9)':'rgba(235,229,218,0.85)';x.fillRect(p.x,p.y,6,6);}"
            "requestAnimationFrame(step);}requestAnimationFrame(step);",
        ),
        "03-svg-ticker": overlay_html(
            "SVG Lower Third Ticker",
            "<svg viewBox='0 0 1280 120' style='position:absolute;bottom:24px;left:0;width:100%;height:96px'>"
            "<rect x='24' y='16' width='1232' height='72' rx='2' fill='rgba(11,10,9,0.86)' stroke='#9b2c3f' stroke-width='2'/>"
            "<text id='t' x='48' y='62' fill='#ebe5da' font-size='28'>BLOODY OBS LIVE TICKER STREAM OVERLAY</text></svg>",
            "",
            "const t=document.getElementById('t');let x=48;"
            "function tick(){x-=2;if(x<-600)x=1260;t.setAttribute('x',String(x));requestAnimationFrame(tick);}"
            "requestAnimationFrame(tick);",
        ),
        "04-chat-feed": overlay_html(
            "Live Chat Feed",
            "<div id='chat'></div>",
            "#chat{position:absolute;right:20px;bottom:20px;width:360px;height:280px;display:flex;flex-direction:column;"
            "justify-content:flex-end;gap:6px;padding:12px;background:rgba(11,10,9,0.75);border:1px solid #2b2723;}"
            ".msg{padding:6px 8px;background:rgba(28,26,23,0.9);border-radius:2px;font-size:14px;}",
            "const chat=document.getElementById('chat');let n=0;"
            "setInterval(()=>{n++;const d=document.createElement('div');d.className='msg';"
            "d.textContent='user_'+n+': message #'+n;chat.appendChild(d);"
            "while(chat.children.length>8)chat.removeChild(chat.firstChild);},120);",
        ),
        "05-css-vars-glass": overlay_html(
            "CSS Custom Properties Glass Card",
            "<div class='panel'><h2>STREAM STATUS</h2><p>60 FPS ZERO READBACK</p></div>",
            ":root{--accent:#9b2c3f;--ink:#ebe5da;--panel:rgba(20,19,17,0.72);}"
            ".panel{position:absolute;left:40px;bottom:40px;padding:16px 24px;background:var(--panel);"
            "border-left:3px solid var(--accent);backdrop-filter:blur(6px);color:var(--ink);}",
        ),
        "06-css-3d-badge": overlay_html(
            "CSS 3D Transform Badge",
            "<div class='stage'><div class='badge'>LIVE 60</div></div>",
            ".stage{perspective:600px;position:absolute;right:48px;top:48px;}"
            ".badge{width:130px;height:52px;display:flex;align-items:center;justify-content:center;"
            "background:#9b2c3f;border-radius:2px;font-weight:700;animation:spin 2.4s linear infinite;}"
            "@keyframes spin{from{transform:rotateY(0deg);}to{transform:rotateY(360deg);}}",
        ),
        "07-spectrum-bars": overlay_html(
            "Canvas Audio Spectrum",
            "<canvas id='s' width='640' height='180'></canvas>",
            "#s{position:absolute;left:32px;bottom:32px;width:640px;height:180px;}",
            "const c=document.getElementById('s'),g=c.getContext('2d');let t=0;"
            "function draw(){t+=0.08;g.clearRect(0,0,640,180);"
            "for(let i=0;i<32;i++){const h=20+Math.abs(Math.sin(t+i*0.35))*140;"
            "g.fillStyle=i%4===0?'#c8435a':'#ebe5da';g.fillRect(i*20+2,180-h,14,h);}"
            "requestAnimationFrame(draw);}requestAnimationFrame(draw);",
        ),
        "08-obsstudio-bridge": overlay_html(
            "window.obsstudio Bridge",
            "<div id='out' class='box'>checking obsstudio</div>",
            ".box{position:absolute;left:32px;top:32px;padding:14px 18px;background:rgba(20,19,17,0.9);border:1px solid #9b2c3f;}",
            "const out=document.getElementById('out');const api=window.obsstudio;"
            "if(api){out.textContent='obsstudio v'+(api.pluginVersion||'ok');"
            "addEventListener('obsSceneChanged',e=>{out.textContent='scene:'+(e.detail&&e.detail.name);});}"
            "else{out.textContent='obsstudio missing';}",
        ),
        "09-custom-css-target": overlay_html(
            "Custom CSS Override Target",
            "<div id='watermark' class='wm'>WATERMARK</div><div id='badge' class='ok'>READY</div>",
            ".wm{position:absolute;left:24px;top:24px;padding:12px;background:#c8435a;}"
            ".ok{position:absolute;left:24px;top:90px;padding:12px;background:rgba(20,19,17,0.85);}",
        ),
        "10-interact-input": overlay_html(
            "Interactive Click and Key Counter",
            "<button id='btn'>CLICKS: 0</button><div id='key'>KEY: none</div>",
            "#btn{position:absolute;left:40px;top:40px;padding:16px 24px;background:#1c1a17;color:#ebe5da;border:1px solid #9b2c3f;}"
            "#key{position:absolute;left:40px;top:110px;padding:10px 14px;background:rgba(11,10,9,0.85);}",
            "let clicks=0;const btn=document.getElementById('btn'),key=document.getElementById('key');"
            "btn.addEventListener('click',()=>{clicks++;btn.textContent='CLICKS: '+clicks;});"
            "addEventListener('keydown',e=>{key.textContent='KEY: '+e.key;});",
        ),
        "11-hidpi-hairlines": overlay_html(
            "HiDPI Hairline Frame",
            "<div class='frame'><span id='dpr'></span></div>",
            ".frame{position:absolute;inset:16px;border:1px solid rgba(235,229,218,0.65);display:flex;align-items:flex-end;padding:12px;}",
            "document.getElementById('dpr').textContent='DPR='+(window.devicePixelRatio||1)+' '+innerWidth+'x'+innerHeight;",
        ),
        "12-countdown-timer": overlay_html(
            "High-Precision Countdown",
            "<div id='clock'>00:00.000</div>",
            "#clock{position:absolute;left:48px;top:48px;font-size:42px;font-variant-numeric:tabular-nums;"
            "padding:12px 20px;background:rgba(6,6,5,0.88);border:1px solid #9b2c3f;}",
            "const el=document.getElementById('clock');const t0=performance.now();"
            "function upd(){const ms=Math.floor(performance.now()-t0);const s=Math.floor(ms/1000);"
            "el.textContent=String(Math.floor(s/60)).padStart(2,'0')+':'+String(s%60).padStart(2,'0')+'.'+String(ms%1000).padStart(3,'0');"
            "requestAnimationFrame(upd);}requestAnimationFrame(upd);",
        ),
        "13-fetch-scoreboard": overlay_html(
            "Fetch JSON Scoreboard",
            "<div id='score'>LOADING</div>",
            "#score{position:absolute;top:24px;left:50%;transform:translateX(-50%);padding:12px 28px;"
            "background:rgba(20,19,17,0.92);border:1px solid #9b2c3f;font-size:24px;}",
            "const el=document.getElementById('score');"
            "async function poll(){try{const r=await fetch('/api/score');const j=await r.json();"
            "el.textContent=j.home+' '+j.home_score+' - '+j.away_score+' '+j.away;}catch(e){el.textContent='OFFLINE';}}"
            "poll();setInterval(poll,250);",
        ),
        "14-eventsource-feed": overlay_html(
            "Live JSON Event Poll Widget",
            "<div id='ev'>WAITING</div>",
            "#ev{position:absolute;left:24px;bottom:24px;padding:10px 16px;background:rgba(20,19,17,0.88);border:1px solid #2b2723;}",
            "const el=document.getElementById('ev');"
            "async function next(){try{const r=await fetch('/api/event');const j=await r.json();"
            "el.textContent='EVENT #'+j.seq+' '+j.kind;}catch(e){}}"
            "next();setInterval(next,300);",
        ),
        "15-clip-path-webcam": overlay_html(
            "Clip-Path Alpha Cutout",
            "<div class='cam'>CAM FRAME</div>",
            ".cam{position:absolute;right:32px;bottom:32px;width:280px;height:180px;display:flex;align-items:center;"
            "justify-content:center;background:linear-gradient(135deg,#9b2c3f,#141311);"
            "clip-path:polygon(16px 0,100% 0,100% calc(100% - 16px),calc(100% - 16px) 100%,0 100%,0 16px);}",
        ),
        "16-blend-gradients": overlay_html(
            "Semi-Transparent Gradient Layers",
            "<div class='a'></div><div class='b'></div>",
            ".a{position:absolute;left:40px;top:40px;width:220px;height:140px;background:rgba(155,44,63,0.65);}"
            ".b{position:absolute;left:120px;top:80px;width:220px;height:140px;background:rgba(235,229,218,0.45);mix-blend-mode:screen;}",
        ),
        "17-unicode-cyrillic": overlay_html(
            "Unicode Cyrillic and RTL Text",
            "<div class='u'><div>Привет, Bloody-OBS! 1080p60</div><div dir='rtl'>مرحبا بالبث المباشر</div></div>",
            ".u{position:absolute;left:36px;top:36px;padding:16px 20px;background:rgba(11,10,9,0.85);border:1px solid #9b2c3f;font-size:22px;}",
        ),
        "18-responsive-viewport": overlay_html(
            "Responsive Viewport Units",
            "<div class='r'>RESPONSIVE 80VW</div>",
            ".r{position:absolute;left:10vw;top:10vh;width:80vw;height:20vh;display:flex;align-items:center;justify-content:center;"
            "background:rgba(20,19,17,0.8);border:2px solid #9b2c3f;font-size:4vw;}",
        ),
        "19-webaudio-tone": overlay_html(
            "Web Audio Tone Source",
            "<div id='au'>AUDIO INIT</div>",
            "#au{position:absolute;left:24px;top:24px;padding:10px 16px;background:rgba(20,19,17,0.88);}",
            "const el=document.getElementById('au');"
            "try{const Ctx=window.AudioContext||window.webkitAudioContext;const ac=new Ctx();"
            "const osc=ac.createOscillator();const g=ac.createGain();osc.frequency.value=440;g.gain.value=0.08;"
            "osc.connect(g);g.connect(ac.destination);osc.start();el.textContent='WEBAUDIO '+ac.state;}"
            "catch(e){el.textContent='WEBAUDIO ERR';}",
        ),
        "20-raf-frame-counter": overlay_html(
            "60 FPS Frame Counter Stress",
            "<div id='fc'>0</div><div id='bar'></div>",
            "#fc{position:absolute;left:24px;top:24px;padding:10px 18px;background:rgba(11,10,9,0.9);font-size:36px;}"
            "#bar{position:absolute;left:24px;top:100px;height:18px;width:40px;background:#c8435a;}",
            "const fc=document.getElementById('fc'),bar=document.getElementById('bar');let n=0;"
            "function step(){n++;fc.textContent=String(n);bar.style.width=(40+(n*7)%480)+'px';requestAnimationFrame(step);}"
            "requestAnimationFrame(step);",
        ),
    }


OVERLAYS = build_overlays()


class SuiteHandler(http.server.BaseHTTPRequestHandler):
    seq = 0
    lock = threading.Lock()
    timeout = 30

    def log_message(self, format, *args):
        return

    def send_body(self, status, content_type, body):
        raw = body.encode("utf-8") if isinstance(body, str) else body
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        path = urlparse(self.path).path
        if path == "/" or path == "/manifest.json":
            names = sorted(OVERLAYS.keys())
            manifest = {
                "count": len(names),
                "overlays": [
                    {
                        "name": name,
                        "path": f"/overlay/{name}",
                        "sha256": hashlib.sha256(OVERLAYS[name].encode("utf-8")).hexdigest()[:16],
                    }
                    for name in names
                ],
            }
            self.send_body(200, "application/json; charset=utf-8", json.dumps(manifest, indent=2))
            return
        if path == "/api/score":
            with self.lock:
                SuiteHandler.seq += 1
                seq = SuiteHandler.seq
            payload = {"home": "BLOOD", "away": "OBS", "home_score": seq % 10, "away_score": (seq // 3) % 10}
            self.send_body(200, "application/json; charset=utf-8", json.dumps(payload))
            return
        if path == "/api/event":
            with self.lock:
                SuiteHandler.seq += 1
                seq = SuiteHandler.seq
            payload = {"seq": seq, "kind": "follow" if seq % 2 else "sub", "ts": int(time.time() * 1000)}
            self.send_body(200, "application/json; charset=utf-8", json.dumps(payload))
            return
        if path.startswith("/overlay/"):
            name = path[len("/overlay/"):]
            if name in OVERLAYS:
                self.send_body(200, "text/html; charset=utf-8", OVERLAYS[name])
                return
        self.send_body(404, "text/plain; charset=utf-8", "")


def self_test():
    import urllib.request

    with socketserver.TCPServer(("127.0.0.1", 0), SuiteHandler) as httpd:
        port = httpd.server_address[1]
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/manifest.json", timeout=5) as resp:
                manifest = json.loads(resp.read().decode("utf-8"))
            assert manifest["count"] == 20, manifest["count"]
            for entry in manifest["overlays"]:
                with urllib.request.urlopen(f"http://127.0.0.1:{port}{entry['path']}", timeout=5) as resp:
                    html = resp.read().decode("utf-8")
                    assert resp.status == 200 and "background:transparent" in html
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/score", timeout=5) as resp:
                score = json.loads(resp.read().decode("utf-8"))
                assert score["home"] == "BLOOD"
        finally:
            httpd.shutdown()
    print(json.dumps({"ok": True, "overlays": len(OVERLAYS)}))


class GateServer(socketserver.ThreadingTCPServer):
    daemon_threads = True


def slugs_match(report_text):
    report = None
    try:
        report = json.loads(report_text)
    except ValueError:
        for line in reversed(report_text.splitlines()):
            line = line.strip()
            if line.startswith("{"):
                try:
                    report = json.loads(line)
                    break
                except ValueError:
                    continue
    if report is None:
        return False
    if "results" not in report:
        return True
    return sorted(result["slug"] for result in report["results"]) == sorted(OVERLAYS)


def run_gate(gate_bin, engine, library):
    with GateServer(("127.0.0.1", 0), SuiteHandler) as httpd:
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()
        command = [gate_bin, "--browser-suite", f"http://127.0.0.1:{httpd.server_address[1]}"]
        if engine:
            command += ["--engine", engine]
        if library:
            command += ["--lib", library]
        try:
            completed = subprocess.run(command, stdout=subprocess.PIPE, text=True, timeout=GATE_TIMEOUT_SECONDS)
        except subprocess.TimeoutExpired:
            print(f"gate did not finish within {GATE_TIMEOUT_SECONDS}s", file=sys.stderr)
            return 124
        finally:
            httpd.shutdown()
    print(completed.stdout, end="", flush=True)
    if not slugs_match(completed.stdout):
        print("gate overlay list does not match the suite overlays", file=sys.stderr)
        return 1
    return completed.returncode


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--run-gate", metavar="GATE_BIN")
    parser.add_argument("--engine", choices=["webkit", "servo", "chrome"])
    parser.add_argument("--lib")
    args = parser.parse_args()
    if args.run_gate:
        sys.exit(run_gate(args.run_gate, args.engine, args.lib))
    if args.list:
        print(json.dumps(sorted(OVERLAYS.keys())))
        return
    if args.self_test:
        self_test()
        return
    with socketserver.TCPServer(("127.0.0.1", args.port), SuiteHandler) as httpd:
        port = httpd.server_address[1]
        print(json.dumps({"port": port, "overlays": len(OVERLAYS)}), flush=True)
        try:
            httpd.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
