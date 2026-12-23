#!/usr/bin/env python3
"""Tuning of one entry of poly-strata/models.ini (called by tools/bench.sh).

usage: strata_bench.py [--drafters] [--no-inherit] <models.ini> <models dir> <entry>
       strata_bench.py --standard <models.ini> <models dir> <entry>   (bench.sh bench: record the speeds only)
       strata_bench.py --fetch <models.ini> <models dir> <entry>      (download the entry's external drafter)

--drafters (bench.sh all) tunes every knob below, one at a time, each step keeping the earlier picks:
  drafter       none, the built-in MTP (Qwen4) and each external drafter (poly-strata/drafters.json, downloaded first),
                compared with repeat guessing off. The list is filled first from PolyStrata's own catalog (setup.py in
                the image) and, for a GGUF kind neither names, a Hugging Face search (tools/find_drafter.py).
  lookup        repeat guessing: 0 against 3, the engine's default
  window        how far ahead it guesses, when anything guesses; mtp-window for an mtp drafter
  leviathan     with a drafter at temperature > 0
  threads       the current value, the physical cores and 70% of the logical CPUs (the engine's default)
  prompt-batch  1024, 2048, 4096, 8192 (prefill; also run without --drafters, which changes nothing else)
  full context  the result must answer a prompt filling ctx-size, or prompt-batch is halved until it does
  expert-profile  the first reply after a load, with a learned expert profile against without
  optional      settings that change the model's output, measured and reported in the record, never applied:
                PolyStrata's small-card flags where it has them, and with STRATA_OPTIONAL=1 the kv formats too

Every comparison alternates: in each of ROUNDS rounds every candidate, the current setting included, gets a restart,
the same warm-up and the same prompts and seed, in rotating order; a candidate not ahead in the first round is not
run again, and the comparison ends there when none is. A candidate is taken only if the median of its
per-round ratios to the current setting is at least 1 + max(3%, twice the current setting's own spread), it was ahead
in every round, and no single prompt lost more than 5%. Speed is the geometric mean of the per-prompt decode rates of
five prompts (code, prose, agent, quoting a source text, editing one).
Gates (never relaxed): a candidate fails if a request errors or the engine log shows an out-of-memory or load failure.
The winner is written to the entry's keys and the record to <backend>/models/<entry>.json (the llama.cpp record layout,
so tools/gen_metrics.sh picks it up). `mtp.ab.decision` is `untested` when there was no drafter to try and `failed`
when every one failed. models.ini is restored if the run is interrupted.
Families: entries that differ only in sampling or reasoning keys (SAMPLING_KEYS) run the same engine with the same
memory use. The first such entry in the ini is the head; only the head is tuned, and its tuned keys and a record naming
it are copied to the siblings. Naming a sibling copies from a head that already has a record (without touching the GPU)
or tunes the head first. --no-inherit tunes the named entry itself.
The record's speed and request blocks (the columns of full-metrics.md) are not the tuning numbers: every mode ends with
the measurement bench.sh records for a llama.cpp entry, so the two compare: after a restart, a 2000-character probe
for the characters per token, a prompt of 75% of ctx-size with max_tokens 1, then bench.sh's DECODE_PROMPT to its
natural stop (max_tokens at most 4000), one request each, with the entry's own sampling. The tuning numbers stay in
`tune` and `discover`. --standard does only this, changes no key, and works on a router without the tuning keys.
About the backend: docs/reference/polystrata.md."""
import collections, hashlib, json, math, os, re, shlex, statistics as st, subprocess, sys, time, urllib.parse, urllib.request, uuid

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(ROOT, "poly-strata"))
import router   # drafters() and resolve_model, against the host's HF cache
sys.path.insert(0, os.path.join(ROOT, "tools"))
import find_drafter
import urllib.error
router.HUB = os.path.join(ROOT, ".local", "llama-cpp_data", "hub")
router.DRAFTERS_FILE = os.path.join(ROOT, "poly-strata", "drafters.json")
URL = "http://localhost:8080/v1/chat/completions"
SERVICE, CONTAINER = "poly-strata", "cortex-poly-strata-1"
UP = [1024, 2048, 4096, 8192]
DOWN = [512, 256, 128]
FAIL_PAT = re.compile(r"no VRAM|out of memory|cudaMalloc|CUDA error|terminate called|failed to load|engine exited|exited with", re.I)
# judges the learned expert profile: not one of the prompts it learns from
HELDOUT = [("heldout", "Plan a week of dinners for a family with one vegetarian, with a shopping list grouped by aisle.")]
PROMPTS = [
    ("code", "Write a Python class for an LRU cache with a time-to-live, with type hints and unit tests."),
    ("prose", "Explain to a new colleague how a web request travels from a browser to a database and back."),
    ("agent", "A service restarts every few minutes. Lay out, step by step, the shell commands you would run to find "
              "the cause, what each output would tell you, and how you would fix the three most likely causes."),
]
ROUNDS, WARM_TOKENS, REPLY_TOKENS, MIN_REPLY = 3, 400, 800, 60
MIN_GAIN, PROMPT_FLOOR, DECODE_FLOOR = 0.03, 0.95, 0.95


def log(*a):
    print("[strata-bench]", *a, flush=True)


def sh(cmd):
    return subprocess.run(cmd, shell=True, capture_output=True, text=True, cwd=ROOT)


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
    body = m.group(2)
    tail = body[len(body.rstrip("\n")):]  # the blank line before the next section
    text = text[:m.start(2)] + "\n".join(new) + tail + text[m.end(2):]
    write_ini(ini, text)


def write_ini(ini, text):
    with open(ini, "r+") as f:
        f.seek(0); f.write(text); f.truncate()


def del_key(ini, name, key):
    text = open(ini).read()
    m = re.search(r"(?m)^(\[%s\]\n)(.*?)(?=\n\[|\Z)" % re.escape(name), text, re.S)
    body = "\n".join(l for l in m.group(2).split("\n") if not re.match(r"%s\s*=" % re.escape(key), l))
    write_ini(ini, text[:m.start(2)] + body + text[m.end(2):])


def put_key(ini, name, key, value):
    """Set the entry's own key, or remove it (None) so the [*] value or the engine's default applies."""
    if value is None:
        del_key(ini, name, key)
    else:
        set_key(ini, name, key, value)


def merged(ini, name):
    """The entry's keys as the router reads them: [*] under the entry's own."""
    return router.read_ini(ini)[name]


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


def source_text(chars):
    """This repository's own source, repeated to the length asked for."""
    files = [os.path.join(ROOT, "tools", "bench.sh"), os.path.join(ROOT, "AGENTS.md"),
             os.path.join(ROOT, "openresty", "coordinator.lua"), os.path.join(ROOT, "tools", "model_cache.py")]
    buf = ""
    while len(buf) < chars:
        for f in files:
            buf += "\n// ---- %s ----\n" % os.path.basename(f) + open(f, errors="replace").read()
            if len(buf) >= chars:
                break
    return buf[:chars]


def long_prompt(chars):
    return "Here is some source text. Describe in two sentences what it is for.\n\n" + source_text(chars)


def work_prompts():
    """The decode suite: three prompts that write from nothing and two that repeat their input."""
    src = open(os.path.join(ROOT, "openresty", "coordinator.lua"), errors="replace").read()[:11000]
    return PROMPTS + [
        ("quote", "Below is a source file. Quote, verbatim, the five lines that matter most for how it switches models, "
                  "and after each quote say why in one sentence.\n\n" + src),
        ("edit", "Below is part of a source file. Repeat it in full with a short comment added above each function, "
                 "changing nothing else.\n\n" + src[:3000]),
    ]


def measure_decode(model, seed, warm=True, prompts=None):
    """{prompt name: decode tokens/s} and the drafted token counts, on an engine that is already started."""
    prompts = prompts or work_prompts()
    if warm:               # the same warm-up for every candidate: the expert cache settles first
        for _, p in prompts:
            call(model, p, WARM_TOKENS, tag=False, seed=ROUNDS + 1)
    rates, dn, da = {}, 0, 0
    for label, p in prompts:
        r = call(model, p, REPLY_TOKENS, tag=False, seed=seed)
        dn, da = dn + r["dn"], da + r["da"]
        if r["ntok"] >= MIN_REPLY and r["tg"]:
            rates[label] = r["tg"]
    if len(rates) < max(1, len(prompts) - 1):
        raise RuntimeError("too many replies were under %d tokens" % MIN_REPLY)
    return rates, dn, da


def measure_prefill(model, ctx):
    chars = int(ctx * 0.70 * 3)
    long_ = [call(model, long_prompt(chars), 32) for _ in range(2)]
    decode = call(model, work_prompts()[0][1], REPLY_TOKENS, tag=False, seed=1)
    ptok = long_[0]["ptok"]
    return {"prefill": st.median(r["pp"] for r in long_), "decode": decode["tg"]}, ptok, len(long_prompt(chars)) / ptok


# bench.sh's own benchmark requests (cmd_bench): keep the two the same, or the speeds stop comparing
FILLER = "The history of computing is long and complex. "


def decode_prompt():
    m = re.search(r'(?m)^DECODE_PROMPT="([^"]+)"$', open(os.path.join(ROOT, "tools", "bench.sh")).read())
    if not m:
        raise RuntimeError("DECODE_PROMPT not found in tools/bench.sh")
    return m.group(1)


def post(model, content, max_tokens, ignore_eos=False):
    body = {"model": model, "messages": [{"role": "user", "content": content}], "max_tokens": max_tokens}
    if ignore_eos:
        body["ignore_eos"] = True
    req = urllib.request.Request(URL, json.dumps(body).encode(),
                                 {"Content-Type": "application/json", "X-Cortex-No-Slot-Cache": "1"})
    return json.load(urllib.request.urlopen(req, timeout=3600))


def degeneracy(text):
    """Share of 8-word runs that repeat, heading lines left out, as bench.sh counts it."""
    words = " ".join(l for l in text.split("\n") if not l.lstrip().startswith("#")).split()
    if len(words) < 8:
        return 0
    runs = [" ".join(words[i:i + 8]) for i in range(len(words) - 7)]
    return round(sum(v for v in collections.Counter(runs).values() if v > 1) / len(runs), 4)


def standard(name, ctx):
    """{speed, request} as bench.sh records them for a llama.cpp entry, or {error}."""
    res = {"ok": False}
    since = int(time.time())
    try:
        restart()
        since = int(time.time())
        probe = post(name, (FILLER * 1000)[:2000], 1)["usage"]["prompt_tokens"]
        chars = int(ctx * 3 // 4 * float("%.1f" % (2000 / probe)))
        pd = post(name, (FILLER * (chars // len(FILLER) + 1))[:chars], 1, ignore_eos=True)
        limit = max(256, min(4000, ctx - 256))
        dd = post(name, decode_prompt(), limit)
        pt, t, u = pd["timings"], dd["timings"], dd["usage"]
        finish = dd["choices"][0].get("finish_reason")
        res["speed"] = {"prefill_t_s": round(pt["prompt_per_second"], 2), "prefill_ms": round(pt["prompt_ms"], 2),
                        "prefill_ms_per_tok": round(pt["prompt_per_token_ms"], 4),
                        "decode_t_s": round(t["predicted_per_second"], 2), "decode_ms": round(t["predicted_ms"], 2),
                        "decode_ms_per_tok": round(t["predicted_per_token_ms"], 4)}
        res["request"] = {"prefill_prompt_tokens": pd["usage"]["prompt_tokens"],
                          "decode_prompt_tokens": u["prompt_tokens"], "max_tokens": limit,
                          "completion_tokens": u["completion_tokens"], "total_tokens": u.get("total_tokens", 0),
                          "cache_n": t.get("cache_n", 0), "prefill_cache_n": pt.get("cache_n", 0),
                          "predicted_n": t.get("predicted_n", 0), "finish_reason": finish,
                          "truncated": finish == "length",
                          "degeneracy": degeneracy(dd["choices"][0]["message"].get("content") or "")}
        res["ok"] = True
    except Exception as e:
        res["reason"] = repr(e)[:200]
    res = gate(res, since)
    if not res["ok"]:
        return {"error": res.get("reason", "failed")}
    log("standard speeds (as bench.sh records llama.cpp): prefill %.0f tok/s, decode %.1f tok/s over %d tokens" % (
        res["speed"]["prefill_t_s"], res["speed"]["decode_t_s"], res["request"]["completion_tokens"]))
    return res


def apply_standard(rec, std):
    """Put the standard measurement in the record's comparable columns; none, rather than tuning numbers, without it."""
    keys = ["prefill_t_s", "prefill_ms", "prefill_ms_per_tok", "decode_t_s", "decode_ms", "decode_ms_per_tok"]
    rec["speed"] = std.get("speed") or dict.fromkeys(keys)
    rec.pop("speed_error", None)
    rec.pop("request", None)
    if "speed" not in std:
        rec["speed_error"] = std.get("error", "not measured")
        return
    req = rec["request"] = std["request"]
    rec["speed_method"] = "bench.sh standard"
    rec["bench"].update(max_tokens=req["max_tokens"], prefill_prompt_tokens=req["prefill_prompt_tokens"],
                        decode_prompt_tokens=req["decode_prompt_tokens"])


def record_standard(ini, rec_dir, name, sibs, ctx):
    """--standard: measure the entry as configured and put the result in its record and its siblings'."""
    std = standard(name, ctx)
    if "error" in std:
        raise SystemExit("ERROR: %s" % std["error"])
    commit = (re.search(r'POLYSTRATA_COMMIT:\s*"([0-9a-f]+)"', open(os.path.join(ROOT, "compose.yml")).read()) or [None, ""])[1]
    for entry in [name] + sibs:
        path = os.path.join(rec_dir, entry + ".json")
        try:
            rec = json.load(open(path))
        except (OSError, ValueError):
            kv = merged(ini, entry)
            rec = {"model": entry, "ctx": ctx, "batch": int(kv.get("prompt-batch") or UP[0]), "backend": "poly-strata",
                   "config": {"hf": kv.get("hf"), "reasoning": kv.get("reasoning", "off"), "ctx": ctx},
                   "bench": {"build_info": "poly-strata %s" % commit[:7]},
                   "mtp": {"drafter": current_drafter(kv)}}
            if entry != name:
                rec["inherited_from"] = name
        apply_standard(rec, std)
        rec["bench_date"] = time.strftime("%Y-%m-%dT%H:%M:%S")
        json.dump(rec, open(path, "w"), indent=1)
        log("%s: record updated" % entry)


def geomean(values):
    values = [v for v in values if v > 0]
    return math.exp(sum(map(math.log, values)) / len(values)) if values else 0.0


def gate(res, since):
    """Fail the run on an out-of-memory or load failure in its own part of the engine log."""
    logs = sh("docker logs --since %d %s 2>&1" % (since, CONTAINER)).stdout
    hits = [l for l in logs.splitlines() if FAIL_PAT.search(l)]
    if hits:
        res["ok"] = False
        res["reason"] = (res.get("reason", "") + " engine log: " + " | ".join(hits[-3:]))[:300].strip()
    return res


def engine_cmdline():
    r = sh("docker exec %s sh -c 'for f in /proc/[0-9]*/cmdline; do tr \"\\0\" \" \" < $f; echo; done'" % CONTAINER)
    return next((l for l in r.stdout.splitlines() if l.startswith("/opt/poly/bin/strata-poly ")), "")


def check_engine(kv):
    """The running engine really has this candidate's flags (a drafted token count cannot tell DFlash2 from MTP)."""
    line = engine_cmdline()
    words = line.split()
    value = lambda flag: words[words.index(flag) + 1] if flag in words else ""
    bad = []
    if kv.get("drafter"):
        extra, why = router.drafter_args(kv)
        if extra is None:
            raise RuntimeError(why)
        want = extra[1] if "--draft-model" in extra else ""
        # the host and the container mount the HF cache at different places: compare from the repo folder on
        model = value("--draft-model")
        if model.partition("/models--")[2] != want.partition("/models--")[2] or bool(model) != bool(want):
            bad.append("--draft-model")
        if ("--no-draft" in words) != (kv["drafter"] == "none"):
            bad.append("--no-draft")
    for key, flag in list(router.FLAG_KEYS.items()) + [("threads", "--threads"), ("kv", "--kv"),
                                                       ("prompt-batch", "--prompt-batch")]:
        if kv.get(key) and value(flag) != kv[key]:
            bad.append(flag)
    if ("--leviathan" in words) != (kv.get("leviathan") == "on"):
        bad.append("--leviathan")
    if ("--expert-profile" in words) != (kv.get("expert-profile") == "on"):
        bad.append("--expert-profile")
    if not line or bad:
        raise RuntimeError("engine is not running the candidate (%s): %s" % (", ".join(bad), line[-200:] or "no engine process"))


def run_once(ini, name, overrides, how, seed, before=None):
    """One candidate, one round: write its keys, restart, measure. how: 'decode', 'cold' or 'prefill'. `before` runs
    between the restart and the first request (the engine starts with that request)."""
    res = {"ok": False}
    for k, v in overrides.items():
        put_key(ini, name, k, v)
    since = int(time.time())
    try:
        t0 = time.time()
        restart()
        since = int(time.time())   # not the previous engine's shutdown lines
        if before:
            before()
        if how != "cold":
            call(name, "Say hello.", 16)
            res["load_s"] = round(time.time() - t0, 1)
        kv = merged(ini, name)
        if how == "prefill":
            res["scores"], res["prompt_tokens"], res["chars_per_token"] = measure_prefill(name, int(kv.get("ctx-size") or 8192))
            check_engine(kv)
        else:
            cold = how == "cold"
            res["scores"], res["drafted"], res["accepted"] = measure_decode(
                name, seed, warm=not cold, prompts=HELDOUT if cold else None)
            check_engine(kv)
        v = sh("nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits").stdout.strip()
        ram = sh("free -m | awk '/^Mem:/{print $3}'").stdout.strip()
        res["vram_mib"], res["ram_used_mib"] = (int(v) if v.isdigit() else None), (int(ram) if ram.isdigit() else None)
        res["ok"] = True
    except Exception as e:
        res["reason"] = repr(e)[:200]
    return gate(res, since)


def score(how, run):
    return run["scores"]["prefill"] if how == "prefill" else geomean(run["scores"].values())


def compare(ini, name, knob, base, cands, how="decode", need_draft=(), before=None):
    """Alternating rounds of `base` and each of `cands` ({label: {key: value}}), all with the same keys. Returns
    (the label taken or None, a report). The entry is left holding the winner's keys."""
    order = [None] + list(cands)
    keys = {None: base, **cands}
    runs = {c: [] for c in order}
    dropped = {}
    for rnd in range(ROUNDS):
        for i in range(len(order)):
            c = order[(i + rnd) % len(order)]
            if c in dropped:
                continue
            r = run_once(ini, name, keys[c], how, rnd + 1, before)
            if c is None and not r["ok"]:
                log("%s: the current setting failed (%s); trying once more" % (knob, r.get("reason")))
                r = run_once(ini, name, keys[c], how, rnd + 1, before)
            if r["ok"] and c in need_draft and not r.get("drafted"):
                r["ok"], r["reason"] = False, "did not draft"
            runs[c].append(r)
            if not r["ok"]:
                if c is None:
                    raise SystemExit("ERROR: the current setting failed during the %s comparison (%s); models.ini "
                                     "restored" % (knob, r.get("reason")))
                dropped[c] = r.get("reason", "failed")
                log("%s %s: FAILED %s" % (knob, c, dropped[c]))
            else:
                log("%s %s round %d: %.1f" % (knob, c or "current", rnd + 1, score(how, r)))
        if rnd == 0:       # a taken candidate is ahead in every round, so one that is not is never run again
            for c in cands:
                if c not in dropped and score(how, runs[c][0]) <= score(how, runs[None][0]):
                    dropped[c] = "not ahead in the first round"
            if all(c in dropped for c in cands):
                break
    base_scores = [score(how, r) for r in runs[None]]
    noise = (max(base_scores) - min(base_scores)) / st.median(base_scores)
    need = 1 + max(MIN_GAIN, 2 * noise)
    report = {"rounds": len(base_scores), "noise": round(noise, 3) if len(base_scores) > 1 else None, "needed_ratio": round(need, 3),
              "current": {"score": round(st.median(base_scores), 1), "scores": [round(s, 1) for s in base_scores]},
              "candidates": {}}
    best, best_ratio = None, 0.0
    for c in cands:
        ok = [r for r in runs[c] if r["ok"]]
        entry = {"keys": cands[c]}
        report["candidates"][c] = entry
        if ok:
            ratios = [score(how, r) / b for r, b in zip(runs[c], base_scores) if r["ok"]]
            per = {p: round(st.median(r["scores"][p] / b["scores"][p] for r, b in zip(runs[c], runs[None])
                                      if r["ok"] and p in r["scores"] and b["scores"].get(p)), 3)
                   for p in ok[0]["scores"] if any(p in b["scores"] for b in runs[None])}
            entry.update(score=round(st.median(score(how, r) for r in ok), 1), ratio=round(st.median(ratios), 3),
                         ratios=[round(x, 3) for x in ratios], per_prompt=per)
        if c in dropped:
            entry["dropped"] = dropped[c]
            continue
        floor = DECODE_FLOOR if how == "prefill" else PROMPT_FLOOR
        worst = per.get("decode", 1.0) if how == "prefill" else min(per.values(), default=1.0)
        entry["taken"] = False
        if entry["ratio"] >= need and min(ratios) > 1 and worst >= floor and entry["ratio"] > best_ratio:
            best, best_ratio = c, entry["ratio"]
    if best:
        report["candidates"][best]["taken"] = True
    for k, v in keys[best].items():
        put_key(ini, name, k, v)
    report["picked"] = best or "current"
    log("%s: %s (spread of the current setting %.1f%%, needed x%.3f)" % (
        knob, "take %s (x%.3f)" % (best, best_ratio) if best else "keep the current setting", noise * 100, need))
    report["runs"] = {c or "current": runs[c] for c in order}
    return best, report


SAMPLING_KEYS = {"temp", "top-k", "top-p", "min-p", "presence-penalty", "reasoning", "reasoning-effort"}
# set by this script, on the head and then its siblings
TUNED_KEYS = {"prompt-batch", "drafter", "lookup", "window", "mtp-window", "leviathan", "threads", "expert-profile"}


def current_drafter(kv):
    return kv.get("drafter") or ("mtp" if kv.get("arch") == "qwen4exp" else "none")


# Run inside the image: the drafters PolyStrata's catalog names for the entry's repo and quant, with setup.py's own
# choice of repository and checksums. The catalog is several tables (Qwen4 has its own, with DFlash2 fields of its own).
CATALOG = r"""
import json, re, sys
sys.path.insert(0, "/opt/poly/terminal"); sys.dont_write_bytecode = True
import setup
repo, _, quant = sys.argv[1].partition(":")
out = []
families = [f for n, t in vars(setup).items() if n.endswith("FAMILIES") and isinstance(t, dict)
            for f in t.values() if isinstance(f, dict)]
for fam in families:
    for size, d in (fam.get("models") or {}).items():
        m = {**fam, **d}
        base, name = m.get("hf"), m.get("file")
        if not (base and name) or ("/" + repo + "/") not in base:
            continue
        name = name.replace("{q}", size).replace("{i}", "1").lower()
        if quant and not re.search(r"[-.]%s(-0*1-of-\d+)?\.gguf$" % re.escape(quant.lower()), name):
            continue
        sha = {**fam.get("sha256", {}), **d.get("sha256", {})}
        if m.get("small_card_args"):
            out.append({"extra": m["small_card_args"]})
        if m.get("tail_skip"):
            out.append({"extra": ["--tail-skip", str(m["tail_skip"])]})
        draft = d.get("draft_model")
        if draft and draft.split("/")[-1] in sha:
            src = d.get("draft_hf") or (d["hf"] if "hf" in d else fam.get("draft_hf", fam["hf"]))
            out.append({"url": src, "files": [[draft, *sha[draft.split("/")[-1]]]]})
        if m.get("dflash2_hf") and m.get("dflash2_files"):
            files = sorted(m["dflash2_files"].items(), key=lambda x: not x[0].endswith(".safetensors"))
            out.append({"url": m["dflash2_hf"], "kind": "dflash2", "files": [[n, *v] for n, v in files]})
print(json.dumps(out))
"""


def drafter_kind(name):
    base = os.path.basename(name).lower()
    return next((k for k in ("dflash2", "dspark", "mtp") if k in base), None)


def catalog(hf):
    r = subprocess.run(["docker", "exec", "-i", CONTAINER, "/opt/poly/venv/bin/python", "-I", "-", hf],
                       input=CATALOG, capture_output=True, text=True)
    if r.returncode:
        raise RuntimeError("PolyStrata catalog not readable: " + r.stderr.strip()[-200:])
    return json.loads(r.stdout.strip().splitlines()[-1])


def catalog_drafters(hf):
    out = {}
    for c in catalog(hf):
        if "url" not in c:
            continue
        m = re.search(r"huggingface\.co/([^/]+/[^/]+)/", c["url"])
        kind = c.get("kind") or drafter_kind(c["files"][0][0])
        if m and kind:
            out[kind] = {"repo": m.group(1), "files": c["files"], "source": "PolyStrata catalog"}
    return out


def hf_file_info(repo, name):
    """(bytes, sha256) of a repo's file at the commit hf_fetch.sh would download it from, or None."""
    try:
        rev = open(os.path.join(router.HUB, "models--" + repo.replace("/", "--"), "refs", "main")).read().strip()
    except OSError:
        rev = "main"
    url = "%s/%s/tree/%s/%s" % (find_drafter.API, repo, rev, urllib.parse.quote(os.path.dirname(name)))
    for f in find_drafter.get(url.rstrip("/")):
        if f["path"] == name and f.get("lfs"):
            return f["size"], f["lfs"]["oid"]
    return None


def search_drafters(repo, kinds):
    """GGUF drafters on Hugging Face, the repo's own first, then its base models' (find_drafter.py). The engine may
    not load what it finds: the comparison decides."""
    out = {}
    for kind in kinds:
        own = [(repo, f) for f in find_drafter.shipped(repo, kind, nested=True)]
        own.sort(key=lambda x: "q8_0" not in x[1].lower())
        for drepo, name in own or find_drafter.find(repo, kind, nested=True)[:3]:
            info = hf_file_info(drepo, name)
            if info:
                out[kind] = {"repo": drepo, "files": [[name, info[0], info[1]]], "source": "Hugging Face search"}
                break
    return out


def write_drafters(data):
    with open(router.DRAFTERS_FILE, "r+") as f:      # in place: a single-file mount
        f.seek(0); f.write(json.dumps(data, indent=1) + "\n"); f.truncate()


def discover_drafters(kv):
    """Fill drafters.json for the entry's repo; returns notes on what was looked at. A listed drafter is kept."""
    hf = kv.get("hf") or ""
    repo, notes, found = hf.partition(":")[0], [], {}
    try:
        found = catalog_drafters(hf)
        notes.append("PolyStrata catalog: %s" % (", ".join(found) or "nothing"))
    except (RuntimeError, ValueError, IndexError) as e:
        notes.append(str(e))
    data = router.drafters()
    # search for each GGUF kind that neither names; Qwen4's MTP is built into the model
    missing = [k for k in ("mtp", "dspark") if k not in found and k not in data.get(repo, {})
               and not (k == "mtp" and kv.get("arch") == "qwen4exp")]
    if missing:
        try:
            hits = search_drafters(repo, missing)
            notes.append("Hugging Face search for %s: %s" % (", ".join(missing), ", ".join(hits) or "nothing"))
            found = {**found, **hits}
        except (OSError, ValueError) as e:
            notes.append("Hugging Face search failed: %s" % e)
    new = {k: v for k, v in found.items() if k not in data.get(repo, {})}
    if new:
        data.setdefault(repo, {}).update(new)
        write_drafters(data)
    for n in notes:
        log("drafters for %s: %s" % (repo, n))
    return notes


def drafter_candidates(kv):
    builtin = ["mtp"] if kv.get("arch") == "qwen4exp" else []
    listed = router.drafters().get((kv.get("hf") or "").partition(":")[0], {})
    return ["none"] + builtin + [k for k in listed if k not in builtin]


def fetch_drafter(kv, kind):
    """Download and verify an external drafter; raises if it cannot be had. `none` and `mtp` need nothing."""
    repo = (kv.get("hf") or "").partition(":")[0]
    ext = router.drafters().get(repo, {}).get(kind)
    if ext is None:
        return
    drepo, files = ext["repo"], ext["files"]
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


def physical_cores():
    ids, phys = set(), None
    try:
        for line in open("/proc/cpuinfo"):
            if line.startswith("physical id"):
                phys = line.split(":")[1].strip()
            elif line.startswith("core id"):
                ids.add((phys, line.split(":")[1].strip()))
    except OSError:
        pass
    return len(ids) or (os.cpu_count() or 2) // 2


def engine_flag(kv, flag, default):
    """The value the engine gets for a flag: the entry's key, else engine-args, else the engine's default."""
    key = flag.lstrip("-")
    if kv.get(key):
        return kv[key]
    words = shlex.split(kv.get("engine-args", ""))
    return words[words.index(flag) + 1] if flag in words else default


def check_router():
    """The running container must be this checkout's router: an older one rejects the tuning keys."""
    here = hashlib.sha256(open(os.path.join(ROOT, "poly-strata", "router.py"), "rb").read()).hexdigest()
    there = sh("docker exec %s sh -c 'test -f /drafters.json && test -d /var/lib/poly-strata/profiles; "
               "test $? = 0 && sha256sum /opt/poly/router.py'" % CONTAINER)
    if there.returncode or there.stdout.split()[:1] != [here]:
        raise SystemExit("ERROR: the running %s is not this checkout's: docker compose --profile build build "
                         "poly-strata-build && docker compose up -d %s" % (SERVICE, SERVICE))


def tune_drafter(ini, name, kv):
    """Set `drafter`; returns the record's mtp.ab and the pick. Repeat guessing is off, so only the drafter drafts."""
    notes = discover_drafters(kv)
    cands, failed = {}, {}
    for kind in drafter_candidates(kv):
        if kind == "none":
            continue
        try:
            fetch_drafter(kv, kind)
            cands[kind] = {"drafter": kind, "lookup": "0"}
        except Exception as e:
            failed[kind] = repr(e)[:200]
            log("drafter %s: FAILED %s" % (kind, failed[kind]))
    base = {"drafter": "none", "lookup": "0"}
    if not cands:
        for k, v in base.items():
            put_key(ini, name, k, v)
        report = {"picked": "current", "candidates": {}, "runs": {"current": []}}
        best = None
    else:
        best, report = compare(ini, name, "drafter", base, cands, need_draft=tuple(cands))
    pick = best or "none"
    ratios = [c["ratio"] for c in report["candidates"].values() if "ratio" in c]
    rows = []
    for kind in ["none"] + list(cands) + list(failed):
        runs = [r for r in report["runs"].get("current" if kind == "none" else kind, []) if r["ok"]]
        dn = sum(r.get("drafted", 0) for r in runs)
        rows.append({"drafter": kind, "ok": bool(runs) or (kind == "none" and not cands),
                     "rounds": [round(geomean(r["scores"].values()), 1) for r in runs],
                     "decode_tok_s": round(st.median(geomean(r["scores"].values()) for r in runs), 1) if runs else None,
                     "acceptance": round(sum(r.get("accepted", 0) for r in runs) / dn, 3) if dn else None,
                     "reason": failed.get(kind) or report["candidates"].get(kind, {}).get("dropped")})
    ran = any(r["drafter"] != "none" and r["ok"] for r in rows)
    speedup = max(ratios) if ratios else None
    if best:
        speedup = report["candidates"][best]["ratio"]
    verdict = "on" if best else "untested" if not cands and not failed else "failed" if not ran else \
        "inconclusive" if speedup > 1 + MIN_GAIN else "off"
    return pick, {"decision": verdict, "speedup": speedup, "candidates": rows, "search": notes}, report


def tune_values(ini, name, key, current, values, reports, extra=None):
    """Compare other values of one key against the current one, which stays unless beaten."""
    base = dict(extra or {}, **{key: current})
    cands = {"%s=%s" % (key, v): dict(extra or {}, **{key: v}) for v in values if v != current}
    best, report = compare(ini, name, key, base, cands)
    report.pop("runs")
    reports[key] = report
    return cands[best][key] if best else current


def tune_speed(ini, name, drafter, reports):
    """lookup, window, mtp-window, leviathan and threads, one at a time, each keeping the earlier picks."""
    kv = merged(ini, name)
    lookup = tune_values(ini, name, "lookup", engine_flag(kv, "--lookup", "3"), ["0", "3"], reports)
    put_key(ini, name, "lookup", lookup)
    if drafter != "none" or lookup != "0":
        window = engine_flag(kv, "--window", "8")           # the engine's default
        window = tune_values(ini, name, "window", window, ["4", "8", "16"], reports)
        put_key(ini, name, "window", window)
    if drafter == "mtp":
        default = "8" if kv.get("arch") == "qwen4exp" else "4"      # the engine's defaults
        most = int(engine_flag(merged(ini, name), "--window", "8"))   # its range is 1..window
        current = str(min(int(engine_flag(kv, "--mtp-window", default)), most))
        values = [v for v in ("2", "4", "8") if int(v) <= most]
        mtp = tune_values(ini, name, "mtp-window", current, values, reports)
        put_key(ini, name, "mtp-window", mtp)
    if drafter != "none" and float(kv.get("temp") or 0) > 0:
        put_key(ini, name, "leviathan", tune_values(ini, name, "leviathan", "off", ["on"], reports))
    cpus = os.cpu_count() or 2
    threads = kv.get("threads") or str(int(cpus * 0.7))
    values = [str(physical_cores()), str(int(cpus * 0.7))]
    put_key(ini, name, "threads", tune_values(ini, name, "threads", threads, list(dict.fromkeys(values)), reports))


def tune_batch(ini, name, reports):
    """prompt-batch by prefill. Starts from the first value that loads, so a current one that fails is replaced."""
    kv = merged(ini, name)
    current = int(kv.get("prompt-batch") or UP[0])
    first, ladder = None, []
    for b in dict.fromkeys([current, UP[0]] + DOWN):
        r = run_once(ini, name, {"prompt-batch": str(b)}, "prefill", 1)
        ladder.append(dict(r, prompt_batch=b))
        if r["ok"]:
            first = b
            break
        log("prompt-batch %d: FAILED %s" % (b, r.get("reason", "")))
    if first is None:
        raise SystemExit("ERROR: no prompt-batch value loaded; models.ini restored")
    cands = {str(b): {"prompt-batch": str(b)} for b in UP if b != first}
    best, report = compare(ini, name, "prompt-batch", {"prompt-batch": str(first)}, cands, how="prefill")
    runs = report.pop("runs")
    reports["prompt-batch"] = report
    pick = int(best or first)
    good = [r for r in runs[best or "current"] if r["ok"]]
    ladder = []
    for c in ["current"] + list(cands):
        ok = [r for r in runs[c] if r["ok"]]
        ladder.append({"batch": first if c == "current" else int(c), "status": "PASS" if ok else "FAIL",
                       "prefill": round(st.median(r["scores"]["prefill"] for r in ok), 1) if ok else None,
                       "decode": round(st.median(r["scores"]["decode"] for r in ok), 1) if ok else None,
                       "load_s": ok[0].get("load_s") if ok else None,
                       "reason": report["candidates"].get(c, {}).get("dropped")})
    return pick, good, sorted(ladder, key=lambda x: x["batch"])


def full_context(ini, name, chars_per_token):
    """The tuned entry answers a prompt that fills ctx-size and then writes; returns the measurement."""
    kv = merged(ini, name)
    ctx = int(kv.get("ctx-size") or 8192)
    reply = min(REPLY_TOKENS, ctx // 8)
    target = ctx - reply - 384
    chars = int(target * chars_per_token)
    ask = ("Go through the source text below section by section and explain in detail what each part does. "
           "Write at length.\n\n")
    since = int(time.time())
    res = {"ok": False, "ctx": ctx, "prompt_batch": int(kv.get("prompt-batch") or UP[0])}
    try:
        restart()
        since = int(time.time())
        seed = 1
        for _ in range(8):
            try:
                r = call(name, ask + source_text(chars), reply, seed=seed)
            except urllib.error.HTTPError as e:
                if e.code != 400:          # 400: the server refuses a prompt that does not fit the context
                    raise
                chars = int(chars * 0.95)
                continue
            if r["ptok"] < target * 0.96:
                chars = int(chars * target / r["ptok"])
                continue
            short = r["ntok"] < min(200, reply // 2)
            if short and seed == 1:        # the decode rate needs a real reply: once more
                seed = 2
                continue
            res.update(ok=True, prompt_tokens=r["ptok"], reply_tokens=r["ntok"], prefill=r["pp"], decode=r["tg"],
                       fill=round((r["ptok"] + r["ntok"]) / ctx, 3), short_reply=short)
            break
        else:
            res["reason"] = "no prompt length near the context was accepted"
    except Exception as e:
        res["reason"] = repr(e)[:200]
    return gate(res, since)


def validate(ini, name, chars_per_token, reports):
    """Full-context gate. If it fails: smaller prompt-batch; then, at the chosen prompt-batch again, no drafter and no
    repeat guessing, and smaller batches once more. Returns the keys it had to change."""
    chosen = merged(ini, name).get("prompt-batch") or str(UP[0])
    smaller = [str(b) for b in [2048, 1024] + DOWN if b < int(chosen)]
    bare = {"drafter": "none", "lookup": "0"}
    steps = [{}] + [{"prompt-batch": b} for b in smaller]
    if merged(ini, name).get("drafter", "none") != "none" or merged(ini, name).get("lookup", "0") != "0":
        steps += [dict(bare, **{"prompt-batch": b}) for b in [chosen] + smaller]
    start, tries = merged(ini, name), []
    for change in steps:
        for k, v in change.items():
            put_key(ini, name, k, v)
        r = full_context(ini, name, chars_per_token)
        tries.append(dict(r, changed=change))
        if r["ok"]:
            log("full context: %d prompt tokens (%.0f%% of ctx), then %.1f tok/s" % (
                r["prompt_tokens"], r["fill"] * 100, r["decode"]))
            reports["full-context"] = tries
            return {k: v for k, v in change.items() if v != start.get(k)}
        log("full context FAILED: %s" % r.get("reason"))
    raise SystemExit("ERROR: no setting answered a full context; models.ini restored")


def tune_profile(ini, name, reports):
    """A learned expert profile, judged on the first reply after a load, where it can matter."""
    put_key(ini, name, "expert-profile", "on")
    primed = run_once(ini, name, {}, "decode", 1)      # one working session for the engine to learn from
    if not primed["ok"]:
        put_key(ini, name, "expert-profile", None)
        reports["expert-profile"] = {"picked": "current", "failed": primed.get("reason")}
        return
    profiles = "docker exec %s sh -c 'cd /var/lib/poly-strata/profiles && for f in *.prof%s; do [ -f \"$f\" ] && cp \"$f\" \"%s\"; done'"
    sh(profiles % (CONTAINER, "", "$f.primed"))
    # every round starts from what the one session learned, not from what the judging itself added
    best, report = compare(ini, name, "expert-profile", {"expert-profile": None}, {"on": {"expert-profile": "on"}},
                           how="cold", before=lambda: sh(profiles % (CONTAINER, ".primed", "${f%.primed}")))
    report.pop("runs")
    reports["expert-profile"] = report


def output_changing(kv):
    """Settings that change the model's output: {label: keys}. The flags PolyStrata's setup uses for the family on a
    card that cannot hold every expert, and with STRATA_OPTIONAL=1 the kv formats the engine's help lists for it."""
    hf, arch = (kv.get("hf") or "").lower(), kv.get("arch") or ""
    formats = ["nvfp4", "q4_0"] if arch == "qwen4exp" else ["int8", "int8k"] if "gemma-4" in hf else \
        ["fp8"] if "inkling" in hf else []
    if os.environ.get("STRATA_OPTIONAL") != "1":
        formats = []
    out = {"kv=%s" % f: {"kv": f} for f in formats if f != kv.get("kv")}
    try:
        extras = [c["extra"] for c in catalog(kv.get("hf") or "") if "extra" in c]
    except (RuntimeError, ValueError, IndexError):
        extras = []
    for extra in extras:
        words = shlex.split(kv.get("engine-args", ""))
        for flag in (w for w in extra if w.startswith("--")):
            words = router.without_flag(words, flag, flag != "--loop-bf16")
        out[" ".join(extra)] = {"engine-args": " ".join(words + extra)}
    return out


def measure_optional(ini, name, reports):
    """Report-only: each is compared with the tuned entry and then taken out again."""
    text = open(ini).read()
    kv = merged(ini, name)
    own = entries(ini)[name]
    cands = output_changing(kv)
    if not cands:
        return
    out = {}
    for label, keys in cands.items():
        _, report = compare(ini, name, "optional " + label, {k: own.get(k) for k in keys}, {label: keys})
        report.pop("runs")
        out[label] = report["candidates"][label]
        out[label]["noise"] = report["noise"]
        write_ini(ini, text)
    reports["optional"] = out
    for label, r in out.items():
        log("NOT applied, changes the output: %s %s" % (label, "x%.3f" % r["ratio"] if "ratio" in r else r.get("dropped")))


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


def build_record(name, kv, ctx, pick, good, ladder, full, commit, gpu, reports, ab=None, old=None, date=None):
    """A record in the llama.cpp layout (batch, speed, mtp, hardware, discover), so gen_metrics.sh reads it. `good` are
    the winning prompt-batch's runs; `old` is the entry's earlier record (a batch-only run keeps its comparisons)."""
    old = old or {}
    pp = round(st.median(r["scores"]["prefill"] for r in good), 1)
    tg = round(st.median(r["scores"]["decode"] for r in good), 1)
    ptok = good[0].get("prompt_tokens")
    drafter = current_drafter(kv)
    mtp = {"acceptance": None, "drafter": drafter}
    if ab:
        mtp["ab"] = ab
        mtp["acceptance"] = next((c.get("acceptance") for c in ab["candidates"] if c["drafter"] == drafter), None)
    elif (old.get("mtp") or {}).get("drafter") == drafter and old["mtp"].get("ab"):
        mtp = old["mtp"]
    cfg = {"temp": kv.get("temp"), "top_k": kv.get("top-k"), "top_p": kv.get("top-p"), "min_p": kv.get("min-p"),
           "threads": kv.get("threads"), "cache_type_k": kv.get("kv"), "cache_type_v": kv.get("kv"),
           "hf": kv.get("hf"), "quant": (kv.get("hf") or "").partition(":")[2] or None,
           "reasoning": kv.get("reasoning", "off"), "ctx": ctx, "batch": pick,
           "lookup": engine_flag(kv, "--lookup", "3"), "window": kv.get("window"), "mtp_window": kv.get("mtp-window"),
           "leviathan": kv.get("leviathan"), "expert_profile": kv.get("expert-profile")}
    return {
        "model": name, "ctx": ctx, "batch": pick,
        "bench_date": date or time.strftime("%Y-%m-%dT%H:%M:%S"), "bench_method": "strata_bench.py v2",
        "backend": "poly-strata",
        "config": {k: v for k, v in cfg.items() if v is not None},
        "bench": {"max_tokens": REPLY_TOKENS, "prefill_prompt_tokens": ptok,
                  "build_info": "poly-strata %s" % commit[:7], "engine_args": kv.get("engine-args")},
        "speed": {"prefill_t_s": pp, "prefill_ms": round(ptok / pp * 1000, 1) if pp and ptok else None,
                  "prefill_ms_per_tok": round(1000 / pp, 4) if pp else None,
                  "decode_t_s": tg, "decode_ms": round(REPLY_TOKENS / tg * 1000, 1) if tg else None,
                  "decode_ms_per_tok": round(1000 / tg, 4) if tg else None},
        "mtp": mtp,
        "hardware": {"gpu": gpu, "run": {k: v for k, v in (("peak_vram_mib", good[0].get("vram_mib")),
                                                           ("ram_used_mib", good[0].get("ram_used_mib"))) if v}},
        "tune": reports if ab else dict(old.get("tune") or {}, **reports),
        "discover": {"mode": "alternating rounds", "pick": pick,
                     "pick_rule": "a change must beat the current value by more than 3% and twice its spread",
                     "best_prefill": pp, "full_context": full, "ladder": ladder},
    }


def inherit(ini, rec_dir, head, sibs):
    """Copy the head's prompt-batch and record to its siblings: the head's measurements, the sibling's own config."""
    hrec = json.load(open(os.path.join(rec_dir, head + ".json")))
    best = hrec["batch"]
    es = entries(ini)
    for sb in sibs:
        for key in sorted(TUNED_KEYS):      # the head's tuned keys, and none it does not have
            put_key(ini, sb, key, es[head].get(key))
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
    args = [a for a in sys.argv[1:] if a not in ("--no-inherit", "--drafters", "--fetch", "--standard")]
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
    if "--standard" in sys.argv:
        if not no_inherit:
            name = head
        record_standard(ini, rec_dir, name, [] if no_inherit else sibs, int(merged(ini, name).get("ctx-size") or 8192))
        return
    if not no_inherit and head != name:
        hrec = os.path.join(rec_dir, head + ".json")
        if os.path.exists(hrec) and not drafters:
            inherit(ini, rec_dir, head, [name])
            restart(); mark_ini(ini)
            return
        log("%s is a sibling of %s (same engine arguments); tuning %s" % (name, head, head))
        name = head
    sibs = [] if no_inherit else sibs
    text0 = open(ini).read()
    kv = merged(ini, name)
    ctx = int(kv.get("ctx-size") or 8192)
    log("%s: ctx %d, %s" % (name, ctx, "every knob (hours, not minutes)" if drafters else "prompt-batch only"))
    reports, ab = {}, None
    try:
        if drafters:
            check_router()
            put_key(ini, name, "expert-profile", None)     # it learns while it runs: off until it is judged
            pick, ab, report = tune_drafter(ini, name, kv)
            report.pop("runs", None)
            reports["drafter"] = report
            put_key(ini, name, "drafter", pick)
            tune_speed(ini, name, pick, reports)
        pick_batch, good, ladder = tune_batch(ini, name, reports)
        changed = validate(ini, name, good[0]["chars_per_token"], reports)
        if changed:      # the speeds and verdicts must be the served settings', not the ones that failed
            again = run_once(ini, name, {}, "prefill", 1)
            if not again["ok"]:
                raise SystemExit("ERROR: the settings that passed the full context failed a second run; models.ini restored")
            good, pick_batch = [again], int(merged(ini, name).get("prompt-batch") or UP[0])
            if ab and "drafter" in changed:
                ab = dict(ab, decision="removed", reason="it did not fit a full context")
        gpu = sh("nvidia-smi --query-gpu=name,memory.total --format=csv,noheader").stdout.strip()
        commit = (re.search(r'POLYSTRATA_COMMIT:\s*"([0-9a-f]+)"', open(os.path.join(ROOT, "compose.yml")).read()) or [None, ""])[1]
        try:
            old = json.load(open(os.path.join(rec_dir, name + ".json")))
        except (OSError, ValueError):
            old = None

        std = {}

        def save():
            kv = merged(ini, name)
            rec = build_record(name, kv, ctx, pick_batch, good, ladder, reports["full-context"][-1], commit, gpu,
                               reports, ab=ab, old=old)
            apply_standard(rec, std)
            json.dump(rec, open(os.path.join(rec_dir, name + ".json"), "w"), indent=1)
            inherit(ini, rec_dir, name, sibs)
            return kv, rec

        kv, rec = save()
    except BaseException:
        write_ini(ini, text0)
        sh("docker compose restart %s" % SERVICE)
        raise
    # the tuned result is saved: a failure from here on keeps it
    if drafters:
        for stage in (tune_profile, measure_optional):
            keep = open(ini).read()
            try:
                stage(ini, name, reports)
                kv, rec = save()
            except (Exception, SystemExit) as e:
                write_ini(ini, keep)
                log("%s FAILED, the tuned result is kept: %s" % (stage.__name__, e))
                reports[stage.__name__] = {"failed": str(e)[:200]}
                kv, rec = save()
            except BaseException:
                write_ini(ini, keep)
                sh("docker compose restart %s" % SERVICE)
                raise
    std.update(standard(name, ctx))     # the final settings, measured the way llama.cpp entries are
    kv, rec = save()
    log("RESULT %s: %s; %s" % (
        name, ", ".join("%s=%s" % (k, kv[k]) for k in sorted(TUNED_KEYS) if k in kv),
        "prefill %.0f tok/s, decode %.1f tok/s" % (rec["speed"]["prefill_t_s"], rec["speed"]["decode_t_s"])
        if "speed" in std else "standard speeds NOT measured (%s); run: bench.sh bench %s" % (std.get("error"), name)))
    restart()      # serve the final values
    mark_ini(ini)


if __name__ == "__main__":
    main()
