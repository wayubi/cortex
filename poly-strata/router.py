#!/usr/bin/env python3
"""A llama.cpp-style router in front of PolyStrata, for the Cortex coordinator.

PolyStrata's server serves one model from one run config, so this router speaks the router API
the coordinator, model-cache, bench.sh and the client generators already use, writes a run config
from the model's preset, and starts and stops one server (with its `strata-poly` engine) per
loaded model:

  GET  /v1/models, /models        presets from models.ini, each with status.value
                                  loaded | loading | unloaded (+ failed, exit_code)
  POST /models/load {"model"}     start the server; status is `loading` until /health says loaded
  POST /models/unload {"model"}   stop it and return once server and engine are gone (VRAM freed)
  GET  /slots                     the server's slots, [] when it has none
  POST /slots/0?action=save|restore {"model", "filename"}
                                  the loaded model's conversation, to or from a file in SLOT_CACHE_DIR (the
                                  coordinator calls it around a model swap); 409 unless that model is loaded,
                                  since a slot call must never load or evict one. No such folder: no slot files
  the inference paths (PROXY)     proxied; the model comes from the JSON body (`model`) or `?model=`;
                                  an unloaded model is loaded first. Nothing else is forwarded: the
                                  server's own load/unload API would bypass the coordinator.

One engine at a time: loading a model unloads the one resident (the card holds one).
models.ini is read once, at start.

Preset keys (anything else fails the load with a message, rather than being ignored):
  hf, hf-file            Hugging Face repo[:quant] / a file name in the repo; resolved offline in the HF cache
  ple-gguf               a second GGUF in the hf repo's snapshot (path relative to the snapshot root, or absolute),
                         passed as --ple-gguf (Qwen4 GSQ-RCO's n-gram table)
  arch                   qwen4exp for Qwen4 (selects its model-card defaults); leave out otherwise
  ctx-size               engine --max-context
  kv, threads            engine --kv, --threads
  prompt-batch           engine --prompt-batch (prompt tokens read at a time; tools/bench.sh finds it per model)
  engine-args            extra engine options, one shell-quoted string
  temp, top-k, top-p, min-p, presence-penalty   sampling defaults (a request's own fields win)
  reasoning              off: no thinking unless a request asks; on: model default
  reasoning-effort       thinking level of requests that name none: a number (Inkling: 0 to 0.99) or a name
                         the model takes (Qwen4: low, high, xhigh)
  lookup, window,        the engine flags of those names (tools/strata_bench.py tunes them); each replaces the
  mtp-window             same flag in engine-args
  leviathan              on: --leviathan (drafting that keeps the sampling distribution at temperature > 0)
  expert-profile         on: the engine learns which experts are used, in a file per model under POLY_WORK/profiles
  drafter                none, or a kind: mtp (the one listed in drafters.json, else the model's built-in layer),
                         dflash2 or dspark (drafters.json); unset: the engine's default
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
APP = os.environ.get("POLY_DIR", "/opt/poly")
ENGINE = os.path.join(APP, "bin", "strata-poly")
SERVER = os.path.join(APP, "terminal", "serve", "server.py")
WORK = os.environ.get("POLY_WORK", "/var/lib/poly-strata")
PORT = int(os.environ.get("PORT", "8080"))
CHILD = ("127.0.0.1", int(os.environ.get("CHILD_PORT", "8090")))
LOAD_TIMEOUT = int(os.environ.get("LOAD_TIMEOUT", "900"))
STOP_TIMEOUT = 60
# Saved conversations (a tmpfs in compose). Pruned before each save, as llama-cpp/slot-cache-entrypoint.sh does for
# the llama.cpp routers. The engine refuses a save unless the file plus 4 GiB fits in what is free.
SLOT_DIR = os.environ.get("SLOT_CACHE_DIR", "/slot-cache")
SLOT_TTL = int(os.environ.get("SLOT_CACHE_TTL_MIN", "120")) * 60
SLOT_KEEP = int(os.environ.get("SLOT_CACHE_KEEP_GB", "8")) << 30
KEYS = {"hf", "hf-file", "ple-gguf", "arch", "ctx-size", "kv", "threads", "prompt-batch", "engine-args",
        "temp", "top-k", "top-p", "min-p", "presence-penalty", "reasoning", "reasoning-effort", "drafter",
        "lookup", "window", "mtp-window", "leviathan", "expert-profile"}
# preset keys that are one engine flag each; a key replaces the same flag in engine-args
FLAG_KEYS = {"lookup": "--lookup", "window": "--window", "mtp-window": "--mtp-window"}
SAMPLING = {"temp": ("temperature", float), "top-k": ("top_k", int), "top-p": ("top_p", float),
            "min-p": ("min_p", float), "presence-penalty": ("presence_penalty", float)}
PROXY = {"GET": {"/props", "/slots"},
         "POST": {"/v1/chat/completions", "/v1/messages", "/v1/messages/count_tokens", "/v1/responses"}}
HOP = {"connection", "keep-alive", "transfer-encoding", "te", "trailer", "upgrade", "host",
       "proxy-authenticate", "proxy-authorization", "origin"}
# External drafters: drafters.json, {model repo: {kind: {"repo", "files": [[file, bytes, sha256], ...], "source"}}}; the
# first file is the one given to the engine. tools/strata_bench.py adds to it, downloads and compares them.
DRAFTERS_FILE = os.environ.get("DRAFTERS_FILE", "/drafters.json")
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


def snapshot_dir(hf):
    """The cached snapshot folder of `repo[:quant]`, or (None, why). Offline."""
    repo = hf.partition(":")[0]
    rd = os.path.join(HUB, "models--" + repo.replace("/", "--"))
    try:
        rev = open(os.path.join(rd, "refs", "main")).read().strip()
    except OSError:
        return None, f"{repo} is not in the HF cache"
    return os.path.join(rd, "snapshots", rev), ""


def resolve_model(hf, hf_file):
    """The first GGUF shard in the HF cache for `repo[:quant]`, or (None, why). Offline."""
    repo, _, quant = hf.partition(":")
    snap, why = snapshot_dir(hf)
    if not snap:
        return None, why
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


def resolve_gguf(hf, rel):
    """A GGUF named by a repo-relative path (or absolute path) inside the `hf` repo's cached snapshot, or (None, why)."""
    repo = hf.partition(":")[0]
    snap, why = snapshot_dir(hf)
    if not snap:
        return None, why
    path = rel if os.path.isabs(rel) else os.path.join(snap, rel)
    if not os.path.exists(path):
        return None, f"{rel} of {repo} is not in the HF cache (run: tools/bench.sh fetch <name>)"
    return path, ""


def without_flag(args, flag, takes_value=True):
    out, i = [], 0
    while i < len(args):
        if args[i] == flag:
            i += 2 if takes_value else 1
        else:
            out.append(args[i])
            i += 1
    return out


def tuning_args(p, engine_args, model_file):
    """engine-args with the preset's own tuning keys applied."""
    args = list(engine_args)
    for key, flag in FLAG_KEYS.items():
        if p.get(key):
            args = without_flag(args, flag) + [flag, p[key]]
    if p.get("leviathan"):
        args = without_flag(args, "--leviathan", False) + (["--leviathan"] if p["leviathan"] == "on" else [])
    if p.get("expert-profile") == "on":
        os.makedirs(os.path.join(WORK, "profiles"), exist_ok=True)
        args = without_flag(args, "--expert-profile") + ["--expert-profile",
                                                         os.path.join(WORK, "profiles", model_file + ".prof")]
    return args


def prune_slots():
    """Drop what a cut-off save left, files past the TTL, then the oldest while above the cap."""
    try:
        entries = [(e.stat().st_mtime, e.stat().st_size, e.path) for e in os.scandir(SLOT_DIR) if e.is_file()]
    except OSError:
        return
    entries.sort()
    used = sum(size for _, size, _ in entries)
    for mtime, size, path in entries:
        if path.endswith(".part") or time.time() - mtime > SLOT_TTL or used > SLOT_KEEP:
            try:
                os.remove(path)
                used -= size
            except OSError as e:
                log(f"slot cache: {e}")


def drafters():
    """The drafter list, read each time: the bench adds to it while the router runs."""
    try:
        with open(DRAFTERS_FILE, encoding="utf-8") as f:
            return json.load(f)
    except FileNotFoundError:
        return {}


def drafter_args(p):
    """(engine arguments for the preset's `drafter`, "") or (None, why)."""
    kind = p.get("drafter", "")
    if kind == "":
        return [], ""
    if kind == "none":
        return ["--no-draft"], ""
    repo = p.get("hf", "").partition(":")[0]
    ext = drafters().get(repo, {}).get(kind)
    if ext is None:
        if kind == "mtp":      # no external one listed: the model's built-in layer (Qwen4)
            return [], ""
        return None, f"no {kind} drafter is listed for {repo} in drafters.json"
    drepo, files = ext["repo"], ext["files"]
    paths = []
    for name, size, _ in files:
        path, why = resolve_model(drepo, name)
        if not path or os.path.getsize(path) != size:
            return None, f"{name} of {drepo} is missing or not the expected file (run: tools/bench.sh fetch <name>)"
        paths.append(path)   # the snapshot path: the engine reads the extension and the config beside it
    return ["--draft-model", paths[0]], ""


class Model:
    def __init__(self, name, preset):
        self.name, self.preset = name, preset
        self.state, self.proc, self.exit_code, self.failed, self.why = "unloaded", None, None, False, ""

    def args(self):
        p = self.preset
        a = ["strata-poly", "--hf-repo", p.get("hf", "")]
        if p.get("ctx-size"):
            a += ["--ctx-size", p["ctx-size"]]
        if p.get("ple-gguf"):   # model-cache reads it from here
            a += ["--ple-gguf", p["ple-gguf"]]
        return a

    def entry(self):
        st = {"value": self.state, "args": self.args(),
              "preset": f"[{self.name}]\n" + "".join(f"{k} = {v}\n" for k, v in self.preset.items())}
        if self.failed:
            st["failed"], st["exit_code"] = True, self.exit_code if self.exit_code is not None else 1
        e = {"id": self.name, "aliases": [], "tags": [], "object": "model", "owned_by": "poly-strata",
             "created": START, "status": st}
        if self.state == "loaded" and self.preset.get("ctx-size", "").isdigit():
            e["meta"] = {"n_ctx": int(self.preset["ctx-size"])}
        return e

    def command(self):
        """Write the run config (and, once, the tokenizer) and return (server command, "") or (None, why)."""
        p = self.preset
        bad = sorted(set(p) - KEYS)
        if bad:
            return None, f"unknown preset key(s) {', '.join(bad)}; supported: {', '.join(sorted(KEYS))}"
        if not p.get("hf") and not p.get("hf-file"):
            return None, "preset has no hf"
        path, why = resolve_model(p.get("hf", ""), p.get("hf-file", ""))
        if not path:
            return None, why
        ple_path = ""
        if p.get("ple-gguf"):
            ple_path, why = resolve_gguf(p.get("hf", ""), p["ple-gguf"])
            if not ple_path:
                return None, why
        # the snapshot link's target is a content hash, or the NVMe copy named by it: one tokenizer per model file
        out = os.path.join(WORK, "tokenizer", os.path.basename(os.path.realpath(path)))
        tok = os.path.join(out, "tokenizer")   # the tool writes this folder inside --out
        if not os.path.exists(os.path.join(tok, "vocab.json")):   # the last file it writes
            r = subprocess.run([sys.executable, os.path.join(APP, "terminal", "tools", "strata_tokenizer.py"),
                                "--gguf", path, "--out", out])
            if r.returncode:
                return None, "tokenizer extraction failed"
        args = [path]
        for key, flag in (("ctx-size", "--max-context"), ("kv", "--kv"), ("threads", "--threads"),
                          ("prompt-batch", "--prompt-batch")):
            if p.get(key):
                args += [flag, p[key]]
        args = ["--model"] + args + tuning_args(p, shlex.split(p.get("engine-args", "")),
                                                os.path.basename(os.path.realpath(path)))
        if ple_path:
            args = without_flag(args, "--ple-gguf") + ["--ple-gguf", ple_path]
        extra, why = drafter_args(p)
        if extra is None:
            return None, why
        args += extra
        # presence_penalty 0 unless the preset sets one: the model card's 1.5 would switch the MTP drafts off
        sampling = {"presence_penalty": 0.0}
        for k, (name, kind) in SAMPLING.items():
            if p.get(k):
                sampling[name] = kind(p[k])
        cfg = {"exe": ENGINE, "args": args, "cwd": WORK, "tokenizer": tok, "model_name": self.name,
               "log": self.log_path(), "sampling": sampling}
        if p.get("arch"):
            cfg["arch"] = p["arch"]
        if os.path.isdir(SLOT_DIR):
            cfg["slot_save_path"] = SLOT_DIR
        if p.get("reasoning", "").lower() == "off":
            cfg["reasoning_effort"] = "none"
        elif p.get("reasoning-effort"):
            v = p["reasoning-effort"]
            try:
                cfg["reasoning_effort"] = float(v)
            except ValueError:
                cfg["reasoning_effort"] = v
        # the server's own drafter choice: left on auto it may change these flags or retry without them
        if p.get("drafter"):
            cfg["drafting"] = {"none": "off", "mtp": "mtp"}.get(p["drafter"], "dflash2")   # dflash2: keep --draft-model
        conf = os.path.join(WORK, f"{self.name}.json")
        with open(conf, "w", encoding="utf-8") as f:
            json.dump(cfg, f, indent=1)
        return [sys.executable, "-u", SERVER, "--engine", "strata", "--config", conf, "--offline",
                "--host", CHILD[0], "--port", str(CHILD[1])], ""

    def log_path(self):
        return os.path.join(WORK, f"{self.name}.engine.log")


def follow(path, proc):
    """The server writes the engine's messages (an out-of-memory among them) to a file only: copy them to our
    log, where `docker logs` and bench.sh's gates read them."""
    with open(path, errors="replace") as f:
        while True:
            line = f.readline()
            if line:
                sys.stdout.write(line)
                sys.stdout.flush()
            elif proc.poll() is not None:
                return
            else:
                time.sleep(0.2)


def engines():
    """PIDs of the running engines. The server puts its engine in a process group of its own, so a killed
    server's group does not cover it."""
    found = []
    for pid in os.listdir("/proc"):
        if pid.isdigit():
            try:
                with open(f"/proc/{pid}/cmdline", "rb") as f:
                    if f.read().split(b"\0")[0] == ENGINE.encode():
                        found.append(int(pid))
            except OSError:
                pass
    return found


def end_engines():
    t0 = time.time()
    while engines():
        if time.time() - t0 > 5:
            for pid in engines():
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
        if time.time() - t0 > 60:
            log("an engine process would not exit")
            return
        time.sleep(0.2)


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
            end_engines()
            open(m.log_path(), "w").close()
            m.proc = subprocess.Popen(cmd, stdout=sys.stdout, stderr=sys.stderr, start_new_session=True,
                                      cwd=WORK)
            threading.Thread(target=follow, args=(m.log_path(), m.proc), daemon=True).start()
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
                c.request("GET", "/health")
                ok = json.loads(c.getresponse().read()).get("loaded") is True
                c.close()
            except (OSError, ValueError, http.client.HTTPException):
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
                end_engines()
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
        if proc:
            end_engines()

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
        if method == "POST" and path == "/slots/0":
            return self.slot(data, name)
        if path not in PROXY.get(method, ()):
            return self.err(404, f"{method} {path} is not served")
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

    def slot(self, data, name):
        """Forward a save or restore to the server of the loaded model, and to no other."""
        if name not in ROUTER.models:
            return self.err(404 if name else 400, f"model '{name}' not found" if name else "no model named")
        m = ROUTER.models[name]
        if m.state != "loaded":
            return self.err(409, f"model '{name}' is not loaded")
        if "action=save" in self.path:
            prune_slots()
        return self.proxy("POST", data, m)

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
        self.send_response(204)
        self.end_headers()


def main():
    global ROUTER
    os.makedirs(WORK, exist_ok=True)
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
