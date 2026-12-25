#!/usr/bin/env python3
"""model-cache: keep an NVMe copy of the GGUF files cortex loads most.

Runs as the `model-cache` service (compose.yml). Every POLL seconds it asks
both llama.cpp routers which presets are loaded; a preset that turned
`loaded` since the last poll is one load of the files its `--hf-repo` names.
A file set (the model's GGUF, plus its MTP drafter, for a preset that
loads one its mmproj, and any GGUF the preset names with --shard, --ple or
--ple-gguf) loaded LOADS times within DAYS days is copied to DIR
and served from there by repointing its HF snapshot link:

    snapshots/<rev>/<name>.gguf -> DIR/<sha256>        (promoted)
    snapshots/<rev>/<name>.gguf -> ../../blobs/<sha256> (as downloaded)

A newer `hf` client keeps the content in a store shared by all repos, and
blobs/<id> is itself a link to hub/blobs/<xx>/<sha256>; an evicted file's
snapshot link points at blobs/<id> again.

The blob on the SSD is never touched, so the SSD keeps a complete copy and
evicting is only repointing the link and deleting the NVMe file. The router
starts a new llama-server per load, which resolves the link then, so nothing
restarts; a loaded model keeps the file it opened. Copies stay under GB
gigabytes. To make room, the copy with the lowest *use score* goes first:
each load counts 0.5 ** (its age / HALF_LIFE), so what counts is recent,
frequent use (yesterday's loads count half, last week's almost nothing). A
model is only copied if it can make room from copies scoring below its own;
a one-off load (a smoke test, an A/B pass) cannot push out a model in daily
use, and a model you stopped using fades out within days, however many loads
it once had. DIR is mounted at the same path in every router, so the
absolute link resolves there too.

CORTEX_NVME_CACHE=off points every link back at its blob, deletes the
copies and the state, and exits 0 (restart: on-failure keeps it stopped).
"""
import hashlib
import json
import os
import re
import shutil
import sys
import time
import urllib.request

ENABLED = os.environ.get("CORTEX_NVME_CACHE", "on").strip().lower() not in ("off", "0", "false", "no")
CAP = int(float(os.environ.get("CORTEX_NVME_CACHE_GB", "64")) * 1e9)
LOADS = int(os.environ.get("CORTEX_NVME_CACHE_LOADS", "3"))
WINDOW = float(os.environ.get("CORTEX_NVME_CACHE_DAYS", "7")) * 86400
# Half-life of a load's weight in the eviction score, hours. 24 = yesterday's
# loads count half. A choice, not a measurement (2026-11-26).
HALF_LIFE = float(os.environ.get("CORTEX_NVME_CACHE_HALF_LIFE_H", "24")) * 3600
DIR = os.environ.get("CORTEX_NVME_CACHE_DIR", "/opt/cortex-models").rstrip("/")
HUB = os.environ.get("HF_HUB", "/root/.cache/huggingface/hub")
ROUTERS = [u for u in os.environ.get(
    "CORTEX_ROUTERS",
    "http://llama-cpp:8080,http://prism-llama-cpp:8080,http://raon-llama-cpp:8080,"
    "http://inkling-llama-cpp:8080,http://poly-strata:8080").split(",") if u]
POLL = 5
RECONCILE_EVERY = 3600
KEEP_FREE = 50e9           # never let a copy leave less than this free on DIR's filesystem
STATE = os.path.join(DIR, "state.json")
SHA_RE = re.compile(r"^[0-9a-f]{64}$")


def log(*a):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), *a, flush=True)


# ── HF cache layout ─────────────────────────────────────────

def repo_dir(repo):
    return os.path.join(HUB, "models--" + repo.replace("/", "--"))


def snapshot_dir(repo):
    try:
        rev = open(os.path.join(repo_dir(repo), "refs", "main")).read().strip()
    except OSError:
        return None
    d = os.path.join(repo_dir(repo), "snapshots", rev)
    return d if os.path.isdir(d) else None


def blob_of(link):
    """The sha256 a snapshot link stands for, whichever copy it points at."""
    sha = os.path.basename(os.path.realpath(link))
    return sha if SHA_RE.match(sha) else None


def resolve_files(hf, with_mmproj):
    """Snapshot links (relative to HUB) of the files a preset `hf = repo[:quant]` loads.
    The main GGUF, its MTP drafter, and its mmproj only if the preset loads one.
    None when the choice is ambiguous (an untagged repo with several models)."""
    repo, _, quant = hf.partition(":")
    snap = snapshot_dir(repo)
    if not snap:
        return None
    # the snapshot root, plus a folder named for the quant (Unsloth keeps a larger repo's shards there)
    dirs = [""] + [n for n in os.listdir(snap) if quant and n.lower() == quant.lower()
                   and os.path.isdir(os.path.join(snap, n))]
    names = sorted(os.path.join(d, n) for d in dirs for n in os.listdir(os.path.join(snap, d))
                   if n.lower().endswith(".gguf") and os.path.islink(os.path.join(snap, d, n)))
    mtp = [n for n in names if os.path.basename(n).lower().startswith("mtp-")]
    proj = [n for n in names if "mmproj" in n.lower()]
    rest = [n for n in names if n not in mtp and n not in proj]
    if quant:
        q = quant.lower()
        main = [n for n in rest if n.lower().endswith((f"-{q}.gguf", f".{q}.gguf"))]
        if not main:
            main = [n for n in rest if re.search(rf"[-.]{re.escape(q)}-\d{{5}}-of-\d{{5}}\.gguf$", n.lower())]
    else:
        main = rest if len(rest) == 1 else []
    if not main:
        return None
    files = main + mtp + (proj if with_mmproj else [])
    return [os.path.relpath(os.path.join(snap, n), HUB) for n in files]


def extra_files(hf, args):
    """Snapshot links of the GGUFs a preset names beside its `hf` model (an n-gram table in a subfolder).
    Values are paths relative to the snapshot, or absolute; only links in the repo's current snapshot count."""
    snap = snapshot_dir(hf.partition(":")[0])
    out = []
    for flag, value in zip(args, args[1:]):
        if snap and flag in ("--shard", "--ple", "--ple-gguf"):
            for v in filter(None, (x.strip() for x in value.split(","))):
                p = os.path.normpath(os.path.join(snap, v))
                if p.startswith(snap + os.sep) and os.path.islink(p):
                    out.append(os.path.relpath(p, HUB))
    return out


# ── state ───────────────────────────────────────────────────
# state["sets"][key]: {"files": [{"link", "sha", "size"}], "loads": [ts], "last": ts,
#                     "promoted": bool, "hf": str}; key = the main file's sha256.

def load_state():
    try:
        with open(STATE) as f:
            s = json.load(f)
        if isinstance(s.get("sets"), dict):
            return s
    except (OSError, ValueError):
        pass
    return {"sets": {}}


def save_state(s):
    tmp = STATE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(s, f, indent=1)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, STATE)


# ── links ───────────────────────────────────────────────────

def point(link_rel, target):
    link = os.path.join(HUB, link_rel)
    tmp = link + ".model-cache-tmp"
    if os.path.lexists(tmp):
        os.unlink(tmp)
    os.symlink(target, tmp)
    os.replace(tmp, link)


def repo_blob(link_rel, sha):
    """The entry of the link's own repo that holds `sha`: blobs/<sha>, or the blobs/<id> link into the
    shared store."""
    blobs = os.path.join(HUB, link_rel.split("/")[0], "blobs")
    direct = os.path.join(blobs, sha)
    if not os.path.exists(direct) and os.path.isdir(blobs):
        for n in os.listdir(blobs):
            p = os.path.join(blobs, n)
            if os.path.islink(p) and os.path.basename(os.path.realpath(p)) == sha:
                return p
    return direct


def to_blob(link_rel, sha):
    point(link_rel, os.path.relpath(repo_blob(link_rel, sha), os.path.dirname(os.path.join(HUB, link_rel))))


def to_copy(link_rel, sha):
    point(link_rel, f"{DIR}/{sha}")


def copy_path(sha):
    return os.path.join(DIR, sha)


def all_links_into_dir():
    """Every snapshot link in the HF cache that points into DIR: (link_rel, sha)."""
    out = []
    for rd in os.listdir(HUB):
        snaps = os.path.join(HUB, rd, "snapshots")
        if not os.path.isdir(snaps):
            continue
        for rev in os.listdir(snaps):
            for sd, _, names in os.walk(os.path.join(snaps, rev)):
                for n in names:
                    p = os.path.join(sd, n)
                    if os.path.islink(p) and os.readlink(p).startswith(DIR + "/"):
                        out.append((os.path.relpath(p, HUB), os.path.basename(os.readlink(p))))
    return out


# ── promote / evict ─────────────────────────────────────────

def used_bytes(state):
    return sum(f["size"] for s in state["sets"].values() if s.get("promoted") for f in s["files"])


def evict(state, key, why):
    s = state["sets"][key]
    for f in s["files"]:
        if os.path.islink(os.path.join(HUB, f["link"])):
            to_blob(f["link"], f["sha"])
    shared = {f["sha"] for k, o in state["sets"].items() if k != key and o.get("promoted") for f in o["files"]}
    for f in s["files"]:
        if f["sha"] not in shared:
            try:
                os.unlink(copy_path(f["sha"]))
            except FileNotFoundError:
                pass
    s["promoted"] = False
    log(f"evicted {s['hf']} ({why})")


def copy_verified(sha, size):
    """Copy blob `sha` to DIR, hashing as it goes; True when the copy matches its name."""
    src = blob_path(sha)
    if not src:
        return False
    dst = copy_path(sha)
    part = dst + ".part"
    h = hashlib.sha256()
    with open(src, "rb") as fi, open(part, "wb") as fo:
        while True:
            b = fi.read(16 << 20)
            if not b:
                break
            h.update(b)
            fo.write(b)
        fo.flush()
        os.fsync(fo.fileno())
    if h.hexdigest() != sha or os.path.getsize(part) != size:
        os.unlink(part)
        log(f"copy of {sha[:12]} does not match its sha256; not promoted")
        return False
    os.replace(part, dst)
    return True


BLOBS = {}   # sha -> blob path, filled on demand


def blob_path(sha):
    p = BLOBS.get(sha)
    if p and os.path.exists(p):
        return p
    shared = os.path.join(HUB, "blobs", sha[:2], sha)
    for cand in [shared] + [os.path.join(HUB, rd, "blobs", sha) for rd in os.listdir(HUB)]:
        if os.path.isfile(cand) and not os.path.islink(cand):
            BLOBS[sha] = cand
            return cand
    return None


def score(s, now):
    """Recent, frequent use: each load weighs 0.5 ** (age / HALF_LIFE)."""
    return sum(0.5 ** ((now - t) / HALF_LIFE) for t in s.get("loads", []) if t <= now)


def victims_for(state, key, need, now):
    """The promoted copies to evict so `need` bytes fit under CAP, lowest score
    first (oldest last load breaking ties), taking only copies that score below
    the newcomer. None when that cannot free enough room."""
    mine = score(state["sets"][key], now)
    free = CAP - used_bytes(state)
    chosen = []
    cands = sorted((score(o, now), o.get("last", 0), k) for k, o in state["sets"].items()
                   if o.get("promoted") and k != key)
    for sc, _, k in cands:
        if free >= need:
            break
        if sc >= mine:
            return None
        chosen.append((k, sc))
        free += sum(f["size"] for f in state["sets"][k]["files"])
    return chosen if free >= need else None


def promote(state, key):
    s = state["sets"][key]
    need = sum(f["size"] for f in s["files"])   # the whole set: it is not counted in used_bytes yet
    if need > CAP:
        log(f"{s['hf']}: {need / 1e9:.1f} GB is larger than the {CAP / 1e9:.0f} GB cap; not copied")
        return
    now = time.time()
    victims = victims_for(state, key, need, now)
    if victims is None:
        log(f"{s['hf']}: not copied: making room would evict copies used more recently and often "
            f"(its score {score(s, now):.2f})")
        return
    for k, sc in victims:
        evict(state, k, f"lowest use score {sc:.2f} < {score(s, now):.2f}, to make room")
    need = sum(f["size"] for f in s["files"] if not os.path.exists(copy_path(f["sha"])))
    if shutil.disk_usage(DIR).free - need < KEEP_FREE:
        log(f"{s['hf']}: not enough free space on {DIR}; not copied")
        return
    t0 = time.time()
    for f in s["files"]:
        if not os.path.exists(copy_path(f["sha"])) and not copy_verified(f["sha"], f["size"]):
            return
    for f in s["files"]:
        to_copy(f["link"], f["sha"])
    s["promoted"] = True
    log(f"promoted {s['hf']} ({need / 1e9:.1f} GB in {time.time() - t0:.0f}s; "
        f"{used_bytes(state) / 1e9:.1f} of {CAP / 1e9:.0f} GB used)")


# ── reconcile ───────────────────────────────────────────────

def reconcile(state):
    """Repair anything a crash, a deleted copy or a new model revision left behind."""
    wanted = {}
    for key, s in list(state["sets"].items()):
        if not s.get("promoted"):
            continue
        ok = True
        for f in s["files"]:
            link = os.path.join(HUB, f["link"])
            c = copy_path(f["sha"])
            if not os.path.islink(link) or not os.path.exists(c) or os.path.getsize(c) != f["size"]:
                ok = False
        current = snapshot_dir(s["hf"].partition(":")[0])
        if current and not all(os.path.join(HUB, f["link"]).startswith(current + "/") for f in s["files"]):
            ok = False   # a newer revision was downloaded; this copy is stale
        if ok:
            wanted.update({f["sha"]: True for f in s["files"]})
            # a download (bench.sh fetch, hf download) re-creates the snapshot links on the model disk's blobs
            for f in s["files"]:
                link = os.path.join(HUB, f["link"])
                if os.readlink(link) != copy_path(f["sha"]):
                    to_copy(f["link"], f["sha"])
                    log(f"reconcile: {f['link']} pointed back at its copy in {DIR}")
        else:
            for f in s["files"]:
                if os.path.islink(os.path.join(HUB, f["link"])):
                    to_blob(f["link"], f["sha"])
            s["promoted"] = False
            log(f"reconcile: {s['hf']} no longer served from {DIR}")
    # a link into DIR that the state does not know (state lost): back to its blob
    for link_rel, sha in all_links_into_dir():
        if sha not in wanted:
            to_blob(link_rel, sha)
            log(f"reconcile: {link_rel} pointed back at its blob")
    # files in DIR that no promoted set uses
    for n in os.listdir(DIR):
        p = os.path.join(DIR, n)
        if n.endswith(".part") or (SHA_RE.match(n) and n not in wanted):
            os.unlink(p)
            log(f"reconcile: removed {n[:16]}")


def disable():
    n = 0
    for link_rel, sha in all_links_into_dir():
        to_blob(link_rel, sha)
        n += 1
    for name in os.listdir(DIR):
        if SHA_RE.match(name) or name.endswith(".part") or name.startswith("state.json"):
            os.unlink(os.path.join(DIR, name))
    log(f"CORTEX_NVME_CACHE=off: {n} links pointed back at the SSD blobs, copies removed; exiting")


# ── loads ───────────────────────────────────────────────────

def loaded_presets(url):
    """{preset: args} of the presets this router reports loaded; None if it did not answer."""
    try:
        with urllib.request.urlopen(url + "/v1/models", timeout=5) as r:
            data = json.load(r).get("data", [])
    except Exception:
        return None
    return {m["id"]: (m.get("status") or {}).get("args") or [] for m in data
            if (m.get("status") or {}).get("value") == "loaded"}


def arg(args, name):
    return args[args.index(name) + 1] if name in args and args.index(name) + 1 < len(args) else None


def on_load(state, preset, args):
    hf = arg(args, "--hf-repo")
    if not hf:
        return
    files = resolve_files(hf, with_mmproj="--no-mmproj-auto" not in args)
    if files:
        files += [f for f in extra_files(hf, args) if f not in files]
    if not files:
        log(f"load of {preset}: cannot tell which files {hf} uses; not tracked")
        return
    entries = []
    for link_rel in files:
        sha = blob_of(os.path.join(HUB, link_rel))
        bp = blob_path(sha) if sha else None
        if not bp:
            return
        entries.append({"link": link_rel, "sha": sha, "size": os.path.getsize(bp)})
    key = entries[0]["sha"]
    now = time.time()
    s = state["sets"].setdefault(key, {"hf": hf, "loads": [], "promoted": False})
    # presets sharing a model can name different files (mmproj, an n-gram table): keep them all
    old, snap = s.get("files", []), snapshot_dir(hf.partition(":")[0])
    entries += [f for f in old if f["link"] not in files and os.path.islink(os.path.join(HUB, f["link"]))
                and os.path.join(HUB, f["link"]).startswith(f"{snap}/")]
    s["files"], s["hf"], s["last"] = entries, hf, now
    s["loads"] = [t for t in s["loads"] if now - t < WINDOW] + [now]
    where = "NVMe" if s["promoted"] else f"SSD, load {len(s['loads'])}/{LOADS}"
    log(f"load: {preset} ({hf}; {where})")
    if s["promoted"]:
        if any(not os.path.exists(copy_path(f["sha"])) for f in entries):   # a file this set did not have
            s["promoted"] = False
            promote(state, key)
            if not s["promoted"]:   # no room: go on serving what is copied
                s["files"], s["promoted"] = old, True
        else:
            for f in entries:
                to_copy(f["link"], f["sha"])
    elif len(s["loads"]) >= LOADS:
        promote(state, key)


def main():
    os.makedirs(DIR, exist_ok=True)
    if not ENABLED:
        disable()
        return 0
    log(f"on: copy a model to {DIR} at load #{LOADS} within {WINDOW / 86400:g} days, "
        f"cap {CAP / 1e9:g} GB, evicting the lowest use score (half-life {HALF_LIFE / 3600:g} h); "
        f"routers {', '.join(ROUTERS)}")
    state = load_state()
    reconcile(state)
    save_state(state)
    seen = {u: None for u in ROUTERS}
    last_reconcile = time.time()
    while True:
        changed = False
        for url in ROUTERS:
            now_loaded = loaded_presets(url)
            if now_loaded is None:
                continue                      # router down or restarting: keep what we knew
            if seen[url] is not None:
                for preset, args in now_loaded.items():
                    if preset not in seen[url]:
                        try:
                            on_load(state, preset, args)
                            changed = True
                        except Exception as e:
                            log(f"load of {preset}: {type(e).__name__}: {e}")
            seen[url] = now_loaded
        if time.time() - last_reconcile > RECONCILE_EVERY:
            reconcile(state)
            last_reconcile = time.time()
            changed = True
        if changed:
            save_state(state)
        time.sleep(POLL)


if __name__ == "__main__":
    sys.exit(main())
