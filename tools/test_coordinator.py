#!/usr/bin/env python3
"""Offline test of openresty's coordinator: human priority, the bot hold.

    python3 tools/test_coordinator.py            # the working tree
    python3 tools/test_coordinator.py --ref HEAD # a commit, to show what fails

Starts a private docker network with tools/coord_mock.py standing in for all
the backends (more mocks play prism-, raon- and inkling-llama-cpp, the
routers that share :8080 with llama-cpp) and a throwaway openresty running the
real nginx.conf and Lua from openresty/. Nothing touches the live stack or the GPU. cortex.lua's
HUMAN_HOLD and BOT_HOLD_CAP are shortened to HOLD and CAP below so a run takes
about a minute; every other line is the shipped code.
"""
import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
IMAGE = "openresty/openresty:bookworm-fat"
MOCK_IMAGE = "python:3.11-slim"
HOLD = 3
CAP = 6
SLOT_TIMEOUT = 2    # cortex.SLOT_SAVE_TIMEOUT / SLOT_RESTORE_TIMEOUT in the test
LUA = ("coordinator.lua", "availability.lua", "cortex.lua", "log.lua", "models_list.lua")
# :8080 models that route to prism- / raon- / inkling-llama-cpp (their
# models.ini section names); every other :8080 model goes to llama-cpp
PRISM_MODELS = ("m-prism", "m-prism2")
RAON_MODELS = ("m-raon", "m-raon2")
INKLING_MODELS = ("m-inkling", "m-inkling2")
STRATA_MODELS = ("m-strata", "m-strata2")   # poly-strata: not llama.cpp, same router API
# the extra :8080 routers: (suffix, host, backend key, its models)
EXTRA = (("pmock", "prism-llama-cpp", "prism_llama_cpp", PRISM_MODELS),
         ("rmock", "raon-llama-cpp", "raon_llama_cpp", RAON_MODELS),
         ("imock", "inkling-llama-cpp", "inkling_llama_cpp", INKLING_MODELS),
         ("smock", "poly-strata", "poly_strata", STRATA_MODELS))


def router_of(model):
    """The backend key that should serve a :8080 model."""
    for _, _, key, models in EXTRA:
        if model in models:
            return key
    return "llama_cpp"


def sh(*cmd, check=True):
    return subprocess.run(cmd, check=check, capture_output=True, text=True).stdout.strip()


def stage(ref, out):
    """Copy openresty/ at `ref` (None: the working tree) into `out`."""
    os.makedirs(out, exist_ok=True)
    for f in ("nginx.conf",) + LUA:
        if ref is None:
            src = os.path.join(ROOT, "openresty", f)
            if os.path.exists(src):
                shutil.copy(src, os.path.join(out, f))
        else:
            r = subprocess.run(["git", "-C", ROOT, "show", f"{ref}:openresty/{f}"],
                               capture_output=True, text=True)
            if r.returncode == 0:
                with open(os.path.join(out, f), "w") as fh:
                    fh.write(r.stdout)
    pol = os.path.join(out, "cortex.lua")
    if os.path.exists(pol):
        s = open(pol).read()
        s = re.sub(r"M\.HUMAN_HOLD = \d+", f"M.HUMAN_HOLD = {HOLD}", s)
        s = re.sub(r"M\.BOT_HOLD_CAP = \d+", f"M.BOT_HOLD_CAP = {CAP}", s)
        s = re.sub(r"M\.SLOT_SAVE_TIMEOUT = \d+", f"M.SLOT_SAVE_TIMEOUT = {SLOT_TIMEOUT}", s)
        s = re.sub(r"M\.SLOT_RESTORE_TIMEOUT = \d+", f"M.SLOT_RESTORE_TIMEOUT = {SLOT_TIMEOUT}", s)
        s = re.sub(r"M\.MODEL_LOAD_TIMEOUT = \d+", "M.MODEL_LOAD_TIMEOUT = 10", s)
        open(pol, "w").write(s)
    for _, host, _, models in EXTRA:
        with open(os.path.join(out, host.replace("-llama-cpp", "") + "-models.ini"), "w") as fh:
            fh.write("[*]\nctx-size = 4096\n\n" + "".join(f"[{m}]\nhf = x/y\n\n" for m in models))


class Stack:
    def __init__(self, conf_dir):
        self.name = f"cortex-coordtest-{os.getpid()}"
        sh("docker", "network", "create", self.name)
        sh("docker", "run", "-d", "--name", self.name + "-mock", "--network", self.name,
           "--network-alias", "llama-cpp", "--network-alias", "ollama",
           "--network-alias", "nllb",
           "-v", os.path.join(ROOT, "tools", "coord_mock.py") + ":/m.py:ro",
           MOCK_IMAGE, "python", "-u", "/m.py")
        vols = ["-v", os.path.join(conf_dir, "nginx.conf") + ":/etc/nginx/conf.d/default.conf:ro"]
        for suffix, host, key, _ in EXTRA:
            sh("docker", "run", "-d", "--name", self.name + "-" + suffix, "--network", self.name,
               "--network-alias", host, "-e", "MOCK_8080=" + key,
               "-v", os.path.join(ROOT, "tools", "coord_mock.py") + ":/m.py:ro",
               MOCK_IMAGE, "python", "-u", "/m.py")
            ini = host.replace("-llama-cpp", "") + "-models.ini"
            vols += ["-v", os.path.join(conf_dir, ini) + ":/etc/nginx/" + ini + ":ro"]
        for f in LUA:
            p = os.path.join(conf_dir, f)
            if os.path.exists(p):
                vols += ["-v", f"{p}:/etc/nginx/lua/{f}:ro"]
        sh("docker", "run", "-d", "--name", self.name + "-or", "--network", self.name,
           "-p", "127.0.0.1::8080", "-p", "127.0.0.1::11434", "-p", "127.0.0.1::5002",
           *vols, IMAGE)
        self.wait_up()

    def restart_openresty(self):
        """Fresh shared dicts while the mocks keep what they hold -- what a
        real openresty restart looks like to the coordinator."""
        sh("docker", "restart", self.name + "-or")
        self.wait_up()

    def wait_up(self):
        self.port = {}
        for p in (8080, 11434, 5002):
            self.port[p] = int(sh("docker", "port", self.name + "-or", str(p)).split(":")[-1])
        deadline = time.time() + 30
        while time.time() < deadline:
            try:
                self.get(8080, "/v1/models")
                return
            except Exception:
                time.sleep(0.3)
        raise RuntimeError("openresty did not come up:\n" + self.logs())

    def url(self, port, path):
        return f"http://127.0.0.1:{self.port[port]}{path}"

    def get(self, port, path):
        with urllib.request.urlopen(self.url(port, path), timeout=5) as r:
            return json.loads(r.read())

    def logs(self):
        return sh("docker", "logs", self.name + "-or", check=False) + \
            subprocess.run(["docker", "logs", self.name + "-or"], capture_output=True,
                           text=True).stderr

    def close(self):
        for c in ("-or", "-mock") + tuple("-" + e[0] for e in EXTRA):
            subprocess.run(["docker", "rm", "-f", self.name + c], capture_output=True)
        subprocess.run(["docker", "network", "rm", self.name], capture_output=True)


class Call(threading.Thread):
    """One POST on its own thread, timed from the shared t0."""

    def __init__(self, stack, t0, port, model, delay, bot, after=0.0, timeout=30, headers=None):
        super().__init__(daemon=True)
        self.args = (stack, t0, port, model, delay, bot, after, timeout)
        self.extra = headers or {}
        self.status = self.held = self.end = self.body = None

    def run(self):
        stack, t0, port, model, delay, bot, after, timeout = self.args
        time.sleep(after)
        path = "/api/generate" if port == 11434 else "/v1/chat/completions"
        req = urllib.request.Request(
            stack.url(port, path), method="POST",
            data=json.dumps({"model": model, "delay": delay}).encode(),
            headers={"Content-Type": "application/json",
                     **({"X-Cortex-Client": "bot"} if bot else {}), **self.extra})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                self.status = r.status
                self.body = json.loads(r.read() or b"{}")
        except urllib.error.HTTPError as e:
            self.status, self.held = e.code, e.headers.get("X-Cortex-Held")
        except Exception as e:                    # client-side timeout: an abort
            self.status = f"abort ({type(e).__name__})"
        self.end = time.time() - t0


def settle(stack):
    """Wait out the human hold and require nothing left counted."""
    time.sleep(HOLD + 1)
    a = stack.get(8080, "/availability")
    leaks = {k: v for k, v in a["in_flight"].items() if v}
    assert not leaks, f"in-flight counts leaked: {a}"
    assert not a.get("human_pending"), f"human_pending leaked: {a}"


FAILS = []


def check(name, cond, detail):
    print(("  ok   " if cond else "  FAIL ") + name + ("" if cond else f": {detail}"))
    if not cond:
        FAILS.append(name)


def scenario_human_waits_only_for_the_call_in_flight(stack):
    """A bot call is running; a human arrives; the bot's next call, for the
    resident model, must not cut in front of the human -- and must then stay
    out until the human has been quiet HOLD seconds."""
    print("human waits only for the bot call in flight")
    t0 = time.time()
    b1 = Call(stack, t0, 8080, "m-bot", 2.0, bot=True)
    h = Call(stack, t0, 11434, "m-human", 0.2, bot=False, after=0.3)
    b2 = Call(stack, t0, 8080, "m-bot", 0.1, bot=True, after=0.6)
    for c in (b1, h, b2):
        c.start()
    for c in (b1, h, b2):
        c.join()
    check("the bot call in flight is not interrupted", b1.status == 200, b1.status)
    check("the human is served right after it", h.status == 200 and h.end < 2.0 + 1.5,
          (h.status, h.end))
    check("the bot's next call waits for the human", b2.end > h.end, (b2.end, h.end))
    check("and stays out for the hold window", b2.status == 200 and b2.end >= h.end + HOLD - 0.5,
          (b2.status, b2.end, h.end))
    settle(stack)


def scenario_bot_sharing_the_human_model_is_not_held(stack):
    print("a bot sharing the human's model goes straight through; one that would evict it waits")
    t0 = time.time()
    h = Call(stack, t0, 11434, "m-human", 0.2, bot=False)
    same = Call(stack, t0, 11434, "m-human", 0.1, bot=True, after=0.6)
    other = Call(stack, t0, 8080, "m-bot", 0.1, bot=True, after=0.7)
    for c in (h, same, other):
        c.start()
    for c in (h, same, other):
        c.join()
    check("same-model bot not held", same.status == 200 and same.end < 1.5, (same.status, same.end))
    check("evicting bot held for the window", other.status == 200 and other.end >= h.end + HOLD - 0.5,
          (other.status, other.end, h.end))
    settle(stack)


def scenario_hold_cap_answers_503(stack):
    print("a bot held past the cap gets 503 X-Cortex-Held: human")
    t0 = time.time()
    humans = [Call(stack, t0, 11434, "m-human", 0.1, bot=False, after=i * 1.0)
              for i in range(CAP + 3)]
    bot = Call(stack, t0, 8080, "m-bot", 0.1, bot=True, after=0.5)
    for c in humans + [bot]:
        c.start()
    for c in humans + [bot]:
        c.join()
    check("503 with the held marker", bot.status == 503 and bot.held == "human",
          (bot.status, bot.held))
    check("after the cap, not before", bot.end is not None and CAP - 0.5 <= bot.end - 0.5 <= CAP + 2,
          bot.end)
    settle(stack)


def scenario_availability_reports_the_human(stack):
    print("/availability reports human_pending and human_idle_for")
    t0 = time.time()
    h = Call(stack, t0, 11434, "m-human", 1.5, bot=False)
    h.start()
    time.sleep(0.6)
    during = stack.get(5002, "/availability")
    h.join()
    time.sleep(1.0)
    after = stack.get(8080, "/availability")
    check("pending while it runs", during.get("human_pending") is True and during.get("human_idle_for") == 0,
          during)
    check("idle_for counts after it ends", after.get("human_pending") is False
          and isinstance(after.get("human_idle_for"), (int, float)) and after["human_idle_for"] >= 0.5,
          after)
    settle(stack)


def scenario_aborts_release_everything(stack):
    print("a client that hangs up while held or draining leaves nothing counted")
    t0 = time.time()
    b = Call(stack, t0, 8080, "m-bot", 2.5, bot=True)
    h = Call(stack, t0, 11434, "m-human", 0.1, bot=False, after=0.3, timeout=1.0)   # aborts in drain
    for c in (b, h):
        c.start()
    for c in (b, h):
        c.join()
    a = stack.get(8080, "/availability")
    check("human aborted mid-drain is not still pending", str(h.status).startswith("abort")
          and a.get("human_pending") is False, (h.status, a))
    # it held the switch key while it drained; a leaked key would park every
    # later switch for the key's TTL (~700s)
    nxt = Call(stack, time.time(), 8080, "m-x", 0.1, bot=False, timeout=5)
    nxt.start(); nxt.join()
    check("the switch key it held is released", nxt.status == 200, nxt.status)
    # a human request now sets the hold; a bot gives up while held
    t0 = time.time()
    h2 = Call(stack, t0, 11434, "m-human", 0.1, bot=False)
    held = Call(stack, t0, 8080, "m-bot", 0.1, bot=True, after=0.4, timeout=1.0)
    for c in (h2, held):
        c.start()
    for c in (h2, held):
        c.join()
    check("held bot that hung up is not counted", str(held.status).startswith("abort")
          and not any(stack.get(8080, "/availability")["in_flight"].values()),
          (held.status, stack.get(8080, "/availability")))
    settle(stack)


def scenario_concurrent_switches_do_not_deadlock(stack):
    """opencode sends requests for different models on one backend at once.
    Each counted itself in flight before draining and waited for the count to
    fall to itself -- so two waiters waited on each other until a client gave
    up (cortex logs 2026-10-01 23:49: "drain llama_cpp (3 active, target 1)")."""
    print("concurrent requests for different models on one backend all complete")
    t0 = time.time()
    seed = Call(stack, t0, 8080, "m-a", 0.1, bot=False)
    seed.start(); seed.join()
    t0 = time.time()
    calls = [Call(stack, t0, 8080, m, 0.3, bot=False, timeout=15)
             for m in ("m-b", "m-c", "m-b", "m-d")]
    for c in calls:
        c.start()
    for c in calls:
        c.join()
    check("every request served", all(c.status == 200 for c in calls),
          [(c.status, c.end) for c in calls])
    check("promptly", all(c.end is not None and c.end < 8 for c in calls),
          [c.end for c in calls])
    a = stack.get(8080, "/availability")
    check("nothing left counted", not any(a["in_flight"].values()) and not a.get("human_pending"), a)
    settle(stack)


def loaded_on_8080(stack):
    """{model: backend} for every model a router reports loaded, read through
    the merged GET /v1/models (the mocks list only their loaded model)."""
    out = {}
    for e in stack.get(8080, "/v1/models").get("data", []):
        if (e.get("status") or {}).get("value") == "loaded":
            out[e["id"]] = router_of(e["id"])
    return out


def scenario_prism_routes_by_model_and_switches(stack):
    """:8080 serves two llama.cpp routers; the model name picks one, and moving
    between them unloads the other, like any backend switch."""
    print("a prism model on :8080 goes to prism-llama-cpp; switching unloads the other router")
    t0 = time.time()
    a = Call(stack, t0, 8080, "m-a", 0.1, bot=False)
    a.start(); a.join()
    check("a llama model is served by llama-cpp", a.status == 200
          and (a.body or {}).get("backend") == "llama_cpp", (a.status, a.body))
    p = Call(stack, time.time(), 8080, "m-prism", 0.1, bot=False)
    p.start(); p.join()
    check("a prism model is served by prism-llama-cpp", p.status == 200
          and (p.body or {}).get("backend") == "prism_llama_cpp", (p.status, p.body))
    check("and llama-cpp was unloaded first", loaded_on_8080(stack) == {"m-prism": "prism_llama_cpp"},
          loaded_on_8080(stack))
    av = stack.get(8080, "/availability")
    check("availability names the prism backend", av.get("backend") == "prism_llama_cpp"
          and "prism_llama_cpp" in av.get("in_flight", {}), av)
    b = Call(stack, time.time(), 8080, "m-a", 0.1, bot=False)
    b.start(); b.join()
    check("back to llama-cpp unloads prism-llama-cpp", b.status == 200
          and loaded_on_8080(stack) == {"m-a": "llama_cpp"}, (b.status, loaded_on_8080(stack)))
    props = stack.get(8080, "/props?model=m-prism")
    check("a GET naming a prism model reaches prism-llama-cpp",
          props.get("backend") == "prism_llama_cpp", props)
    check("a GET naming no model reaches llama-cpp",
          stack.get(8080, "/props").get("backend") == "llama_cpp", stack.get(8080, "/props"))
    settle(stack)


def scenario_raon_routes_and_switches_from_another_extra_router(stack):
    """A third router, raon-llama-cpp: moving between two non-default routers
    unloads the one left behind."""
    print("a Raon model goes to raon-llama-cpp; leaving prism-llama-cpp for it unloads prism")
    f = Call(stack, time.time(), 8080, "m-prism", 0.1, bot=False)
    f.start(); f.join()
    r = Call(stack, time.time(), 8080, "m-raon", 0.1, bot=False)
    r.start(); r.join()
    check("a Raon model is served by raon-llama-cpp", r.status == 200
          and (r.body or {}).get("backend") == "raon_llama_cpp", (r.status, r.body))
    check("and prism-llama-cpp was unloaded first", loaded_on_8080(stack) == {"m-raon": "raon_llama_cpp"},
          loaded_on_8080(stack))
    a = Call(stack, time.time(), 8080, "m-a", 0.1, bot=False)
    a.start(); a.join()
    check("back to llama-cpp unloads raon-llama-cpp", a.status == 200
          and loaded_on_8080(stack) == {"m-a": "llama_cpp"}, (a.status, loaded_on_8080(stack)))
    settle(stack)


def scenario_inkling_routes_and_switches(stack):
    """A fourth router, inkling-llama-cpp (built from a source tarball, but
    to the coordinator just another router): it takes its own models, and
    leaving raon-llama-cpp for it unloads raon."""
    print("an Inkling model goes to inkling-llama-cpp; leaving raon-llama-cpp for it unloads raon")
    r = Call(stack, time.time(), 8080, "m-raon", 0.1, bot=False)
    r.start(); r.join()
    i = Call(stack, time.time(), 8080, "m-inkling", 0.1, bot=False)
    i.start(); i.join()
    check("an Inkling model is served by inkling-llama-cpp", i.status == 200
          and (i.body or {}).get("backend") == "inkling_llama_cpp", (i.status, i.body))
    check("and raon-llama-cpp was unloaded first",
          loaded_on_8080(stack) == {"m-inkling": "inkling_llama_cpp"}, loaded_on_8080(stack))
    props = stack.get(8080, "/props?model=m-inkling2")
    check("a GET naming an Inkling model reaches inkling-llama-cpp",
          props.get("backend") == "inkling_llama_cpp", props)
    av = stack.get(8080, "/availability")
    check("availability counts the inkling backend", "inkling_llama_cpp" in av.get("in_flight", {}), av)
    a = Call(stack, time.time(), 8080, "m-a", 0.1, bot=False)
    a.start(); a.join()
    check("back to llama-cpp unloads inkling-llama-cpp", a.status == 200
          and loaded_on_8080(stack) == {"m-a": "llama_cpp"}, (a.status, loaded_on_8080(stack)))
    settle(stack)


def scenario_poly_strata_routes_and_switches(stack):
    """poly-strata is not a llama.cpp engine (its router.py only speaks the router API), so its host
    name does not match `*-llama-cpp`: it takes its own models, is unloaded when another router is
    asked for a model, and its slots and models listing are reached through the internal locations."""
    print("a PolyStrata model goes to poly-strata; leaving it for llama-cpp unloads it")
    s = Call(stack, time.time(), 8080, "m-strata", 0.1, bot=False)
    s.start(); s.join()
    check("a PolyStrata model is served by poly-strata", s.status == 200
          and (s.body or {}).get("backend") == "poly_strata", (s.status, s.body))
    props = stack.get(8080, "/props?model=m-strata2")
    check("a GET naming it reaches poly-strata",
          props.get("backend") == "poly_strata", props)
    av = stack.get(8080, "/availability")
    check("availability counts the poly_strata backend", "poly_strata" in av.get("in_flight", {}), av)
    models = stack.get(8080, "/v1/models")
    ids = [m.get("id") for m in (models.get("data") or [])]
    check("/v1/models lists the loaded model once", ids.count("m-strata") == 1, ids)
    a = Call(stack, time.time(), 8080, "m-a", 0.1, bot=False)
    a.start(); a.join()
    check("back to llama-cpp unloads poly-strata", a.status == 200
          and loaded_on_8080(stack) == {"m-a": "llama_cpp"}, (a.status, loaded_on_8080(stack)))
    settle(stack)


def scenario_mixed_routers_concurrently(stack):
    print("concurrent requests across all :8080 routers all complete, nothing left counted")
    t0 = time.time()
    calls = [Call(stack, t0, 8080, m, 0.3, bot=False, timeout=20)
             for m in ("m-a", "m-prism", "m-raon", "m-inkling", "m-b", "m-prism2",
                       "m-raon2", "m-inkling2", "m-prism", "m-strata", "m-strata2")]
    for c in calls:
        c.start()
    for c in calls:
        c.join()
    check("every request served", all(c.status == 200 for c in calls),
          [(c.status, c.end) for c in calls])
    check("each by its own router", all((c.body or {}).get("backend") ==
          router_of(c.args[3]) for c in calls),
          [(c.args[3], (c.body or {}).get("backend")) for c in calls])
    check("one model resident at the end", len(loaded_on_8080(stack)) == 1, loaded_on_8080(stack))
    settle(stack)


def scenario_fresh_state_unloads_what_is_resident(stack):
    """After an openresty restart the shared dicts are empty while a router
    still holds a model; the first switch must clear it, not load beside it."""
    print("after an openresty restart the first request clears what a backend still holds")
    a = Call(stack, time.time(), 8080, "m-raon", 0.1, bot=False)
    a.start(); a.join()
    stack.restart_openresty()
    check("state is empty after the restart", stack.get(8080, "/availability").get("backend") is None,
          stack.get(8080, "/availability"))
    p = Call(stack, time.time(), 8080, "m-prism", 0.1, bot=False)
    p.start(); p.join()
    check("raon-llama-cpp's leftover model was unloaded", p.status == 200
          and loaded_on_8080(stack) == {"m-prism": "prism_llama_cpp"}, (p.status, loaded_on_8080(stack)))
    settle(stack)


def mock(stack, suffix, path, body=None):
    """GET (body None) or POST a mock's control endpoint, from inside its container."""
    code = ("import json,urllib.request as u;"
            f"r=u.Request('http://localhost:8080{path}',"
            + ("None" if body is None else repr(json.dumps(body).encode())) +
            ",{'Content-Type':'application/json'});print(u.urlopen(r).read().decode())")
    return json.loads(sh("docker", "exec", stack.name + "-" + suffix, "python", "-c", code))


def reset_mocks(stack):
    for suffix in ("mock",) + tuple(e[0] for e in EXTRA):
        mock(stack, suffix, "/__reset", {})


def events(stack, suffix="mock", backend="llama_cpp"):
    """[(event, model)] the mock logged for `backend`, in order."""
    return [(e, m) for _, b, e, m in mock(stack, suffix, "/__log") if b == backend]


def call(stack, model, port=8080, headers=None, timeout=20):
    c = Call(stack, time.time(), port, model, 0.1, bot=False, timeout=timeout, headers=headers)
    c.start(); c.join()
    return c


def scenario_slot_cache_saves_and_restores(stack):
    print("slot cache: saved before the unload, restored after the load and before the request")
    reset_mocks(stack)
    call(stack, "m-a")
    b = call(stack, "m-b")
    ev = events(stack)
    check("the evicted model is saved, then unloaded",
          ("save", "m-a") in ev and ev.index(("save", "m-a")) < ev.index(("unload", "m-a")), ev)
    check("a model never saved: restore misses, request still served",
          b.status == 200 and ("restore-missing", "m-b") in ev, (b.status, ev))
    reset_mocks(stack)
    call(stack, "m-b")
    call(stack, "m-a")         # saves m-b
    back = call(stack, "m-b")  # restores m-b
    ev = events(stack)
    i_load, i_rest = ev.index(("load", "m-b"), 1), ev.index(("restore", "m-b"))
    i_inf = max(i for i, x in enumerate(ev) if x == ("infer", "m-b"))
    check("switching back: load, then restore, then the request", back.status == 200
          and i_load < i_rest < i_inf, ev)
    # across routers: leaving llama-cpp for raon saves on llama-cpp, coming back restores
    reset_mocks(stack)
    call(stack, "m-a")
    call(stack, "m-raon")
    call(stack, "m-a")
    ev = events(stack)
    check("across routers: saved on leaving, restored on return",
          ("save", "m-a") in ev and ("restore", "m-a") in ev, ev)
    check("the raon model was saved on its own router",
          ("save", "m-raon") in events(stack, "rmock", "raon_llama_cpp"),
          events(stack, "rmock", "raon_llama_cpp"))
    settle(stack)


def scenario_slot_cache_poly_strata(stack):
    print("slot cache: PolyStrata models are saved and restored, between two of them and across routers")
    reset_mocks(stack)
    call(stack, "m-strata")
    call(stack, "m-strata2")
    call(stack, "m-strata")    # poly -> poly, back
    call(stack, "m-a")
    call(stack, "m-strata")    # poly -> llama.cpp -> poly
    ev = events(stack, "smock", "poly_strata")
    check("saved before each unload", ev.count(("save", "m-strata")) == 2 and ("save", "m-strata2") in ev
          and ev.index(("save", "m-strata")) < ev.index(("unload", "m-strata")), ev)
    check("restored on each return", ev.count(("restore", "m-strata")) == 2, ev)
    settle(stack)


def scenario_slot_cache_failures_never_block(stack):
    print("slot cache: a failed or slow save, and a missing file, never block the switch")
    reset_mocks(stack)
    call(stack, "m-a")
    mock(stack, "mock", "/__control", {"save_fail": True})
    b = call(stack, "m-b")
    ev = events(stack)
    check("a failing save still unloads and switches", b.status == 200
          and ("save-failed", "m-a") in ev and ("unload", "m-a") in ev, (b.status, ev))
    mock(stack, "mock", "/__control", {"save_fail": False, "save_delay": SLOT_TIMEOUT + 2})
    t = time.time()
    c = call(stack, "m-c")
    took = time.time() - t
    check("a save slower than the timeout still switches, after about the timeout",
          c.status == 200 and SLOT_TIMEOUT - 0.5 <= took < SLOT_TIMEOUT + 4, (c.status, took))
    mock(stack, "mock", "/__control", {"save_delay": 0})
    time.sleep(SLOT_TIMEOUT + 2.5)   # let the slow save's thread finish in the mock
    settle(stack)


def scenario_slot_cache_skip_header_and_other_backends(stack):
    print("slot cache: the bench header and non-llama.cpp backends make no slot calls")
    reset_mocks(stack)
    call(stack, "m-a", headers={"X-Cortex-No-Slot-Cache": "1"})
    call(stack, "m-b", headers={"X-Cortex-No-Slot-Cache": "1"})
    call(stack, "m-a", headers={"X-Cortex-No-Slot-Cache": "1"})
    ev = events(stack)
    slot = [x for x in ev if x[0].startswith(("save", "restore")) or x[0] == "load"]
    check("a request with X-Cortex-No-Slot-Cache neither saves nor restores", not slot, ev)
    reset_mocks(stack)
    call(stack, "m-a")
    call(stack, "m-human", port=11434)
    call(stack, "m-nllb", port=5002)
    ol = events(stack, "mock", "ollama") + events(stack, "mock", "nllb")
    check("ollama and nllb get no slot calls",
          not [x for x in ol if x[0].startswith(("save", "restore", "load"))], ol)
    check("leaving llama-cpp for ollama still saves the llama model",
          ("save", "m-a") in events(stack), events(stack))
    settle(stack)


def scenario_slot_cache_waiter_during_restore(stack):
    print("slot cache: a request arriving during the load and restore waits for them")
    reset_mocks(stack)
    call(stack, "m-a")
    call(stack, "m-b")                    # saves m-a
    mock(stack, "mock", "/__control", {"load_delay": 1.5})
    t0 = time.time()
    first = Call(stack, t0, 8080, "m-a", 0.1, bot=False, timeout=20)
    second = Call(stack, t0, 8080, "m-a", 0.1, bot=False, after=0.5, timeout=20)
    for c in (first, second):
        c.start()
    for c in (first, second):
        c.join()
    mock(stack, "mock", "/__control", {"load_delay": 0})
    ev = events(stack)
    i_rest = ev.index(("restore", "m-a"))
    infers = [i for i, x in enumerate(ev) if x == ("infer", "m-a")]
    check("both served", first.status == 200 and second.status == 200, (first.status, second.status))
    check("no request reached the model before the restore", infers and min(infers[-2:]) > i_rest, ev)
    settle(stack)


def scenario_slot_cache_off(stack, conf):
    print("slot cache: SLOT_CACHE = false makes no slot calls at all")
    pol = os.path.join(conf, "cortex.lua")
    s = open(pol).read()
    with open(pol, "r+") as fh:      # in place: the container binds this inode
        fh.seek(0); fh.write(s.replace("M.SLOT_CACHE = true", "M.SLOT_CACHE = false")); fh.truncate()
    try:
        stack.restart_openresty()
        reset_mocks(stack)
        call(stack, "m-a"); call(stack, "m-b"); call(stack, "m-a")
        ev = events(stack)
        check("no save, load or restore", not [x for x in ev if x[0].startswith(("save", "restore", "load"))], ev)
    finally:
        with open(pol, "r+") as fh:
            fh.seek(0); fh.write(s); fh.truncate()
        stack.restart_openresty()
    settle(stack)


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--ref", help="test openresty/ as of this commit instead of the working tree")
    args = ap.parse_args()
    conf = tempfile.mkdtemp(prefix="coordtest-")
    stage(args.ref, conf)
    stack = Stack(conf)
    try:
        for fn in (scenario_human_waits_only_for_the_call_in_flight,
                   scenario_bot_sharing_the_human_model_is_not_held,
                   scenario_hold_cap_answers_503,
                   scenario_availability_reports_the_human,
                   scenario_aborts_release_everything,
                   scenario_concurrent_switches_do_not_deadlock,
                   scenario_prism_routes_by_model_and_switches,
                   scenario_raon_routes_and_switches_from_another_extra_router,
                   scenario_inkling_routes_and_switches,
                   scenario_poly_strata_routes_and_switches,
                   scenario_mixed_routers_concurrently,
                   scenario_fresh_state_unloads_what_is_resident,
                   scenario_slot_cache_saves_and_restores,
                   scenario_slot_cache_poly_strata,
                   scenario_slot_cache_failures_never_block,
                   scenario_slot_cache_skip_header_and_other_backends,
                   scenario_slot_cache_waiter_during_restore,
                   scenario_slot_cache_off):
            try:
                fn(stack, conf) if fn is scenario_slot_cache_off else fn(stack)
            except Exception as e:
                check(fn.__name__, False, f"{type(e).__name__}: {e}")
    finally:
        if FAILS and os.environ.get("COORDTEST_LOGS"):
            print(stack.logs()[-6000:])
        stack.close()
        shutil.rmtree(conf, ignore_errors=True)
    print(f"{len(FAILS)} failed" if FAILS else "all passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
