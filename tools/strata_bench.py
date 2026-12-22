#!/usr/bin/env python3
"""Drafter comparison and prompt-batch sweep for one entry of poly-strata/models.ini (called by tools/bench.sh).

usage: strata_bench.py [--drafters] [--no-inherit] <models.ini> <models dir> <entry>
       strata_bench.py --fetch <models.ini> <models dir> <entry>      (download the entry's external drafter)

--drafters (bench.sh all) first picks the entry's `drafter`, at its current prompt-batch: none, the built-in MTP
(Qwen4) and each external drafter (router.py DRAFTERS, downloaded first). Each gets a restart, the same warm-up, then
3 rounds of three prompts (code, prose, agent) with the entry's own sampling and a fixed seed per round, and one long
prompt as the memory gate. A drafter is kept only if it drafted, its decode rate is over 2% above `none`, and its
slowest round beats the fastest round of `none`; the fastest such drafter wins, else `drafter = none`.

For the entry it tries --prompt-batch 1024, 2048, 4096, 8192 (the engine's default is 1024), one router restart
per value, through openresty :8080 like any client. Each candidate is loaded, warmed up, then measured:
  - prefill: 2 requests of a long prompt (70% of the entry's ctx-size, a unique tag in front so the engine's
    conversation cache cannot reuse anything), 32 generated tokens each; median prompt tokens/s
  - decode: 3 requests of a short prompt, 800 generated tokens; median tokens/s
  - determinism: one fixed greedy prompt; its output hash is compared with the first candidate's (a warning only)
Gates (never relaxed): a candidate fails if the request errors, the engine log shows an out-of-memory or load
failure, or its decode median is below 95% of the first candidate's. The log gate is scoped to the candidate's
own run (from its start time, not a fixed window). The sweep climbs while prefill gains at least
3% over the best passing value, and stops at the first failure or smaller gain. If 1024 itself fails it
descends (512, 256, 128). The winner is written to the entry as `prompt-batch = N` and the record to
<backend>/models/<entry>.json (the llama.cpp record layout, so tools/gen_metrics.sh picks it up). models.ini is restored if the run is interrupted.
Families: entries that differ only in sampling or reasoning keys (SAMPLING_KEYS) run the same engine with the same
memory use, so prompt-batch is the same. The first such entry in the ini is the head; only the head is swept, and its
value and a record naming it are copied to the siblings. Naming a sibling copies from a head that already has a record
(without touching the GPU) or sweeps the head first. --no-inherit sweeps the named entry itself.
About the backend: docs/reference/polystrata.md."""
import hashlib, json, os, re, statistics as st, subprocess, sys, time, urllib.request, uuid

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(ROOT, "poly-strata"))
import router   # DRAFTERS and resolve_model, against the host's HF cache
router.HUB = os.path.join(ROOT, ".local", "llama-cpp_data", "hub")
URL = "http://localhost:8080/v1/chat/completions"
SERVICE, CONTAINER = "poly-strata", "cortex-poly-strata-1"
UP = [1024, 2048, 4096, 8192]
DOWN = [512, 256, 128]
MIN_GAIN, DECODE_FLOOR = 1.03, 0.95
FAIL_PAT = re.compile(r"no VRAM|out of memory|cudaMalloc|CUDA error|terminate called|failed to load|engine exited|exited with", re.I)
SHORT = "Write a long, detailed essay about the history of computing."
FIXED = "List the planets of the solar system in order from the sun, one per line, with one fact each."
PROMPTS = [
    ("code", "Write a Python class for an LRU cache with a time-to-live, with type hints and unit tests."),
    ("prose", "Explain to a new colleague how a web request travels from a browser to a database and back."),
    ("agent", "A service restarts every few minutes. Lay out, step by step, the shell commands you would run to find "
              "the cause, what each output would tell you, and how you would fix the three most likely causes."),
]
ROUNDS, DRAFT_TOKENS, MIN_REPLY, DRAFT_GAIN = 3, 1200, 100, 1.02


def log(*a):
    print("[strata-bench]", *a, flush=True)


def sh(cmd):
    return subprocess.run(cmd, shell=True, capture_output=True, text=True, cwd=ROOT)


def read_entry(ini, name):
    text = open(ini).read()
    m = re.search(r"(?m)^\[%s\]\n(.*?)(?=\n\[|\Z)" % re.escape(name), text, re.S)
    if not m:
        sys.exit("ERROR: no [%s] in %s" % (name, ini))
    kv = dict((k.strip(), v.strip()) for k, v in (l.split("=", 1) for l in m.group(1).split("\n")
              if "=" in l and not l.lstrip().startswith(";")))
    return text, kv


def set_key(ini, name, key, value):
    """Set `key = value` in [name], in place (the ini is a single-file mount: keep the inode)."""
    text = open(ini).read()
    m = re.search(r"(?m)^(\[%s\]\n)(.*?)(?=\n\[|\Z)" % re.escape(name), text, re.S)
    lines = m.group(2).rstrip("\n").split("\n")
    new, done = [], False
    for l in lines:
        if re.match(r"^%s\s*=" % re.escape(key), l):
            new.append("%-14s = %s" % (key, value)); done = True
        else:
            new.append(l)
    if not done:
        # insert above the section's trailing comments, so a key never lands below a comment block
        idx = max((i for i, l in enumerate(lines) if l.strip() and not l.lstrip().startswith(";")), default=-1)
        new.insert(idx + 1, "%-14s = %s" % (key, value))
    text = text[:m.start(2)] + "\n".join(new) + text[m.end(2):]
    write_ini(ini, text)


def write_ini(ini, text):
    with open(ini, "r+") as f:
        f.seek(0); f.write(text); f.truncate()


def restart():
    r = sh("docker compose restart %s" % SERVICE)
    if r.returncode:
        raise RuntimeError("restart failed: " + r.stderr[-200:])
    time.sleep(6)


def call(model, prompt, max_tokens, tag=True, timeout=1800, seed=None):
    """One chat request. Greedy, unless `seed` is given: then the entry's own sampling applies, as for a client."""
    body = {"model": model, "max_tokens": max_tokens, "cache_prompt": False,
            "messages": [{"role": "user", "content": ("[run %s]\n" % uuid.uuid4().hex[:8] if tag else "") + prompt}]}
    body.update({"seed": seed} if seed is not None else {"temperature": 0, "ignore_eos": True})
    req = urllib.request.Request(URL, json.dumps(body).encode(),
                                 {"Content-Type": "application/json", "X-Cortex-No-Slot-Cache": "1"})
    d = json.load(urllib.request.urlopen(req, timeout=timeout))
    t = d.get("timings") or {}
    return {"ptok": d["usage"]["prompt_tokens"], "ntok": d["usage"]["completion_tokens"], "pp": round(t.get("prompt_per_second", 0), 1),
            "tg": round(t.get("predicted_per_second", 0), 1),
            "acc": round(t["draft_n_accepted"] / t["draft_n"], 3) if t.get("draft_n") else None,
            "dn": t.get("draft_n") or 0, "da": t.get("draft_n_accepted") or 0,
            # thinking entries answer in reasoning_content first: the hash needs both
            "text": (d["choices"][0]["message"].get("reasoning_content") or "") + (d["choices"][0]["message"].get("content") or "")}


def long_prompt(ctx):
    """Source text of this repository, about 70% of ctx tokens (3 characters per token; the response reports the real count)."""
    want = int(ctx * 0.70 * 3)
    files = [os.path.join(ROOT, "tools", "bench.sh"), os.path.join(ROOT, "AGENTS.md"),
             os.path.join(ROOT, "openresty", "coordinator.lua"), os.path.join(ROOT, "tools", "model_cache.py")]
    buf = ""
    while len(buf) < want:
        for f in files:
            buf += "\n// ---- %s ----\n" % os.path.basename(f) + open(f, errors="replace").read()
            if len(buf) >= want:
                break
    return "Here is some source text. Describe in two sentences what it is for.\n\n" + buf[:want]


def measure(model, ctx, batch):
    res = {"prompt_batch": batch, "ok": False}
    t0 = time.time()
    since = int(t0)   # epoch: the log gate below reads only this candidate's run
    try:
        restart()
        since = int(time.time())   # not the previous engine's shutdown lines
        call(model, "Say hello.", 16)
        res["load_s"] = round(time.time() - t0, 1)
        info = sh("docker logs --since 5m %s 2>&1" % CONTAINER).stdout
        m = re.findall(r"(\d+) of (\d+) routed experts in VRAM", info)
        res["engine_info"] = {"expert_slots": m[-1][0], "experts_total": m[-1][1]} if m else {}
        res["fixed_hash"] = hashlib.md5(call(model, FIXED, 120, tag=False)["text"].encode()).hexdigest()[:12]
        res["short"] = [{k: v for k, v in call(model, SHORT, 800).items() if k != "text"} for _ in range(3)]
        prompt = long_prompt(ctx)
        res["long"] = [{k: v for k, v in call(model, prompt, 32).items() if k != "text"} for _ in range(2)]
        res["prefill_tok_s"] = st.median(r["pp"] for r in res["long"])
        res["decode_tok_s"] = st.median(r["tg"] for r in res["short"])
        res["prompt_tokens"] = res["long"][0]["ptok"]
        v = sh("nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits").stdout.strip()
        ram = sh("free -m | awk '/^Mem:/{print $3}'").stdout.strip()
        res["vram_mib"], res["ram_used_mib"] = (int(v) if v.isdigit() else None), (int(ram) if ram.isdigit() else None)
        res["ok"] = True
    except Exception as e:
        res["reason"] = repr(e)[:200]
    return gate(res, since)


def gate(res, since):
    """Fail the candidate on an out-of-memory or load failure in its own part of the engine log."""
    logs = sh("docker logs --since %d %s 2>&1" % (since, CONTAINER)).stdout
    hits = [l for l in logs.splitlines() if FAIL_PAT.search(l)]
    bad = "\n".join(hits[-3:])
    if res["ok"] and bad:
        res["ok"], res["reason"] = False, "engine log: " + bad.replace("\n", " | ")[:200]
    elif not res["ok"] and bad:
        res["reason"] = res.get("reason", "") + " | engine log: " + bad.replace("\n", " | ")[:200]
    return res


SAMPLING_KEYS = {"temp", "top-k", "top-p", "min-p", "presence-penalty", "reasoning", "reasoning-effort"}
TUNED_KEYS = {"prompt-batch", "drafter"}   # set by this script, on the head and then its siblings


def current_drafter(kv):
    return kv.get("drafter") or ("mtp" if kv.get("arch") == "qwen4exp" else "none")


def drafter_candidates(kv):
    builtin = ["mtp"] if kv.get("arch") == "qwen4exp" else []
    return ["none"] + builtin + list(router.DRAFTERS.get((kv.get("hf") or "").partition(":")[0], {}))


def fetch_drafter(kv, kind):
    """Download and verify an external drafter; raises if it cannot be had. `none` and `mtp` need nothing."""
    repo = (kv.get("hf") or "").partition(":")[0]
    if kind not in router.DRAFTERS.get(repo, {}):
        return
    drepo, files = router.DRAFTERS[repo][kind]
    have = lambda n, size: (lambda p: p and os.path.getsize(p) == size)(router.resolve_model(drepo, n)[0])
    missing = [n for n, size, _ in files if not have(n, size)]
    if missing:
        log("downloading %s: %s" % (drepo, " ".join(missing)))
        if subprocess.run([os.path.join(ROOT, "tools", "hf_fetch.sh"), drepo] + missing, cwd=ROOT).returncode:
            raise RuntimeError("download of %s failed" % drepo)
    for name, size, sha in files:
        path = router.resolve_model(drepo, name)[0]
        if not path or os.path.getsize(path) != size:
            raise RuntimeError("%s of %s is not the expected file" % (name, drepo))
        h = hashlib.sha256()
        with open(path, "rb") as f:
            for block in iter(lambda: f.read(1 << 20), b""):
                h.update(block)
        if h.hexdigest() != sha:
            raise RuntimeError("%s of %s: sha256 mismatch" % (name, drepo))


def engine_cmdline():
    r = sh("docker exec %s sh -c 'for f in /proc/[0-9]*/cmdline; do tr \"\\0\" \" \" < $f; echo; done'" % CONTAINER)
    return next((l for l in r.stdout.splitlines() if l.startswith("/opt/poly/bin/strata-poly ")), "")


def check_engine(drafter):
    """The running engine really has this candidate's flags (a drafted token count cannot tell DFlash2 from MTP)."""
    line = engine_cmdline()
    words = line.split()
    model = words[words.index("--draft-model") + 1] if "--draft-model" in words else ""
    if drafter == "none":
        ok = "--no-draft" in words and not model
    elif drafter == "mtp":
        ok = "--no-draft" not in words and not model
    else:
        kind = drafter if drafter != "dflash2" else "DFlash2"
        ok = "--no-draft" not in words and bool(model) and (kind.lower() in model.lower())
    if not ok:
        raise RuntimeError("engine is not running drafter %s: %s" % (drafter, line[-200:] or "no engine process"))


def measure_drafter(model, ctx, drafter):
    res = {"drafter": drafter, "ok": False}
    since = int(time.time())
    try:
        restart()
        since = int(time.time())   # not the previous engine's shutdown lines
        for _, p in PROMPTS:       # the same warm-up for every candidate: the expert cache settles first
            call(model, p, DRAFT_TOKENS, tag=False, seed=ROUNDS + 1)
        check_engine(drafter)
        rounds, tokens, secs, dn, da = [], 0, 0.0, 0, 0
        for seed in range(1, ROUNDS + 1):
            rt, rs = 0, 0.0
            for _, p in PROMPTS:
                r = call(model, p, DRAFT_TOKENS, tag=False, seed=seed)
                dn, da = dn + r["dn"], da + r["da"]
                if r["ntok"] >= MIN_REPLY and r["tg"]:
                    rt, rs = rt + r["ntok"], rs + r["ntok"] / r["tg"]
            if not rs:
                raise RuntimeError("every reply of a round was under %d tokens" % MIN_REPLY)
            rounds.append(round(rt / rs, 1))
            tokens, secs = tokens + rt, secs + rs
        res["prefill_tok_s"] = call(model, long_prompt(ctx), 32)["pp"]
        res.update(rounds=rounds, decode_tok_s=round(tokens / secs, 1), drafted=dn,
                   acceptance=round(da / dn, 3) if dn else None)
        if drafter != "none" and not dn:
            res["reason"] = "did not draft"
        elif drafter == "none" and dn:
            res["reason"] = "drafted although drafting is off"
        else:
            res["ok"] = True
    except Exception as e:
        res["reason"] = repr(e)[:200]
    return gate(res, since)


def compare_drafters(ini, name, ctx, kv):
    """Set `drafter` on the entry to the winner; returns (winner, speedup of the best drafter over none, candidates)."""
    if sh("docker exec %s grep -q DRAFTERS /opt/poly/router.py" % CONTAINER).returncode:
        raise SystemExit("ERROR: the running %s has no `drafter` key: docker compose --profile build build "
                         "poly-strata-build && docker compose up -d %s" % (SERVICE, SERVICE))
    cands = []
    for kind in drafter_candidates(kv):
        try:
            fetch_drafter(kv, kind)
        except Exception as e:
            cands.append({"drafter": kind, "ok": False, "reason": repr(e)[:200]})
            log("drafter %s: FAILED %s" % (kind, cands[-1]["reason"]))
            continue
        set_key(ini, name, "drafter", kind)
        r = measure_drafter(name, ctx, kind)
        cands.append(r)
        log("drafter %s: %s" % (kind, ("decode %.1f tok/s (rounds %s), prefill %.0f tok/s, accepted %s" % (
            r["decode_tok_s"], r["rounds"], r["prefill_tok_s"], r["acceptance"])) if r["ok"] else "FAILED " + r.get("reason", "")))
        if kind == "none" and not r["ok"]:
            raise SystemExit("ERROR: the run without a drafter failed, nothing to compare against; models.ini restored")
    base, best = cands[0], cands[0]
    for c in cands[1:]:
        if c["ok"] and c["decode_tok_s"] > base["decode_tok_s"] * DRAFT_GAIN and min(c["rounds"]) > max(base["rounds"]) \
                and c["decode_tok_s"] > best["decode_tok_s"]:
            best = c
    others = [c["decode_tok_s"] for c in cands[1:] if c["ok"]]
    speedup = round(max(others) / base["decode_tok_s"], 3) if others else None
    if best is not base:
        speedup = round(best["decode_tok_s"] / base["decode_tok_s"], 3)
    set_key(ini, name, "drafter", best["drafter"])
    log("drafter = %s" % best["drafter"])
    return best["drafter"], speedup, cands


def entries(ini):
    """{name: {key: value}} in file order, [*] excluded."""
    out = {}
    for m in re.finditer(r"(?m)^\[([^\]]+)\]\n(.*?)(?=\n\[|\Z)", open(ini).read(), re.S):
        if m.group(1) == "*":
            continue
        out[m.group(1)] = dict((k.strip(), v.strip()) for k, v in (l.split("=", 1) for l in m.group(2).split("\n")
                               if "=" in l and not l.lstrip().startswith(";")))
    return out


def family(ini, name):
    """(head, [siblings]) for the entry's family: same keys apart from SAMPLING_KEYS and prompt-batch."""
    sig = lambda kv: sorted((k, v) for k, v in kv.items() if k not in SAMPLING_KEYS | TUNED_KEYS)
    es = entries(ini)
    mine = sig(es[name])
    fam = [n for n, kv in es.items() if sig(kv) == mine]
    return fam[0], fam[1:]


def build_record(name, kv, ctx, cands, best, commit, gpu, date=None, draft=None, old=None):
    """A record in the llama.cpp layout (batch, speed, mtp, hardware, discover), so gen_metrics.sh reads it."""
    short, long_ = best.get("short") or [], best.get("long") or []
    acc = [x["acc"] for x in short if x.get("acc") is not None]
    pp, tg = best["prefill_tok_s"], best["decode_tok_s"]
    nt = round(st.median(x["ntok"] for x in short)) if short else 0   # the server has no ignore_eos
    mtp = {"acceptance": round(sum(acc) / len(acc), 3) if acc else None, "drafter": current_drafter(kv)}
    if draft:           # this run's comparison
        pick, speedup, dcands = draft
        mtp["acceptance"] = next(c for c in dcands if c["drafter"] == pick).get("acceptance")
        verdict = "on" if pick != "none" else "inconclusive" if speedup and speedup > DRAFT_GAIN else "off"
        mtp["ab"] = {"decision": verdict, "speedup": speedup, "candidates": dcands}
    elif old and old.get("drafter") == mtp["drafter"] and old.get("ab"):
        mtp["ab"] = old["ab"]      # a batch-only run keeps the earlier comparison
    cfg = {"temp": kv.get("temp"), "top_k": kv.get("top-k"), "top_p": kv.get("top-p"), "min_p": kv.get("min-p"),
           "threads": kv.get("threads"), "cache_type_k": kv.get("kv"), "cache_type_v": kv.get("kv"),
           "hf": kv.get("hf"), "quant": (kv.get("hf") or "").partition(":")[2] or None,
           "reasoning": kv.get("reasoning", "off"), "ctx": ctx, "batch": best["prompt_batch"]}
    warn = [c["prompt_batch"] for c in cands if c.get("ok") and c.get("fixed_hash") != cands[0].get("fixed_hash")]
    return {
        "model": name, "ctx": ctx, "batch": best["prompt_batch"],
        "bench_date": date or time.strftime("%Y-%m-%dT%H:%M:%S"), "bench_method": "strata_bench.py v1",
        "backend": "poly-strata",
        "config": {k: v for k, v in cfg.items() if v is not None},
        "bench": {"max_tokens": nt, "prefill_prompt_tokens": best.get("prompt_tokens"),
                  "build_info": "poly-strata %s" % commit[:7], "engine_args": kv.get("engine-args")},
        "speed": {"prefill_t_s": pp, "prefill_ms": round(best["prompt_tokens"] / pp * 1000, 1) if pp and best.get("prompt_tokens") else None,
                  "prefill_ms_per_tok": round(1000 / pp, 4) if pp else None,
                  "decode_t_s": tg, "decode_ms": round(nt / tg * 1000, 1) if tg else None,
                  "decode_ms_per_tok": round(1000 / tg, 4) if tg else None},
        "mtp": mtp,
        "hardware": {"gpu": gpu, "run": {k: v for k, v in (("peak_vram_mib", best.get("vram_mib")),
                                                           ("ram_used_mib", best.get("ram_used_mib"))) if v}},
        "engine_info": best.get("engine_info"),
        "discover": {"mode": "prompt-batch sweep", "pick": best["prompt_batch"],
                     "pick_rule": "highest prefill that passes the gates; climb stops at a prefill gain under 3%",
                     "best_prefill": pp, "output_hash_differs_at": warn,
                     "ladder": [{"batch": c["prompt_batch"], "status": "PASS" if c.get("ok") else "FAIL",
                                 "prefill": c.get("prefill_tok_s"), "decode": c.get("decode_tok_s"),
                                 "load_s": c.get("load_s"), "fixed_hash": c.get("fixed_hash"),
                                 "reason": c.get("reason") or c.get("gate")} for c in cands]},
    }


def inherit(ini, rec_dir, head, sibs):
    """Copy the head's prompt-batch and record to its siblings: the head's measurements, the sibling's own config."""
    hrec = json.load(open(os.path.join(rec_dir, head + ".json")))
    best = hrec["batch"]
    es = entries(ini)
    for sb in sibs:
        set_key(ini, sb, "prompt-batch", best)
        set_key(ini, sb, "drafter", hrec["mtp"]["drafter"])
        kv = es[sb]
        r = json.loads(json.dumps(hrec))
        r["model"] = sb
        r["bench_date"] = time.strftime("%Y-%m-%dT%H:%M:%S")
        r["config"].update({k: v for k, v in (("temp", kv.get("temp")), ("top_k", kv.get("top-k")),
                            ("top_p", kv.get("top-p")), ("min_p", kv.get("min-p")),
                            ("reasoning", kv.get("reasoning", "off"))) if v is not None})
        r["inherited_from"] = head
        r["note"] = ("measurements are %s's: the entries differ only in sampling/reasoning keys, so the engine runs "
                     "the same way. bench.sh --no-inherit batch %s sweeps it on its own." % (head, sb))
        json.dump(r, open(os.path.join(rec_dir, sb + ".json"), "w"), indent=1)
        log("%s: prompt-batch = %d, record copied from %s" % (sb, best, head))


def mark_ini(ini):
    mark = os.environ.get("BENCH_INI_MARK")
    if mark:       # bench.sh's exit trap restarts the router when the ini changed since its last restart
        open(mark, "w").write(hashlib.sha256(open(ini, "rb").read()).hexdigest() + "\n")


def main():
    args = [a for a in sys.argv[1:] if a not in ("--no-inherit", "--drafters", "--fetch")]
    no_inherit, drafters = "--no-inherit" in sys.argv, "--drafters" in sys.argv
    if len(args) != 3:
        sys.exit(__doc__)
    ini, rec_dir, name = args
    os.makedirs(rec_dir, exist_ok=True)
    if "--fetch" in sys.argv:
        kv = entries(ini)[name]
        fetch_drafter(kv, current_drafter(kv))
        return
    head, sibs = family(ini, name)
    if not no_inherit and head != name:
        hrec = os.path.join(rec_dir, head + ".json")
        if os.path.exists(hrec) and not drafters:
            inherit(ini, rec_dir, head, [name])
            restart(); mark_ini(ini)
            return
        log("%s is a sibling of %s (same engine arguments); sweeping %s" % (name, head, head))
        name = head
    sibs = [] if no_inherit else sibs
    text0, kv = read_entry(ini, name)
    ctx = int(kv.get("ctx-size") or 8192)
    log("%s: ctx %d; long prompt about %d tokens" % (name, ctx, int(ctx * 0.7)))
    cands, base = [], None
    draft = None
    try:
        if drafters:
            draft = compare_drafters(ini, name, ctx, kv)
            kv["drafter"] = draft[0]
        # find a starting value that loads, descending if the default does not
        first = None
        for b in [UP[0]] + DOWN:
            set_key(ini, name, "prompt-batch", b)
            r = measure(name, ctx, b)
            cands.append(r)
            log("prompt-batch %d: %s" % (b, ("prefill %.0f tok/s, decode %.1f tok/s, load %ss" % (
                r["prefill_tok_s"], r["decode_tok_s"], r["load_s"])) if r["ok"] else "FAILED " + r.get("reason", "")))
            if r["ok"]:
                first = r
                break
        if not first:
            raise SystemExit("ERROR: no prompt-batch value loaded; models.ini restored")
        best, floor = first, first["decode_tok_s"] * DECODE_FLOOR
        nxt = [u for u in UP if u > first["prompt_batch"]]
        for b in nxt:
            set_key(ini, name, "prompt-batch", b)
            r = measure(name, ctx, b)
            cands.append(r)
            if not r["ok"]:
                log("prompt-batch %d: FAILED %s; stopping" % (b, r.get("reason", "")))
                break
            gate = r["decode_tok_s"] >= floor
            log("prompt-batch %d: prefill %.0f tok/s, decode %.1f tok/s%s" % (
                b, r["prefill_tok_s"], r["decode_tok_s"], "" if gate else " (below the decode floor)"))
            r["gate"] = "ok" if gate else "decode below 95% of the first candidate"
            if not gate:
                break
            if r["prefill_tok_s"] >= best["prefill_tok_s"] * MIN_GAIN:
                best = r
            else:
                log("gain under 3%%; stopping at %d" % best["prompt_batch"])
                break
        set_key(ini, name, "prompt-batch", best["prompt_batch"])
        gpu = sh("nvidia-smi --query-gpu=name,memory.total --format=csv,noheader").stdout.strip()
        commit = (re.search(r'POLYSTRATA_COMMIT:\s*"([0-9a-f]+)"', open(os.path.join(ROOT, "compose.yml")).read()) or [None, ""])[1]
        try:
            old = json.load(open(os.path.join(rec_dir, name + ".json"))).get("mtp")
        except (OSError, ValueError):
            old = None
        rec = build_record(name, kv, ctx, cands, best, commit, gpu, draft=draft, old=old)
        json.dump(rec, open(os.path.join(rec_dir, name + ".json"), "w"), indent=1)
        inherit(ini, rec_dir, name, sibs)
        warn = rec["discover"]["output_hash_differs_at"]
        log("RESULT %s: prompt-batch = %d (prefill %.0f tok/s, decode %.1f tok/s)%s" % (
            name, best["prompt_batch"], best["prefill_tok_s"], best["decode_tok_s"],
            "; WARNING greedy output differs at %s" % warn if warn else ""))
        restart()      # serve the final values
        mark_ini(ini)
    except BaseException:
        write_ini(ini, text0)
        sh("docker compose restart %s" % SERVICE)
        raise


if __name__ == "__main__":
    main()
