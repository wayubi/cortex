#!/bin/bash
# gen_metrics.sh — Regenerate full-metrics.md from bench JSONs + models.ini
#
# Usage: ./tools/gen_metrics.sh
#
# For each models.ini entry of every benchable backend (llama-cpp,
# prism-llama-cpp, raon-llama-cpp, inkling-llama-cpp), fills the metrics table from <backend>/models/<name>.json
# if present. Missing JSON → '—' / 'unverified'.
# Each model (including -coder variants) is benched independently — no copying.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/full-metrics.md"
BACKENDS="llama-cpp prism-llama-cpp raon-llama-cpp inkling-llama-cpp poly-strata"   # same list as tools/bench.sh BENCH_BACKENDS

python3 - "$ROOT" "$OUT" $BACKENDS << 'PYEOF'
import json, os, re, sys

root, out_path, backends = sys.argv[1], sys.argv[2], sys.argv[3:]

# ── Load models.ini metadata ────────────────────────────────
def get_section(content, name):
    m = re.search(r'\[' + re.escape(name) + r'\](.*?)(?=\n\[|\Z)', content, re.DOTALL)
    return m.group(1) if m else ''

def kv(sec, key, default=None):
    m = re.search(r'^\s*' + re.escape(key) + r'\s*=\s*(\S+)', sec, re.MULTILINE)
    return m.group(1) if m else default

def drafter_of(sec):
    st = kv(sec, 'spec-type', '') or ''
    if 'draft-mtp' in st: return 'in-model'
    m = re.search(r'draft-([a-z0-9]+)', st)
    return m.group(1) if m else 'none'

def load_ini(backend):
    p = os.path.join(root, backend, 'models.ini')
    if not os.path.exists(p):
        return '', []
    with open(p) as f:
        c = f.read()
    return c, [m.group(1) for m in re.finditer(r'^\[([^\]]+)\]', c, re.MULTILINE)
               if m.group(1) != '*']

def fmt_ctx(ctx):
    if ctx is None: return '—'
    if isinstance(ctx, int) and ctx >= 1000:
        return f"{ctx // 1024}k" if ctx % 1024 == 0 else str(ctx)
    return str(ctx)

# ── Load JSON bench data ────────────────────────────────────
def load_json(backend, name):
    p = os.path.join(root, backend, 'models', name + '.json')
    if not os.path.exists(p):
        return None
    try:
        with open(p) as f:
            return json.load(f)
    except Exception:
        return None

def bench_row(d):
    """Extract the 22 metric columns from a bench JSON dict."""
    if not d:
        return None
    sp = d.get('speed', {})
    rq = d.get('request', {})
    m  = d.get('mtp', {}) or {}
    hw = d.get('hardware', {}) or {}
    run = hw.get('run', {}) or {}
    cfg = d.get('config', {}) or {}
    ab = m.get('ab') or {}
    if ab.get('decision') in ('on', 'off'):
        mtp_ab = f"{ab['decision']} ×{ab['speedup']:.2f}" if ab.get('speedup') else ab['decision']
    elif ab.get('decision') in ('untested', 'failed', 'removed'):
        mtp_ab = ab['decision']
    elif ab.get('decision'):
        mtp_ab = 'inconc.'
    else:
        mtp_ab = None
    return {
        'ctx': d.get('ctx'),
        'batch': d.get('batch'),
        'n_max': m.get('configured_n_max'),
        'p_min': m.get('configured_p_min'),
        'drafter': m.get('drafter'),
        'mtp_ab': mtp_ab,
        'reasoning': cfg.get('reasoning'),
        'decode': sp.get('decode_t_s'),
        'prefill': sp.get('prefill_t_s'),
        'pre_ms': sp.get('prefill_ms'),
        'dec_ms': sp.get('decode_ms'),
        'pre_mtok': sp.get('prefill_ms_per_tok'),
        'dec_mtok': sp.get('decode_ms_per_tok'),
        'acc': m.get('acceptance'),
        'place': d.get('placement'),
        'cpu': run.get('avg_cpu_pct'),
        'gpu_util': run.get('avg_gpu_util_pct'),
        'temp': run.get('peak_temp_c'),
        'power': run.get('peak_power_w'),
        'vram': run.get('peak_vram_mib'),
        'ram': run.get('ram_used_mib'),
        'rss': run.get('rss_mib'),
    }

# ── Build rows (each model independent — no coder-copy) ─────
rows = []
for backend in backends:
  content, names = load_ini(backend)
  for name in names:
    d = load_json(backend, name)
    b = bench_row(d)
    if b is None:
        sec = get_section(content, name)
        meta = {
            'ctx': int(kv(sec, 'ctx-size')) if kv(sec, 'ctx-size') else None,
            'batch': kv(sec, 'batch-size'),
            'n_max': kv(sec, 'spec-draft-n-max'),
            'p_min': kv(sec, 'spec-draft-p-min'),
            'reasoning': kv(sec, 'reasoning', 'off'),
            'drafter': drafter_of(sec),
        }
        b = {
            'ctx': meta['ctx'], 'batch': meta['batch'],
            'n_max': meta['n_max'], 'p_min': meta['p_min'],
            'drafter': meta['drafter'], 'mtp_ab': None, 'reasoning': meta['reasoning'],
            'decode': None, 'prefill': None, 'pre_ms': None, 'dec_ms': None,
            'pre_mtok': None, 'dec_mtok': None, 'acc': None,
            'place': 'unverified', 'cpu': None, 'gpu_util': None,
            'temp': None, 'power': None, 'vram': None, 'ram': None, 'rss': None,
        }
    b['backend'] = backend
    rows.append((name, b))

def f(v, fmt=None):
    if v is None or v == '' or (isinstance(v, float) and v == 0 and fmt):
        return '—'
    if fmt == 't2': return f"{v:.2f}"
    if fmt == 't1': return f"{v:.1f}"
    if fmt == 'i':  return str(int(v))
    if isinstance(v, float):
        return f"{v:.1f}"
    return str(v)

# ── Emit markdown ───────────────────────────────────────────
lines = []
lines.append("# Full Metrics Table")
lines.append("")
lines.append("All models.ini entries with benchmark data. RTX 3060 12GB.")
lines.append("")
lines.append("Generated by `tools/gen_metrics.sh` from `<backend>/models/*.json` + `<backend>/models.ini` "
             "for " + ", ".join(f"`{b}`" for b in backends) + ".")
lines.append("")
lines.append("## Columns")
lines.append("")
lines.append("| Column | Description |")
lines.append("|---|---|")
lines.append("| model | Section header name from models.ini |")
lines.append("| backend | llama-cpp (upstream llama.cpp) / prism-llama-cpp (PrismML fork) / raon-llama-cpp (KRAFTON fork for Raon) / inkling-llama-cpp (Unsloth build for Inkling 2) / poly-strata (PolyStrata engine, `batch` is its prompt-batch) |")
lines.append("| ctx | Context window size |")
lines.append("| batch | batch-size |")
lines.append("| n_max | spec-draft-n-max (drafter entries) |")
lines.append("| p_min | spec-draft-p-min (drafter entries) |")
lines.append("| drafter | in-model (MTP) / dflash / dflash2 / dspark / eagle3 / Q4_0 root / none; poly-strata: mtp / dflash2 / dspark / none |")
lines.append("| mtp_a/b | drafter A/B: decision and drafter-on ÷ drafter-off decode ratio, measured on the same entry (— = not run) |")
lines.append("| reasoning | off / on / low / medium / high |")
lines.append("| decode_t/s | Decode speed (tokens per second) |")
lines.append("| prefill_t/s | Prefill speed (tokens per second) |")
lines.append("| prefill_ms | Total prefill latency (ms) |")
lines.append("| decode_ms | Total decode latency (ms) |")
lines.append("| pre_tok_ms | Per-token prefill time (ms) |")
lines.append("| dec_tok_ms | Per-token decode time (ms) |")
lines.append("| acc | Draft acceptance rate |")
lines.append("| placement | GPU / CPU / AMBIGUOUS / unverified |")
lines.append("| cpu% | Average CPU% during decode |")
lines.append("| gpu% | Average GPU utilization% |")
lines.append("| temp_c | GPU temperature (C) |")
lines.append("| power_w | GPU power draw (W) |")
lines.append("| vram | VRAM used (MiB) |")
lines.append("| ram | System RAM used (MiB) |")
lines.append("| rss | Process RSS (MiB) |")
lines.append("")
lines.append("## Notes")
lines.append("")
lines.append("- Rows with `unverified` placement have no bench JSON yet — run `./tools/bench.sh bench <model>` after batch bisect.")
lines.append("- Each model (including -coder variants) is benched independently — no values are copied between entries, except `poly-strata` siblings (entries differing only in sampling/reasoning), whose JSON carries `inherited_from`.")
lines.append("- decode_t/s measured over a full 4000-token window (150-token decode prompt); prefill over a 75%-ctx prompt.")
lines.append("")
lines.append("## Benchmark Data")
lines.append("")
lines.append("| model | backend | ctx | batch | n_max | p_min | drafter | mtp_a/b | reasoning | decode_t/s | prefill_t/s | prefill_ms | decode_ms | pre_tok_ms | dec_tok_ms | acc | placement | cpu% | gpu% | temp_c | power_w | vram | ram | rss |")
lines.append("|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|")

for name, b in rows:
    lines.append("| " + " | ".join([
        f"`{name}`",
        b['backend'],
        fmt_ctx(b['ctx']),
        f(b['batch']),
        f(b['n_max']),
        f(b['p_min']),
        f(b['drafter']),
        f(b['mtp_ab']),
        f(b['reasoning']),
        f(b['decode'], 't1'),
        f(b['prefill'], 't1'),
        f(b['pre_ms'], 'i'),
        f(b['dec_ms'], 'i'),
        f(b['pre_mtok'], 't2'),
        f(b['dec_mtok'], 't2'),
        f(b['acc'], 't2'),
        f(b['place']),
        f(b['cpu'], 'i'),
        f(b['gpu_util'], 'i'),
        f(b['temp'], 'i'),
        f(b['power'], 'i'),
        f(b['vram'], 'i'),
        f(b['ram'], 'i'),
        f(b['rss'], 'i'),
    ]) + " |")

with open(out_path, 'w') as f:
    f.write("\n".join(lines) + "\n")

n_filled = sum(1 for _, b in rows if b['place'] not in ('unverified', None))
print(f"Generated {out_path} — {len(rows)} models, {n_filled} with bench data")
PYEOF
