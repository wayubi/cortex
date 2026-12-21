#!/usr/bin/env python3
"""A llama.cpp-style router in front of UnbiasedStrata, for the Cortex coordinator.

UnbiasedStrata serves one model per process and has no router mode, so this shim speaks
the router API the coordinator, model-cache, bench.sh and the client generators already
use, and starts and stops one `unbiased-strata` process per loaded model:

  GET  /v1/models, /models        presets from models.ini, each with status.value
                                  loaded | loading | unloaded (+ failed, exit_code)
  POST /models/load {"model"}     start the engine; status is `loading` until it serves
  POST /models/unload {"model"}   stop it and return once the process is gone (VRAM freed)
  GET  /slots                     the engine's slots, [] when it has none
  anything else                   proxied to the engine; the model comes from the JSON body
                                  (`model`) or `?model=`; an unloaded model is loaded first

One engine at a time: loading a model unloads the one resident (the card holds one).
models.ini is read once, at start. Stdlib only.

Preset keys (anything else fails the load with a message, rather than being ignored):
  hf, hf-file            Hugging Face repo[:quant] / a file name in the repo; resolved offline in the HF cache
  ctx-size               engine --max-context
  kv, threads            engine --kv, --threads
  prompt-batch           engine --prompt-batch (prompt tokens read at a time; tools/bench.sh finds it per model)
  engine                 engine binary beside unbiased-strata (default strata-poly-qwen4)
  engine-args            extra engine options, one shell-quoted string
  frontend-args          extra unbiased-strata (llama-server) options, one shell-quoted string
  temp, top-k, top-p, min-p   front-end sampling defaults
  reasoning              off: thinking disabled (--reasoning off; the chat-template kwarg is deprecated
                         and ignored); on: model default
"""
import http.client
import http.server
import json
import os
import re
import shlex
import signal
import subprocess
import sys
import threading
import time

INI = os.environ.get("MODELS_INI", "/models.ini")
HUB = os.environ.get("HF_HUB", "/root/.cache/huggingface/hub")
BIN = os.environ.get("STRATA_BIN_DIR", "/opt/strata/bin")
PORT = int(os.environ.get("PORT", "8080"))
CHILD = ("127.0.0.1", int(os.environ.get("CHILD_PORT", "8090")))
LOAD_TIMEOUT = int(os.environ.get("LOAD_TIMEOUT", "900"))
STOP_TIMEOUT = 60
KEYS = {"hf", "hf-file", "ctx-size", "kv", "threads", "prompt-batch", "engine", "engine-args", "frontend-args",
        "temp", "top-k", "top-p", "min-p", "reasoning"}
HOP = {"connection", "keep-alive", "transfer-encoding", "te", "trailer", "upgrade", "host",
       "proxy-authenticate", "proxy-authorization"}
START = int(time.time())


def log(*a):
    print("[router]", *a, flush=True)


def read_ini(path):
    sections, cur = {}, None
    for raw in open(path, encoding="utf-8"):
        line = raw.strip()
        if not line or line[0] in ";#":
            continue
        if line[0] == "[" and line[-1] == "]":
            cur = sections.setdefault(line[1:-1].strip(), {})
        elif cur is not None and "=" in line:
            k, _, v = line.partition("=")
            cur[k.strip()] = v.strip()
    defaults = sections.pop("*", {})
    return {n: {**defaults, **s} for n, s in sections.items()}


def resolve_model(hf, hf_file):
    """The first GGUF shard in the HF cache for `repo[:quant]`, or (None, why). Offline."""
    repo, _, quant = hf.partition(":")
    rd = os.path.join(HUB, "models--" + repo.replace("/", "--"))
    try:
        rev = open(os.path.join(rd, "refs", "main")).read().strip()
    except OSError:
        return None, f"{repo} is not in the HF cache"
    snap = os.path.join(rd, "snapshots", rev)
    if hf_file:
        p = os.path.join(snap, hf_file)
        return (p, "") if os.path.exists(p) else (None, f"{hf_file} is not in {repo}")
    found = []   # (relative name, path): the snapshot root and one folder level (Unsloth's quant folders)
    for d in [snap] + [os.path.join(snap, n) for n in sorted(os.listdir(snap)) if os.path.isdir(os.path.join(snap, n))]:
        for n in sorted(os.listdir(d)):
            if n.lower().endswith(".gguf") and not n.lower().startswith(("mmproj", "mtp-")) \
                    and os.path.exists(os.path.join(d, n)):
                found.append((n, os.path.join(d, n)))
    q = quant.lower()
    if q:
        whole = [p for n, p in found if n.lower().endswith((f"-{q}.gguf", f".{q}.gguf"))]
        shards = [p for n, p in found if re.search(rf"[-.]{re.escape(q)}-00001-of-\d{{5}}\.gguf$", n.lower())]
        pick = whole or shards
    else:
        pick = [p for _, p in found] if len(found) == 1 else []
    if not pick:
        return None, f"no {quant or 'GGUF'} file of {repo} in the HF cache (run: tools/bench.sh fetch <name>)"
    return pick[0], ""


class Model:
    def __init__(self, name, preset):
        self.name, self.preset = name, preset
        self.state, self.proc, self.exit_code, self.failed, self.why = "unloaded", None, None, False, ""

    def args(self):
        p = self.preset
        a = ["unbiased-strata", "--hf-repo", p.get("hf", ""), "--no-mmproj-auto"]
        if p.get("ctx-size"):
            a += ["--ctx-size", p["ctx-size"]]
        return a

    def entry(self):
        st = {"value": self.state, "args": self.args(),
              "preset": f"[{self.name}]\n" + "".join(f"{k} = {v}\n" for k, v in self.preset.items())}
        if self.failed:
            st["failed"], st["exit_code"] = True, self.exit_code if self.exit_code is not None else 1
        e = {"id": self.name, "aliases": [], "tags": [], "object": "model", "owned_by": "strata",
             "created": START, "status": st}
        if self.state == "loaded" and self.preset.get("ctx-size", "").isdigit():
            e["meta"] = {"n_ctx": int(self.preset["ctx-size"])}
        return e

    def command(self):
        p = self.preset
        bad = sorted(set(p) - KEYS)
        if bad:
            return None, f"unknown preset key(s) {', '.join(bad)}; supported: {', '.join(sorted(KEYS))}"
        if not p.get("hf") and not p.get("hf-file"):
            return None, "preset has no hf"
        path, why = resolve_model(p.get("hf", ""), p.get("hf-file", ""))
        if not path:
            return None, why
        front = [os.path.join(BIN, "unbiased-strata"), "--engine", os.path.join(BIN, p.get("engine", "strata-poly-qwen4")),
                 "-m", path, "--jinja", "--host", CHILD[0], "--port", str(CHILD[1])]
        for k in ("temp", "top-k", "top-p", "min-p"):
            if p.get(k):
                front += ["--" + k, p[k]]
        if p.get("reasoning", "").lower() == "off":
            front += ["--reasoning", "off"]
        front += shlex.split(p.get("frontend-args", ""))
        eng = []
        if p.get("ctx-size"):
            eng += ["--max-context", p["ctx-size"]]
        if p.get("kv"):
            eng += ["--kv", p["kv"]]
        if p.get("threads"):
            eng += ["--threads", p["threads"]]
        if p.get("prompt-batch"):
            eng += ["--prompt-batch", p["prompt-batch"]]
        eng += shlex.split(p.get("engine-args", ""))
        return front + ["--"] + eng, ""


class Router:
    def __init__(self, presets):
        self.models = {n: Model(n, p) for n, p in presets.items()}
        self.lock = threading.RLock()

    def resident(self):
        return next((m for m in self.models.values() if m.state in ("loading", "loaded")), None)

    def load(self, name):
        with self.lock:
            m = self.models[name]
            if m.state in ("loading", "loaded"):
                return
            other = self.resident()
            if other:
                self.unload(other.name)
            m.failed, m.exit_code = False, None
            cmd, why = m.command()
            if not cmd:
                m.state, m.failed, m.exit_code, m.why = "unloaded", True, 1, why
                log(f"load {name}: {why}")
                return
            log(f"load {name}: {' '.join(shlex.quote(c) for c in cmd)}")
            m.proc = subprocess.Popen(cmd, stdout=sys.stdout, stderr=sys.stderr, start_new_session=True)
            m.state = "loading"
            threading.Thread(target=self.watch, args=(m, m.proc), daemon=True).start()

    def watch(self, m, proc):
        t0 = time.time()
        while proc.poll() is None and m.state == "loading":
            if time.time() - t0 > LOAD_TIMEOUT:
                log(f"{m.name}: not serving after {LOAD_TIMEOUT}s; stopping it")
                self.kill(proc)
                break
            try:
                c = http.client.HTTPConnection(*CHILD, timeout=3)
                c.request("GET", "/v1/models")
                ok = c.getresponse().status == 200
                c.close()
            except OSError:
                ok = False
            if ok:
                with self.lock:
                    if m.proc is proc and m.state == "loading":
                        m.state = "loaded"
                        log(f"{m.name}: loaded in {time.time() - t0:.0f}s")
                break
            time.sleep(2)
        rc = proc.wait()
        with self.lock:
            if m.proc is proc:
                if m.state != "unloaded":
                    m.failed, m.exit_code = True, rc
                    log(f"{m.name}: engine exited with {rc}")
                m.state, m.proc = "unloaded", None

    @staticmethod
    def kill(proc):
        for sig, wait in ((signal.SIGTERM, STOP_TIMEOUT), (signal.SIGKILL, 15)):
            try:
                os.killpg(proc.pid, sig)
            except ProcessLookupError:
                return
            try:
                proc.wait(wait)
                return
            except subprocess.TimeoutExpired:
                pass

    def unload(self, name):
        with self.lock:
            m = self.models[name]
            proc = m.proc
            m.state, m.failed, m.exit_code = "unloaded", False, None
            m.proc = None
        if proc and proc.poll() is None:
            log(f"unload {name}")
            self.kill(proc)

    def wait_loaded(self, name):
        t0 = time.time()
        while time.time() - t0 < LOAD_TIMEOUT + 30:
            m = self.models[name]
            if m.state == "loaded":
                return True
            if m.state == "unloaded":
                return False
            time.sleep(0.5)
        return False


ROUTER = None


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"   # close-delimited bodies: streams pass through unchanged

    def log_message(self, *a):
        pass

    def reply(self, status, obj):
        body = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def err(self, status, msg):
        self.reply(status, {"error": {"code": status, "message": msg, "type": "invalid_request_error"}})

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def route(self, method):
        path, _, query = self.path.partition("?")
        data = self.body() if method == "POST" else b""
        if method == "GET" and path in ("/v1/models", "/models"):
            return self.reply(200, {"object": "list", "data": [m.entry() for m in ROUTER.models.values()]})
        if method == "GET" and path == "/health":
            return self.reply(200, {"status": "ok"})
        name = None
        if path in ("/models/load", "/models/unload") and method == "POST":
            try:
                name = json.loads(data or b"{}").get("model")
            except ValueError:
                return self.err(400, "invalid JSON")
            if name not in ROUTER.models:
                return self.err(404, f"model '{name}' not found")
            (ROUTER.load if path.endswith("load") and not path.endswith("unload") else ROUTER.unload)(name)
            return self.reply(200, {"success": True})
        if method == "POST" and data:
            try:
                name = json.loads(data).get("model")
            except (ValueError, AttributeError):
                name = None
        name = name or dict(p.partition("=")[::2] for p in query.split("&") if p).get("model")
        if method == "GET" and path == "/slots":
            return self.proxy(method, data, None)
        if name is None:
            res = ROUTER.resident()
            name = res.name if res else None
        if name not in ROUTER.models:
            return self.err(404 if name else 400, f"model '{name}' not found" if name else "no model named")
        m = ROUTER.models[name]
        if m.state != "loaded":
            ROUTER.load(name)
            if not ROUTER.wait_loaded(name):
                return self.err(503, f"model '{name}' failed to load: {m.why or 'see the router log'}")
        return self.proxy(method, data, m)

    def proxy(self, method, data, m):
        if m is None:   # /slots: whatever the resident engine reports, [] without one
            res = ROUTER.resident()
            if not res or res.state != "loaded":
                return self.reply(200, [])
        conn = http.client.HTTPConnection(*CHILD, timeout=3600)
        try:
            hdrs = {k: v for k, v in self.headers.items() if k.lower() not in HOP}
            conn.request(method, self.path, data or None, hdrs)
            r = conn.getresponse()
            if m is None and r.status != 200:
                r.read()
                return self.reply(200, [])
            self.send_response(r.status)
            for k, v in r.getheaders():
                if k.lower() not in HOP:
                    self.send_header(k, v)
            self.end_headers()
            while True:
                chunk = r.read1(65536)
                if not chunk:
                    break
                self.wfile.write(chunk)
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass   # the client left; closing the engine connection stops the generation
        except OSError as e:
            try:
                self.err(502, f"engine: {e}")
            except OSError:
                pass
        finally:
            conn.close()

    def do_GET(self):
        self.route("GET")

    def do_POST(self):
        self.route("POST")

    def do_OPTIONS(self):
        self.route("GET")


def main():
    global ROUTER
    ROUTER = Router(read_ini(INI))
    log(f"{len(ROUTER.models)} presets from {INI}")
    srv = http.server.ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    srv.daemon_threads = True

    def stop(*_):
        for n in list(ROUTER.models):
            ROUTER.unload(n)
        os._exit(0)
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    srv.serve_forever()


if __name__ == "__main__":
    main()
