#!/bin/bash
# bench.sh — Unified benchmarking pipeline: MTP capability check, batch bisect,
# MTP tuning, and full benchmark record. Single script, single scope.
#
# Usage:
#   ./tools/bench.sh                            # interactive: pick models, what to run, confirm
#   ./tools/bench.sh all <models...>            # non-interactive full suite per model
#   ./tools/bench.sh mtpcheck <models...>       # MTP capability check only (writes spec-type)
#   ./tools/bench.sh mtpverify <models...>      # MTP-on vs off output check (premise test)
#   ./tools/bench.sh bisect <model> [test-batch]
#   ./tools/bench.sh batch <models...>          # batch/ubatch tune only: ladder + refinement,
#                                               # apply the pick, skip the confirm gates
#   ./tools/bench.sh residency <model>          # fast GPU/CPU pre-check (no bench)
#   ./tools/bench.sh fetch <models...>          # download an entry's files (the routers run offline)
#   ./tools/bench.sh draft <models...>          # find a drafter for a repo that ships none, then fetch
#   ./tools/bench.sh vision <models...>         # add [<model>-vision] when the repo ships an
#                                               # mmproj and an image request works
#   ./tools/bench.sh mtp <models...>            # n_max/p_min tuning (requires mtpcheck first)
#   ./tools/bench.sh bench <models...>          # full benchmark JSON record
#   ./tools/bench.sh moecache <heads...>        # moe-cache-mib sweep for tuned CPU-placed entries; also step 5 of the full suite (BENCH_MOECACHE=0 skips)
#   ./tools/bench.sh mtpab <heads...>           # MTP on/off A/B on an already-tuned entry, then
#                                               # bench and re-inherit the family
#
# Backends: llama-cpp (llama-cpp/models.ini), prism-llama-cpp
# (prism-llama-cpp/models.ini, the PrismML fork), raon-llama-cpp
# (raon-llama-cpp/models.ini, KRAFTON's fork for Raon) and inkling-llama-cpp
# (inkling-llama-cpp/models.ini, Unsloth's build for Inkling 2) are benchable; poly-strata
# (poly-strata/models.ini, PolyStrata for Qwen4: not llama.cpp) takes `fetch`, `bench`, `batch` and `all`
# (fetch, then tools/strata_bench.py tunes it: `batch` the prompt-batch, `all` every knob); ollama and nllb
# are stubs (no benchmark support yet). The subcommands pick the backend from the
# model names given; the interactive menu asks; --backend=<name> (or env
# BENCH_BACKEND) forces one. Requests always go through openresty :8080, which
# routes each model to its router and unloads the others.
#
# Global flags (before the subcommand): --backend=<name>, --no-inherit, --reset-parent,
# --thorough (exhaustive tuners/bisect), --strict (skip bench when mtp tuning
# failed), --refine=64|coarse|off (discover refinement depth; env BENCH_REFINE),
# --no-confirm/--batch-only (bisect/batch only: stop
# after the pick; skip saturation, long-decode and the decode cliff). Default mode
# is discover; --thorough re-enables the old exhaustive tuners/bisect. Env
# BENCH_THOROUGH=1 is honoured; BENCH_DISCOVER=1 is a deprecated no-op alias
# (discover is the default).
#
# Full suite order per model (fixed): mtpcheck -> bisect -> mtp -> bench.
# mtpcheck empirically determines the drafter (MTP when spec-type is unset; an
# existing draft-* such as draft-dflash is kept) and sets/clears spec-type in
# models.ini BEFORE the bisect, so the bisect runs against the true state.
# mtp ends with an A/B: decode with the tuned drafter config vs drafter off on
# the same entry; it is kept only when faster (supporting != gaining from it).
# Names are not touched by drafter decisions; a drafter is on only when
# spec-type=draft-*.
# Failures are logged and skipped; a verdict table is printed at the end.
#
# Reads/writes the backend's models.ini. Logs to logs/bench_<timestamp>.log.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOG_DIR="$ROOT/logs"
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/bench_$(date +%Y%m%d-%H%M).log"

# ── Backends ────────────────────────────────────────────────
# A benchable backend is a llama.cpp router: <name>/models.ini (presets),
# <name>/models/ (bench JSONs), compose service <name>, container cortex-<name>-1.
# Every engine below reads INI / MODELS_DIR / SERVICE / DOCKER_LOG, so selecting
# a backend is only setting these four.
BENCH_BACKENDS="llama-cpp prism-llama-cpp raon-llama-cpp inkling-llama-cpp poly-strata"
# Backends that are not llama.cpp (a router.py in front of another engine). The llama.cpp tuning (batch/ubatch/MTP,
# residency, ctxmax) drives llama-server keys they do not have, so they take only:
#   fetch <names>   download the weights into the shared HF cache
#   bench <names>   fetch, then record the speeds as for a llama.cpp entry (same requests; changes no setting)
#   batch <names>   fetch, find the engine's prompt-batch and check a full context (tools/strata_bench.py; record in <backend>/models/)
#   all <names>     fetch, tune every knob (drafter, guessing, threads, prompt-batch ...) in alternating rounds; hours per head
NON_LLAMA_BACKENDS="poly-strata"
STUB_BACKENDS="ollama nllb"     # in cortex, but bench.sh has no engine for them yet
BACKEND="" INI="" MODELS_DIR="" SERVICE="" DOCKER_LOG=""
use_backend() {
  local B=$1
  case " $BENCH_BACKENDS " in
    *" $B "*) ;;
    *)
      case " $STUB_BACKENDS " in
        *" $B "*) echo "bench.sh: backend '$B' has no benchmark support yet (stub)"; exit 1 ;;
      esac
      echo "bench.sh: unknown backend '$B' (benchable: $BENCH_BACKENDS; stubs: $STUB_BACKENDS)"; exit 1 ;;
  esac
  BACKEND=$B
  INI="$ROOT/$B/models.ini"
  MODELS_DIR="$ROOT/$B/models"
  SERVICE=$B
  DOCKER_LOG="cortex-$B-1"
  mkdir -p "$MODELS_DIR"
  # Assume the router loaded the ini as it is now; restart() updates the mark.
  ini_hash > "$INI_LOADED_MARK"
}
# The router reads models.ini only at start, so an ini edit after the last
# restart (inherit_json removing a sibling's spec-* keys, a failure restore)
# leaves it serving the old preset. The mark holds the hash of the ini the
# router last loaded; $$ is shared with the tuners' subshells.
INI_LOADED_MARK="/tmp/bench_ini_loaded_$$"
ini_hash() { sha256sum "$INI" | cut -d' ' -f1; }
sync_router_ini() {
  [ "$BASH_SUBSHELL" -eq 0 ] || return 0
  [ -n "$INI" ] && [ -f "$INI_LOADED_MARK" ] || return 0
  if [ "$(ini_hash)" != "$(cat "$INI_LOADED_MARK")" ]; then
    log "  models.ini changed since $SERVICE last loaded it — restarting so it serves the current presets"
    ( restart ) || log "  WARN: $SERVICE restart failed — run 'docker compose restart $SERVICE'"
  fi
  rm -f "$INI_LOADED_MARK"
}
trap 'RC=$?; sync_router_ini; exit $RC' EXIT
# The benchable backend whose models.ini has a [<name>] section (empty if none).
backend_of() {
  local B
  for B in $BENCH_BACKENDS; do
    grep -qF "[$1]" "$ROOT/$B/models.ini" 2>/dev/null && { echo "$B"; return 0; }
  done
  echo ""
}
use_backend llama-cpp
# smpbo and nbytes_shared added in commit 18415cf — grep pattern for server crash/error markers
OMG_GREP="cudaMalloc failed|failed to allocate compute pp buffers|terminate called after throwing|failed to create MTP context|exiting due to model loading error|CUDA error|cuMemCreate|GGML_ASSERT|ggml_abort|exited with status 1|nbytes_shared|smpbo|vector::_M_range_check|failed to load draft model"
POLL_MIN_SAMPLES=3
POLL_MAX_SAMPLES=80
MAX_BATCH=16384          # batch search cap: never probe above min(ctx, MAX_BATCH)
DL_POLL_SEC=30           # seconds between download-progress samples
DL_IDLE_MAX=6            # 30s × 6 = 3 min of no progress → stall
MTP_TIE_NATS=0.25        # mtpverify: gap below this (nats) at the divergence token = a near-tie, premise holds
# Decode measurement: speed samples use a natural-stop prompt (NO ignore_eos)
# so a looping / forced decode cannot inflate t/s or acceptance. A sample shorter
# than MIN_DECODE_TOKENS is SHORT (retried once with the LONG prompt, then ignored).
MIN_DECODE_TOKENS=512
DECODE_PROMPT="Write a comprehensive technical report on the history of computing. Cover these twelve eras in order, with a heading and at least 250 words each: mechanical calculators, Babbage and Lovelace, Hollerith and tabulation, relay computers, ENIAC and the stored program, transistors, integrated circuits, minicomputers, microprocessors, personal computers, the web, mobile and cloud. Finish with a 200-word conclusion."
DECODE_PROMPT_LONG="Write a comprehensive technical report on the history of computing. Cover these twelve eras in order, with a heading and at least 400 words each: mechanical calculators, Babbage and Lovelace, Hollerith and tabulation, relay computers, ENIAC and the stored program, transistors, integrated circuits, minicomputers, microprocessors, personal computers, the web, mobile and cloud. Finish with a 200-word conclusion. Do not summarise; write every section in full."
PREFILL_TOL=0             # discover pick tolerance. Default 0 = best-measured rung.
                          # Set to 0.03 to prefer a smaller batch within 3% of best for
                          # MTP draft headroom.
PREFILL_NOISE=0.03        # discover refinement: keep refining only while a
                          # midpoint beats the current best by more than this fraction (3%).
DECODE_CLIFF=0.70         # discover: decode at pick below this fraction of the 256 baseline = spill cliff
DECODE_WARN=0.90          # discover: below this: WARN only
MTP_TIE=0.02              # MTP tuning: candidates within 2% of the best mean are a tie → smallest n_max wins (was 0.05)
MTP_AB_SAMPLES=2          # MTP A/B: max valid decode samples per side
MTP_AB_CLEAR=0.05         # MTP A/B: a first-round on/off gap beyond this (above the ~2–4% spread of one
                          # sample) decides at once; a closer result takes a second round
MTP_AB_TIE=0.02           # MTP A/B: MTP kept only if its mean beats MTP-off by MORE than this fraction;
                          # a tie goes to MTP off (no draft buffer, simpler config)
THOROUGH=0
EARLY_AB=${BENCH_EARLY_AB:-1}  # early MTP A/B before the bisect (--no-early-ab / BENCH_EARLY_AB=0 to skip)
STRICT=0                  # --strict: skip bench when mtp tuning failed
BATCH_ONLY=0              # --no-confirm / --batch-only / `batch`: discover ladder + refinement
                          # only; apply the pick, skip saturation/long-decode/decode-cliff
REFINE_MODE=64            # discover refinement depth: 64 (default,
                          # golden-section to 64) | coarse (stop when no step beats the
                          # pre-step best by PREFILL_NOISE, coarse width) | off (ladder only).
                          # Set via --refine= or env BENCH_REFINE. Warm-up + median-of-3 always on.

# Shared per-model state (set before each engine call)
MODEL=""

log() { echo "$1" | tee -a "$LOG_FILE"; }
lshow() { echo "$1"; echo "$1" >> "$LOG_FILE"; }

# ── Model inventory from models.ini ─────────────────────────
declare -a MODEL_NAMES=()
declare -a MODEL_HAS_BATCH=()
declare -a MODEL_IS_MTP=()

load_models() {
  MODEL_NAMES=(); MODEL_HAS_BATCH=(); MODEL_IS_MTP=()
  while IFS='|' read -r name batch mtp; do
    MODEL_NAMES+=("$name")
    MODEL_HAS_BATCH+=("$batch")
    MODEL_IS_MTP+=("$mtp")
  done < <(python3 -c "
import re, json
with open('$INI') as f: c = f.read()
sections = re.split(r'(?m)^\[', c)
out = []
for s in sections[1:]:
    name = s.split(']')[0].strip()
    if name == '*' or not name: continue
    out.append({
        'name': name,
        'batch': bool(re.search(r'^\s*batch-size\s*=', s, re.M)),
        'mtp': bool(re.search(r'^\s*spec-type\s*=.*draft-', s, re.M)),
    })
print(json.dumps(out))
" | python3 -c "
import json, sys
for m in json.load(sys.stdin):
    print(m['name'] + '|' + str(1 if m['batch'] else 0) + '|' + str(1 if m['mtp'] else 0))
")
}

model_name()  { echo "${MODEL_NAMES[$1]}"; }
model_batch() { echo "${MODEL_HAS_BATCH[$1]}"; }
model_mtp()   { echo "${MODEL_IS_MTP[$1]}"; }

# Resolve model names against the inventory, echo matching indices.
resolve_models() {
  local idx name
  for name in "$@"; do
    for idx in "${!MODEL_NAMES[@]}"; do
      if [ "${MODEL_NAMES[$idx]}" = "$name" ]; then
        echo "$idx"
      fi
    done
  done
}

# ── Interactive helpers ─────────────────────────────────────
confirm() {
  while true; do
    read -r -p "$1 [y/N] " REPLY
    case "$REPLY" in
      [yY]|[yY][eE][sS]) return 0 ;;
      "") return 1 ;;
      *) return 1 ;;
    esac
  done
}

expand_selection() {
  # $1 = user input like "1,3,5-8" or "all"; $2 = count
  local INPUT=$1 COUNT=$2
  local -a OUT=()
  if [ "$INPUT" = "all" ]; then
    for i in $(seq 0 $((COUNT - 1))); do OUT+=("$i"); done
    echo "${OUT[*]}"
    return
  fi
  local part
  IFS=',' read -r -a parts <<< "$INPUT"
  for part in "${parts[@]}"; do
    part=$(echo "$part" | tr -d ' ')
    if [[ "$part" =~ ^[0-9]+$ ]]; then
      [ "$part" -ge 0 ] && [ "$part" -lt "$COUNT" ] && OUT+=("$part")
    elif [[ "$part" =~ ^([0-9]+)-([0-9]+)$ ]]; then
      local LO=${BASH_REMATCH[1]} HI=${BASH_REMATCH[2]}
      [ "$LO" -gt "$HI" ] && { local t=$LO; LO=$HI; HI=$t; }
      for i in $(seq "$LO" "$HI"); do
        [ "$i" -ge 0 ] && [ "$i" -lt "$COUNT" ] && OUT+=("$i")
      done
    fi
  done
  echo "${OUT[*]}"
}

# ── Shared models.ini section helpers ──────────────────────
read_section() {
  python3 -c "
import re, sys
with open('$INI') as f: content = f.read()
m = re.search(r'\['+re.escape('$MODEL')+r'\](.*?)(?=\n\[|\Z)', content, re.DOTALL)
sys.stdout.write(m.group(1) if m else '')
"
}

read_ctx() {
  python3 -c "
import re
with open('$INI') as f: content = f.read()
m = re.search(r'\['+re.escape('$MODEL')+r'\](.*?)(?=\n\[|\Z)', content, re.DOTALL)
sec = m.group(1) if m else ''
mm = re.search(r'^\s*ctx-size\s*=\s*(\d+)', sec, re.MULTILINE)
if mm:
    print(mm.group(1))
else:
    # Pre-existing bug (found 2026-09-10): a model section may validly omit
    # ctx-size and inherit [*]'s default instead — this must fall back to [*],
    # not report 'not found', or every downstream ctx-size check breaks.
    star_m = re.search(r'\[\*\](.*?)(?=\n\[|\Z)', content, re.DOTALL)
    star_sec = star_m.group(1) if star_m else ''
    sm = re.search(r'^\s*ctx-size\s*=\s*(\d+)', star_sec, re.MULTILINE)
    print(sm.group(1) if sm else '')
"
}

read_batch() {
  python3 -c "
import re
with open('$INI') as f: content = f.read()
m = re.search(r'\['+re.escape('$MODEL')+r'\](.*?)(?=\n\[|\Z)', content, re.DOTALL)
sec = m.group(1) if m else ''
mm = re.search(r'^\s*batch-size\s*=\s*(\d+)', sec, re.MULTILINE)
print(mm.group(1) if mm else '')
"
}

# Set a key value, preserving the existing line's key+padding prefix
set_key() {
  local KEY=$1 VALUE=$2
  python3 -c "
import re, sys
key='$KEY'; value='$VALUE'; model='$MODEL'; ini='$INI'
with open(ini) as f: content = f.read()
m = re.search(r'(\['+re.escape(model)+r'\])(.*?)(?=\n\[|\Z)', content, re.DOTALL)
if not m: print('ERROR: section not found'); sys.exit(1)
section = m.group(2)
new_lines = []
found = False
for line in section.split('\n'):
    if re.match(r'\s*'+re.escape(key)+r'\s*=', line):
        prefix = line.split('=')[0] + '='
        new_lines.append(prefix + ' ' + value)
        found = True
    else:
        new_lines.append(line)
if not found:
    keys = [l.split('=')[0].strip() for l in section.split('\n') if '=' in l and not l.strip().startswith(('#',';'))]
    max_len = max((len(k) for k in keys), default=len(key))
    pad = max_len - len(key) + 1
    new_lines.insert(1, key + ' ' * pad + '= ' + value)
with open(ini, 'w') as f:
    f.write(content[:m.start(2)] + '\n'.join(new_lines) + content[m.end(2):])
print(f'  {key} = {value}')
"
}

# Dynamic alignment: set batch/ubatch aligned to the section's existing '=' column.
# Inserts the lines if the section has none (a batch-less model gets them added).
set_batch() {
  local BATCH=$1
  python3 -c "
import re, sys
model='$MODEL'; batch=$BATCH; ini='$INI'
with open(ini) as f: content = f.read()
m = re.search(r'(\['+re.escape(model)+r'\])(.*?)(?=\n\[|\Z)', content, re.DOTALL)
if not m: print('ERROR'); sys.exit(1)
section = m.group(2)
# Find the existing '=' column from the section's non-batch key lines
target = None
for line in section.split('\n'):
    if '=' in line and not line.strip().startswith(('#', ';')):
        if not re.match(r'\s*(batch|ubatch)-size\s*=', line):
            target = max(target, line.index('=')) if target is not None else line.index('=')
if target is None:
    target = 17  # default: col 18
new_lines = []
found = False
for line in section.split('\n'):
    if re.match(r'\s*batch-size\s*=', line) and 'ubatch' not in line:
        pad = target - len('batch-size')
        new_lines.append('batch-size' + ' ' * pad + '= ' + str(batch))
        found = True
    elif re.match(r'\s*ubatch-size\s*=', line):
        pad = target - len('ubatch-size')
        new_lines.append('ubatch-size' + ' ' * pad + '= ' + str(batch))
    else:
        new_lines.append(line)
if not found:
    # No batch/ubatch lines in the section — insert them after the section header's
    # first key line (aligned to the section's '=' column).
    pad_b = target - len('batch-size')
    pad_u = target - len('ubatch-size')
    insert_at = 1
    # find first non-comment key line index
    for idx, line in enumerate(new_lines):
        if '=' in line and not line.strip().startswith(('#', ';')):
            insert_at = idx + 1
            break
    new_lines.insert(insert_at, 'batch-size' + ' ' * pad_b + '= ' + str(batch))
    new_lines.insert(insert_at + 1, 'ubatch-size' + ' ' * pad_u + '= ' + str(batch))
with open(ini, 'w') as f:
    f.write(content[:m.start(2)] + '\n'.join(new_lines) + content[m.end(2):])
print(f'  batch={batch} ubatch={batch} (= at col {target+1})')
"
}

# Restore a saved section snapshot into models.ini
restore_section() {
  local SNAP=$1
  python3 -c "
import re, sys
snap = open('$SNAP').read()
model='$MODEL'; ini='$INI'
with open(ini) as f: content = f.read()
m = re.search(r'(\['+re.escape(model)+r'\])(.*?)(?=\n\[|\Z)', content, re.DOTALL)
if not m: print('ERROR: section not found'); sys.exit(1)
with open(ini, 'w') as f:
    f.write(content[:m.start(2)] + snap + content[m.end(2):])
print('  section restored')
"
}

# ── Parent/inheritance helpers ───────────────────────────────
# A family is every section with the same hf, the same effective ctx-size and the
# same value for every key that can change memory or speed: only the keys in
# FAMILY_FREE may differ. Those are sampling, reasoning and chat-template keys
# (no effect on prefill/decode) and the tuning outputs that inheritance copies
# from the head (batch, spec-*). Anything else — no-mmproj (a -vision sibling
# loads a 903 MB projector the head never had), override-tensor, cache types,
# draft KV types, unknown keys — splits the entry into its own family. Values
# fall back to [*] (a section may omit ctx-size), with ; comments stripped.
FAMILY_FREE="temp top-p top-k min-p presence-penalty repeat-penalty frequency-penalty seed reasoning reasoning-effort reasoning-format reasoning-budget chat-template chat-template-file chat-template-kwargs jinja alias batch-size ubatch-size spec-type spec-draft-n-max spec-draft-p-min"

# family_scan MODEL head|members — the head (first matching section), or every
# member one per line in models.ini order (head first). A section without hf
# is its own family.
family_scan() {
  local MODEL=$1 MODE=$2
  INI="$INI" FAMILY_FREE="$FAMILY_FREE" python3 - "$MODEL" "$MODE" <<'EOF'
import os, re, sys
model, mode = sys.argv[1], sys.argv[2]
free = set(os.environ['FAMILY_FREE'].split())
secs = {}
for s in re.split(r'(?m)^\[', open(os.environ['INI']).read())[1:]:
    name = s.split(']')[0].strip()
    if not name: continue
    kv = {}
    for line in s.split('\n')[1:]:
        m = re.match(r'\s*([A-Za-z0-9_-]+)\s*=\s*(.*)', line)
        if m: kv[m.group(1)] = re.sub(r'\s*;.*$', '', m.group(2)).strip()
    secs[name] = kv
star = secs.pop('*', {})
def key(kv):
    eff = {**star, **kv}
    return tuple(sorted((k, v) for k, v in eff.items() if k not in free))
if model not in secs or 'hf' not in secs[model]:
    print(model); sys.exit()
mine = key(secs[model])
members = [n for n, kv in secs.items() if 'hf' in kv and key(kv) == mine]
print(members[0] if mode == 'head' else '\n'.join(members))
EOF
}

# Find the parent model name (the family head).
family_of() { family_scan "$1" head; }

# Check if a model's JSON stats file exists.
has_json() { [ -f "$MODELS_DIR/$1.json" ]; }

# Like set_batch but writes batch/ubatch to a specific section name.
set_batch_for() {
  local SECTION=$1 BATCH=$2
  python3 -c "
import re, sys
section='$SECTION'; batch=$BATCH; ini='$INI'
with open(ini) as f: content = f.read()
m = re.search(r'(\['+re.escape(section)+r'\])(.*?)(?=\n\[|\Z)', content, re.DOTALL)
if not m: print('ERROR'); sys.exit(1)
sec = m.group(2)
target = None
for line in sec.split('\n'):
    if '=' in line and not line.strip().startswith(('#', ';')):
        if not re.match(r'\s*(batch|ubatch)-size\s*=', line):
            target = max(target, line.index('=')) if target is not None else line.index('=')
if target is None: target = 17
new_lines = []; found = False
for line in sec.split('\n'):
    if re.match(r'\s*batch-size\s*=', line) and 'ubatch' not in line:
        pad = target - len('batch-size')
        new_lines.append('batch-size' + ' ' * pad + '= ' + str(batch))
        found = True
    elif re.match(r'\s*ubatch-size\s*=', line):
        pad = target - len('ubatch-size')
        new_lines.append('ubatch-size' + ' ' * pad + '= ' + str(batch))
    else: new_lines.append(line)
if not found:
    pad_b = target - len('batch-size'); pad_u = target - len('ubatch-size')
    insert_at = 1
    for idx, line in enumerate(new_lines):
        if '=' in line and not line.strip().startswith(('#', ';')):
            insert_at = idx + 1; break
    new_lines.insert(insert_at, 'batch-size' + ' ' * pad_b + '= ' + str(batch))
    new_lines.insert(insert_at + 1, 'ubatch-size' + ' ' * pad_u + '= ' + str(batch))
with open(ini, 'w') as f:
    f.write(content[:m.start(2)] + '\n'.join(new_lines) + content[m.end(2):])
"
}

# Like set_key, but writes into an arbitrary named section rather than the
# global $MODEL — needed by inherit_json to write into $CHILD's section while
# $MODEL may be set to something else. Insert-or-replace (mirrors set_key).
set_key_for() {
  local SECTION=$1 KEY=$2 VALUE=$3
  python3 -c "
import re, sys
section='$SECTION'; key='$KEY'; value='$VALUE'; ini='$INI'
with open(ini) as f: content = f.read()
m = re.search(r'(\['+re.escape(section)+r'\])(.*?)(?=\n\[|\Z)', content, re.DOTALL)
if not m: print('ERROR: section not found'); sys.exit(1)
section_text = m.group(2)
new_lines = []
found = False
for line in section_text.split('\n'):
    if re.match(r'\s*'+re.escape(key)+r'\s*=', line):
        prefix = line.split('=')[0] + '='
        new_lines.append(prefix + ' ' + value)
        found = True
    else:
        new_lines.append(line)
if not found:
    keys = [l.split('=')[0].strip() for l in section_text.split('\n') if '=' in l and not l.strip().startswith(('#',';'))]
    max_len = max((len(k) for k in keys), default=len(key))
    pad = max_len - len(key) + 1
    new_lines.insert(1, key + ' ' * pad + '= ' + value)
with open(ini, 'w') as f:
    f.write(content[:m.start(2)] + '\n'.join(new_lines) + content[m.end(2):])
print('written')
"
}

# Remove a key (and its whole line) from a NAMED section (del_key acts on $MODEL).
del_key_for() {
  local SECTION=$1 KEY=$2
  python3 -c "
import re, sys
section='$SECTION'; key='$KEY'; ini='$INI'
with open(ini) as f: content = f.read()
m = re.search(r'(\['+re.escape(section)+r'\])(.*?)(?=\n\[|\Z)', content, re.DOTALL)
if not m: print('ERROR: section not found'); sys.exit(1)
kept = [ln for ln in m.group(2).split('\n') if not re.match(r'\s*'+re.escape(key)+r'\s*=', ln)]
with open(ini, 'w') as f:
    f.write(content[:m.start(2)] + '\n'.join(kept) + content[m.end(2):])
"
}

# Every section of the given model's family, one per line, in models.ini order —
# the head first.
family_members() { family_scan "$1" members; }

# Copy parent JSON to child: overwrite model, apply child's sampling config, mark propagated.
inherit_json() {
  local PARENT=$1 CHILD=$2
  python3 -c "
import json, re, datetime
with open('$INI') as f: ini = f.read()

# Load parent JSON — benchmark data comes from here
with open('$MODELS_DIR/$PARENT.json') as f: data = json.load(f)

# Rebuild config from child's own models.ini (same schema as real bench)
def get_section(name):
    m = re.search(r'(\['+re.escape(name)+r'\])(.*?)(?=\n\[|\Z)', ini, re.DOTALL)
    return m.group(2) if m else ''

def kv(sec, key, default=None):
    m = re.search(r'^\s*'+re.escape(key)+r'\s*=\s*(\S+)', sec, re.MULTILINE)
    return m.group(1) if m else default

sec = get_section('$CHILD')
star = get_section('*')
hf = kv(sec, 'hf')
data['config'] = {
    'temp': kv(sec, 'temp', kv(star, 'temp')),
    'top_k': kv(sec, 'top-k', kv(star, 'top-k')),
    'top_p': kv(sec, 'top-p', kv(star, 'top-p')),
    'min_p': kv(sec, 'min-p', kv(star, 'min-p')),
    'repeat_penalty': kv(sec, 'repeat-penalty', kv(star, 'repeat-penalty')),
    'threads': kv(sec, 'threads', kv(star, 'threads')),
    'threads_batch': kv(sec, 'threads-batch', kv(star, 'threads-batch')),
    'cache_type_k': kv(sec, 'cache-type-k', kv(star, 'cache-type-k')),
    'cache_type_v': kv(sec, 'cache-type-v', kv(star, 'cache-type-v')),
    'ngl': kv(sec, 'ngl', kv(star, 'ngl')),
    'hf': hf,
    'quant': hf.split(':')[-1] if hf and ':' in hf else None,
    'reasoning': kv(sec, 'reasoning', 'off'),
    'ctx': str(data['ctx']), 'batch': str(data['batch']),
}

data['model'] = '$CHILD'
data['bench_date'] = data.get('bench_date', datetime.datetime.now().isoformat())
data['propagated'] = True
data['propagated_from'] = '$PARENT'
data['propagated_date'] = datetime.datetime.now().isoformat()

with open('$MODELS_DIR/$CHILD.json', 'w') as f: json.dump(data, f, indent=2)
"

  # Write parent's batch/ubatch to child's models.ini section
  local PARENT_BATCH
  PARENT_BATCH=$(python3 -c "
import re
with open('$INI') as f: c = f.read()
m = re.search(r'(\['+re.escape('$PARENT')+r'\])(.*?)(?=\n\[|\Z)', c, re.DOTALL)
sec = m.group(2) if m else ''
b = re.search(r'batch-size\s*=\s*(\S+)', sec)
print(b.group(1) if b else '')
")
  [ -n "$PARENT_BATCH" ] && set_batch_for "$CHILD" "$PARENT_BATCH"

  # Write parent's MTP values (n_max/p_min) to child's models.ini section ONLY
  # when the parent JSON records mtp.tuning_status == "ok".
  # Unvalidated MTP values (the old n_max_confirmed load-log field) must not
  # propagate. Batch and the rest of the JSON still always inherit.
  local PARENT_TUNING
  PARENT_TUNING=$(python3 -c "
import json
try:
    d = json.load(open('$MODELS_DIR/$PARENT.json'))
except Exception:
    print('missing'); exit()
ts = (d.get('mtp') or {}).get('tuning_status')
print(ts if ts else 'unknown')
")
  # MTP A/B: a parent that measured MTP slower than
  # MTP off has no spec-* keys; the child shares its weights and ctx, so it must
  # drop any spec-* it still carries from an earlier run.
  local PARENT_AB
  PARENT_AB=$(python3 -c "
import json
try:
    d = json.load(open('$MODELS_DIR/$PARENT.json'))
except Exception:
    print(''); exit()
print(((d.get('mtp') or {}).get('ab') or {}).get('decision') or '')
")
  if [ "$PARENT_AB" = "off" ]; then
    del_key_for "$CHILD" spec-type >/dev/null
    del_key_for "$CHILD" spec-draft-n-max >/dev/null
    del_key_for "$CHILD" spec-draft-p-min >/dev/null
    log "  Inherited parent MTP decision: off (MTP slower on $PARENT) — spec-* removed"
  elif [ "$PARENT_TUNING" = "ok" ]; then
    local PARENT_SPEC_TYPE PARENT_NMAX PARENT_PMIN
    PARENT_SPEC_TYPE=$(python3 -c "
import re
with open('$INI') as f: c = f.read()
m = re.search(r'(\['+re.escape('$PARENT')+r'\])(.*?)(?=\n\[|\Z)', c, re.DOTALL)
sec = m.group(2) if m else ''
v = re.search(r'spec-type\s*=\s*(\S+)', sec)
print(v.group(1) if v else '')
")
    PARENT_NMAX=$(python3 -c "
import re
with open('$INI') as f: c = f.read()
m = re.search(r'(\['+re.escape('$PARENT')+r'\])(.*?)(?=\n\[|\Z)', c, re.DOTALL)
sec = m.group(2) if m else ''
v = re.search(r'spec-draft-n-max\s*=\s*(\S+)', sec)
print(v.group(1) if v else '')
")
    PARENT_PMIN=$(python3 -c "
import re
with open('$INI') as f: c = f.read()
m = re.search(r'(\['+re.escape('$PARENT')+r'\])(.*?)(?=\n\[|\Z)', c, re.DOTALL)
sec = m.group(2) if m else ''
v = re.search(r'spec-draft-p-min\s*=\s*(\S+)', sec)
print(v.group(1) if v else '')
")
    if [ -n "$PARENT_SPEC_TYPE" ] && [ -n "$PARENT_NMAX" ] && [ -n "$PARENT_PMIN" ]; then
      set_key_for "$CHILD" spec-type "$PARENT_SPEC_TYPE" >/dev/null
      set_key_for "$CHILD" spec-draft-n-max "$PARENT_NMAX" >/dev/null
      set_key_for "$CHILD" spec-draft-p-min "$PARENT_PMIN" >/dev/null
      log "  Inherited parent MTP config: spec-type=$PARENT_SPEC_TYPE spec-draft-n-max=$PARENT_NMAX spec-draft-p-min=$PARENT_PMIN"
    else
      log "  MTP values NOT inherited (parent tuning_status=ok but spec-type/n-max/p-min incomplete in parent section — inspect $PARENT's ini entry)"
    fi
  elif [ "$PARENT_TUNING" = "unknown" ]; then
    log "  MTP values NOT inherited (parent JSON predates tuning_status; re-run 'bench.sh mtp $PARENT' to stamp it)"
  else
    log "  MTP values NOT inherited (parent tuning_status=$PARENT_TUNING)"
  fi
}

# Determine whether a model should inherit or be bench-marked fresh.
# Returns 0 = handled (inherit/skip, JSON written), 1 = run real bench flow.
maybe_inherit() {
  local MODEL=$1
  local PARENT
  PARENT=$(family_of "$MODEL")
  INHERIT_PARENT_FAILED=0   # signal for the caller's verdict

  # No-inherit: always run real bench
  [ "$INHERIT_MODE" -eq 0 ] && return 1

  # If this model IS the parent
  if [ "$MODEL" = "$PARENT" ]; then
    # Already reset-benched in pre-pass: use fresh JSON (skip)
    [ "${RESET_DONE[$MODEL]:-0}" -eq 1 ] && return 0
    [ "$RESET_PARENT" -eq 1 ] && return 1          # force re-bench
    has_json "$MODEL" && return 0                    # already source — skip
    return 1                                         # not yet benched → bench it
  fi

  # Sibling: inherit from parent if parent has JSON
  # when RESET_PARENT is on, only inherit from a parent that was
  # actually benched successfully THIS run (RESET_DONE set). A head that failed
  # its bisect/bench must not feed its stale record to siblings — copying it and
  # stamping a fresh propagated_date would make the failure invisible. Set a
  # signal the callers read to report the verdict; return 0 (handled/skip) so the
  # sibling is not benched against stale data.
  if [ "$RESET_PARENT" -eq 1 ] && [ "${RESET_DONE[$PARENT]:-0}" -ne 1 ]; then
    log "  $MODEL: NOT inherited — parent $PARENT was not benched successfully this run"
    INHERIT_PARENT_FAILED=1
    return 0
  fi
  if has_json "$PARENT"; then
    inherit_json "$PARENT" "$MODEL"
    inherit_remeasure "$PARENT" "$MODEL"
    return 0   # handled — skip
  fi

  # No parent JSON → behave as not-inherit
  return 1
}

# ── Shared infra: restart + log-marked OOM detection ───────
restart() {
  log "  Restarting $SERVICE..."
  ini_hash > "$INI_LOADED_MARK"
  cd "$ROOT" && docker compose restart "$SERVICE" || {
    log "  ERROR: docker compose restart failed"
    exit 1
  }
  # :8080's GET /v1/models merges both routers and answers while either is up,
  # so "it answered" is not enough: wait until it lists a preset of THIS
  # backend's models.ini, which only this router reports.
  local i
  for i in $(seq 1 30); do
    if curl -sf --max-time 3 http://localhost:8080/v1/models 2>/dev/null | INI=$INI python3 -c "
import json, os, re, sys
names = set(re.findall(r'(?m)^\[([^\]]+)\]', open(os.environ['INI']).read())) - {'*'}
ids = {e.get('id') for e in json.load(sys.stdin).get('data', [])}
sys.exit(0 if names & ids else 1)" 2>/dev/null; then
      log "  Model router ready (${i}x2s)"
      return 0
    fi
    sleep 2
  done
  log "  ERROR: $SERVICE did not become ready after restart"
  docker ps -a | grep "$SERVICE" || true
  docker logs --tail 20 $DOCKER_LOG 2>&1 || true
  exit 1
}

LOG_MARK=0
logmark() { LOG_MARK=$(docker logs $DOCKER_LOG 2>&1 | wc -l); }
oom_since_mark() {
  docker logs $DOCKER_LOG 2>&1 | tail -n +$((LOG_MARK + 1)) | grep -iE "$OMG_GREP" || true
}
oom_count_since_mark() { oom_since_mark | wc -l | tr -d ' '; }

# ── Cold-load stall watchdog ───────────────────────────────
# The router logs "proxy_reques: proxying request to model <model> on port <N>"
# ONLY after the model finishes loading and the request is being served.
# A hung cold-load (e.g. HF network fetch stalled) never emits this line.
# SERVED_GRACE = max seconds to wait for the proxy_reques line.
# base 180s + 40s per 64k ctx (the old 60s base was too tight for the largest
# saturation bodies — intermittent cold-load hangs on GLM 128K/198K heads that had
# served every prior probe). Set ctx-aware in each command via served_grace.
SERVED_GRACE=${SERVED_GRACE:-180}
served_grace() { echo $((180 + $1 / 65536 * 40)); }

# Wait for the router log to show our request being served (proxy_reques line).
# Takes the curl PID — if the curl has already exited (request completed, whether
# 200 or 500), return 0 immediately so the caller can parse the response. Only
# return 1 (hung) if the curl is STILL running and no proxy line appeared.
# If a load-crash marker (GGML_ASSERT, cudaMalloc, "failed to load") appears in the
# log before proxy_reques, kill curl and return 0 so the caller catches the OOM via
# oom_count_since_mark (rather than treating it as a retryable network stall).
# All logs → stderr (caller may capture stdout via $()).
# Served = the router logged forwarding this model's request (older builds:
# "proxy_reques: proxying request to model <name>") or the model's child started
# a task ("launch_slot_: ... processing task"; newer builds, e.g. Unsloth's
# b12588-mix, log no proxy line, which made every probe wait until its request
# had finished and sample an idle machine). After LOG_MARK only this request is
# in flight, so a child's task line is this request's.
wait_served() {
  local PID=$1
  local i
  for i in $(seq 1 $((SERVED_GRACE / 2))); do
    if ! kill -0 "$PID" 2>/dev/null; then return 0; fi
    # Check for model load-crash / OOM markers (intermittent crashes kill the
    # child server before SERVED_GRACE; we must catch them here, not after).
    if docker logs $DOCKER_LOG 2>&1 | tail -n +$((LOG_MARK + 1)) | grep -qiE "$OMG_GREP"; then
      kill "$PID" 2>/dev/null; wait "$PID" 2>/dev/null || true
      return 0
    fi
    if docker logs $DOCKER_LOG 2>&1 | tail -n +$((LOG_MARK + 1)) \
         | grep -qE "proxy_reques: proxying request to model $MODEL|launch_slot_: id +[0-9]+ \| task [0-9]+ \| processing task"; then
      return 0
    fi
    sleep 2
  done
  return 1
}

# Compute an adaptive curl timeout for a request that must fully generate
# max_tokens.  Assumes worst-case CPU decode ≈ 4 t/s with a 3x margin,
# clamped to [600, 7200] seconds.
adaptive_timeout() {
  local MAX_TOK=$1
  python3 -c "
t = $MAX_TOK / 4 * 3
t = max(600, min(7200, int(t)))
print(t)
"
}

# Fire a chat-completions POST from $1 (payload @file) to $2 (out), watching for
# the router's proxy_reques line. On a cold-load hang: kill curl, restart, retry
# once. Sets $FIRE_PID to the curl PID on success.
# Returns: 0 = served (curl still running — caller waits), 2 = STALL (hung after retry).
# All logs → stderr (safe inside $() captures).
FIRE_PID=""
fire_request() {
  local PAYLOAD=$1 OUT=$2 LABEL=$3 TIMEOUT=${4:-600}
  local ATTEMPT PID
  for ATTEMPT in 1 2 3; do
    logmark
    # X-Cortex-No-Slot-Cache: benches never save or restore a model's slot (a
    # restored cache would make prefill read too fast); every POST here sends it.
    curl -s --max-time "$TIMEOUT" -X POST http://localhost:8080/v1/chat/completions \
      -H 'Content-Type: application/json' -H 'X-Cortex-No-Slot-Cache: 1' -d @"$PAYLOAD" > "$OUT" 2>&1 &
    PID=$!
    if wait_served "$PID"; then
      FIRE_PID=$PID
      return 0
    fi
    kill "$PID" 2>/dev/null; wait "$PID" 2>/dev/null || true
    log "  $LABEL: cold-load hang (no proxy line in ${SERVED_GRACE}s) — retrying as attempt $((ATTEMPT+1))" >&2
    restart >&2
  done
  log "  $LABEL: STALL — model never served after restart+retry (network/HF fetch)" >&2
  FIRE_PID=""
  return 2
}

# ── Probe primitives ────────────────────────────────────────
tiny_probe() {
  log "  Probe started $(date +%H:%M:%S)..."
  python3 -c "
import json
payload = {'model':'$MODEL','messages':[{'role':'user','content':'Say hello'}],'max_tokens':8}
with open('/tmp/probe_payload.json','w') as f: json.dump(payload, f)
"
  fire_request /tmp/probe_payload.json /tmp/probe.json "tiny-probe"
  local RC=$?
  if [ "$RC" -eq 2 ]; then return 2; fi
  wait "$FIRE_PID" 2>/dev/null || true
  local OOM=$(oom_count_since_mark)
  if [ "$OOM" -gt 0 ]; then
    log "  OOM: $(oom_since_mark | head -1)"
    return 1
  fi
  python3 -c "import json; d=json.load(open('/tmp/probe.json')); exit(0 if 'choices' in d else 1)" 2>/dev/null
  return $?
}

# Measure chars-per-token ratio for this model (also warms the model up).
# Cached after the first successful measurement — reused across all phases/candidates.
CHARS_PER_TOK=0
measure_ratio() {
  # skip the probe if we already have a cached ratio
  if python3 -c "exit(0 if float($CHARS_PER_TOK) > 0 else 1)" 2>/dev/null; then
    return 0
  fi
  local MEASURE_CHARS=2000
  python3 -c "
import json
payload = {'model':'$MODEL','messages':[{'role':'user','content':('The history of computing is long and complex. '*30000)[:$MEASURE_CHARS]}],'max_tokens':1}
with open('/tmp/ratio_payload.json','w') as f: json.dump(payload, f)
"
  fire_request /tmp/ratio_payload.json /tmp/ratio_response.json "measure-ratio"
  local RC=$?
  if [ "$RC" -eq 2 ]; then return 2; fi
  wait "$FIRE_PID" 2>/dev/null || true
  local TOK=$(python3 -c "
import json
try:
    d = json.load(open('/tmp/ratio_response.json'))
    print(d.get('usage',{}).get('prompt_tokens',0))
except: print(0)
" 2>/dev/null || echo 0)
  if [ "$TOK" -gt 0 ] 2>/dev/null; then
    CHARS_PER_TOK=$(python3 -c "print('%.1f' % ($MEASURE_CHARS / $TOK))" 2>/dev/null || echo 0)
    log "  Measured ratio: $MEASURE_CHARS chars = $TOK tokens → ${CHARS_PER_TOK} chars/tok"
    return 0
  fi
  log "  Measure probe failed — using fallback heuristic"
  CHARS_PER_TOK=0
  return 1
}

saturation_test() {
  local CTX=$1
  local MAX_TOK=$(python3 -c "print(int($CTX * 0.5))")        # real saturation decode cap
  local MEASURE_TOK=1                                          # cheap sizing decode cap
  local TARGET=$(python3 -c "print(int($CTX * 0.99))")         # prefill goal = 99% of ctx
  local SAT_SIZE=$(python3 -c "print(int($CTX * 4.0))")        # deliberate overshoot
  local ATTEMPT=1
  local MAX_ATTEMPTS=15
  SAT_PREFILL_TPS=""                                           # global: captured prefill t/s (caller reads)
  local PREFILL_TPS_RAW=""
  log "  Saturation: prefill target ~${TARGET} tokens (99% ctx), overshoot start ~${SAT_SIZE} chars"

  # ---- Phase 1: sizing (max_tokens=1) — discover ratio, land near 99% ctx ----
  # Timeout must cover prefill of the overshoot prompt (~ctx tokens), not max_tokens=1.
  # Pre-fill of ctx tokens at ~60 t/s worst-case with 4x margin; floor 1200s, cap 14400s.
  local SAT_TIMEOUT=$(python3 -c "print(max(1200, min(14400, int($CTX / 60 * 4))))")
  while [ "$ATTEMPT" -le "$MAX_ATTEMPTS" ]; do
    python3 -c "
import json
filler = 'The history of computing is long and complex. '
SAT_SIZE = $SAT_SIZE
prompt = (filler * ((SAT_SIZE // len(filler)) + 1))[:SAT_SIZE]
payload = {'model':'$MODEL','messages':[{'role':'user','content':prompt}],'max_tokens':$MEASURE_TOK,'ignore_eos':True}
with open('/tmp/sat_payload.json','w') as f: json.dump(payload, f)
"
    fire_request /tmp/sat_payload.json /tmp/sat_response.json "sat-size" "$SAT_TIMEOUT"
    local RC=$?
    if [ "$RC" -eq 2 ]; then return 2; fi

    local WATCH=0
    while kill -0 $FIRE_PID 2>/dev/null; do
      if [ "$(oom_count_since_mark)" -gt 0 ]; then
        log "  Saturation: OOM detected — killing curl"
        kill $FIRE_PID 2>/dev/null
        break
      fi
      WATCH=$((WATCH + 1))
      [ $((WATCH % 30)) -eq 0 ] && log "    ...watchdog ${WATCH}x2s (request still running)"
      sleep 2
    done
    wait $FIRE_PID 2>/dev/null || true

    # Overshoot → rejected. Shrink and retry (fail fast, try again).
    if grep -q "exceeds the available context" /tmp/sat_response.json 2>/dev/null; then
      SAT_SIZE=$(python3 -c "print(int($SAT_SIZE * 0.9))")
      log "  Saturation: overshoot rejected (attempt $ATTEMPT) — shrinking to ~${SAT_SIZE} chars"
      ATTEMPT=$((ATTEMPT + 1))
      continue
    fi

    local OOM=$(oom_count_since_mark)
    if [ "$OOM" -gt 0 ]; then log "  Saturation: OOM"; return 1; fi

    # Capture prefill t/s ONLY from the first accepted sizing probe. The first
    # accepted request is from-scratch (no KV cache yet); later sizing probes and
    # Phase 2 reuse LCP cache and prefill only a delta (not representative).
    if [ -z "$SAT_PREFILL_TPS" ]; then
      PREFILL_TPS_RAW=$(docker logs $DOCKER_LOG 2>&1 | tail -n +$((LOG_MARK + 1)) \
        | grep "prompt eval time" | grep -oE "[0-9.]+ tokens per second" | awk '{print $1}')
      if [ -n "$PREFILL_TPS_RAW" ]; then
        SAT_PREFILL_TPS="$PREFILL_TPS_RAW"
      fi
    fi

    local PT CT
    read -r PT CT < <(python3 -c "
import json
d = json.load(open('/tmp/sat_response.json'))
if 'choices' in d:
    u = d.get('usage', {})
    print(u.get('prompt_tokens', 0) or 0, u.get('completion_tokens', 0) or 0)
else:
    print('FAIL')
" 2>/dev/null)
    if [ "$PT" = "FAIL" ] || [ -z "$PT" ]; then
      log "  Saturation: no valid response (model error / 500 / peg-native format)"
      return 3
    fi

    # Rescale toward 99% of ctx using the measured ratio; stop when already close.
    local NEW_SAT=$(python3 -c "print(int($SAT_SIZE * $TARGET / $PT))")
    log "  Saturation: measured prefill ${PT} (attempt $ATTEMPT) — rescaling to ${NEW_SAT} chars"
    if [ $((NEW_SAT - SAT_SIZE)) -lt $((SAT_SIZE / 50)) ] && [ $((NEW_SAT - SAT_SIZE)) -gt -$((SAT_SIZE / 50)) ]; then
      SAT_SIZE=$NEW_SAT
      break
    fi
    SAT_SIZE=$NEW_SAT
    ATTEMPT=$((ATTEMPT + 1))
  done

  # ---- Phase 2: real saturation (max_tokens=50% ctx) — ~99% prefill + ~1% decode ----
  # Decode-rate floor: if decode stays below 2 t/s for 3 consecutive 2s samples (~6s),
  # reject the batch. Catches pathological full-context decode collapse (seen on a 198k-ctx MoE).
  local DECODE_FLOOR=2  # t/s absolute minimum for usable decode
  local DECODE_FLOOR_SAMPLES=3  # consecutive samples below floor to trigger rejection
  # Stall detector: llama.cpp only logs its first n_gen at n_gen=100. A decode that is
  # collapsed-but-alive (e.g. 0.09 t/s) can take 15+ min to reach that, so the floor above
  # cannot fire promptly. Arm a stall timer once the DECODE task has launched (a
  # 'launch_slot_ ... processing task' MORE RECENT than the last 'prompt processing' line —
  # i.e. prefill done, generating now). If no n_gen appears within STALL_GRACE_SEC, reject.
  local STALL_GRACE_SEC=90
  local STALL_GRACE_SAMPLES=$((STALL_GRACE_SEC / 2))  # at 2s per watchdog tick
  python3 -c "
import json
filler = 'The history of computing is long and complex. '
SAT_SIZE = $SAT_SIZE
prompt = (filler * ((SAT_SIZE // len(filler)) + 1))[:SAT_SIZE]
payload = {'model':'$MODEL','messages':[{'role':'user','content':prompt}],'max_tokens':$MAX_TOK,'ignore_eos':True}
with open('/tmp/sat_payload.json','w') as f: json.dump(payload, f)
"
  fire_request /tmp/sat_payload.json /tmp/sat_response.json "saturation" "$(adaptive_timeout $MAX_TOK)"
  local RC=$?
  if [ "$RC" -eq 2 ]; then return 2; fi

  local WATCH=0 SLOW=0 REJECT=0
  local NGEN_SEEN=0 DECODE_ARMED=0 ARMED_WATCH=0
  local LAST_LINE_PP=0 LAST_LINE_LAUNCH=0 LAST_LINE_NGEN=0
  while kill -0 $FIRE_PID 2>/dev/null; do
    if [ "$(oom_count_since_mark)" -gt 0 ]; then
      log "  Saturation: OOM detected — killing curl"
      kill $FIRE_PID 2>/dev/null
      break
    fi
    # ---- Track decode-task launch vs prefill progress (for stall detector) ----
    # Window is cumulative (LOG_MARK fixed), so compare LINE NUMBERS within the window,
    # not mere presence. A 'launch_slot_ ... processing task' whose line number is NEWER
    # than the last 'prompt processing' line means prefill finished and the decode task
    # has begun (decode produces n_gen, not prompt-processing) → arm the stall timer.
    local WINDOW_LOGS
    WINDOW_LOGS=$(docker logs $DOCKER_LOG 2>&1 | tail -n +$((LOG_MARK + 1)))
    LAST_LINE_PP=$(echo "$WINDOW_LOGS" | grep -n "prompt processing" | tail -1 | cut -d: -f1) || true
    LAST_LINE_LAUNCH=$(echo "$WINDOW_LOGS" | grep -n "launch_slot_.*processing task" | tail -1 | cut -d: -f1) || true
    LAST_LINE_NGEN=$(echo "$WINDOW_LOGS" | grep -n "n_gen =" | tail -1 | cut -d: -f1) || true
    [ -n "$LAST_LINE_NGEN" ] && NGEN_SEEN=1
    # Arm when the decode task is active: its launch is the most recent event (newer than
    # the last prompt-processing line) and no n_gen has appeared yet.
    if [ "$NGEN_SEEN" -eq 0 ] && [ "$DECODE_ARMED" -eq 0 ] \
       && [ -n "$LAST_LINE_LAUNCH" ] \
       && [ "$LAST_LINE_LAUNCH" -gt "${LAST_LINE_PP:-0}" ] \
       && [ "$LAST_LINE_LAUNCH" -gt "${LAST_LINE_NGEN:-0}" ]; then
      DECODE_ARMED=1
      ARMED_WATCH=$WATCH
      log "  Saturation: decode task started, arming stall timer (${STALL_GRACE_SEC}s no-n_gen)"
    fi
    # Stall gate: decode armed but no n_gen within grace → reject.
    if [ "$DECODE_ARMED" -eq 1 ] && [ "$NGEN_SEEN" -eq 0 ] \
       && [ $((WATCH - ARMED_WATCH)) -ge "$STALL_GRACE_SAMPLES" ]; then
      log "  Saturation: decode stalled — no n_gen within ${STALL_GRACE_SEC}s of decode start; rejecting batch"
      kill $FIRE_PID 2>/dev/null
      REJECT=1; break
    fi
    # Decode-rate floor: parse latest tg from n_gen streaming lines (decode-only)
    local TG
    TG=$(echo "$WINDOW_LOGS" \
         | grep "n_gen = " | tail -1 | grep -oE "tg =\s*[0-9.]+" | awk '{print $3}') || true
    if [ -n "$TG" ] 2>/dev/null; then
      if python3 -c "exit(0 if $TG < $DECODE_FLOOR else 1)" 2>/dev/null; then
        SLOW=$((SLOW + 1))
        if [ "$SLOW" -ge "$DECODE_FLOOR_SAMPLES" ]; then
          log "  Saturation: decode too slow at full context (${TG} t/s < ${DECODE_FLOOR} floor) — rejecting batch"
          kill $FIRE_PID 2>/dev/null
          REJECT=1; break
        fi
      else
        SLOW=0
      fi
    fi
    WATCH=$((WATCH + 1))
    [ $((WATCH % 30)) -eq 0 ] && log "    ...watchdog ${WATCH}x2s (request still running)"
    sleep 2
  done
  wait $FIRE_PID 2>/dev/null || true

  local OOM=$(oom_count_since_mark)
  if [ "$OOM" -gt 0 ]; then log "  Saturation: OOM"; return 1; fi
  if [ "$REJECT" -eq 1 ]; then log "  Saturation: decode rejected (too slow or stalled) — batch not validated"; return 5; fi

  local PT CT
  read -r PT CT < <(python3 -c "
import json
d = json.load(open('/tmp/sat_response.json'))
if 'choices' in d:
    u = d.get('usage', {})
    print(u.get('prompt_tokens', 0) or 0, u.get('completion_tokens', 0) or 0)
else:
    print('FAIL')
" 2>/dev/null)
  if [ "$PT" = "FAIL" ] || [ -z "$PT" ]; then
    log "  Saturation: no valid response (model error / 500 / peg-native format)"
    return 3
  fi

  # Allow decode to land within a small epsilon of the ctx ceiling. Small-ctx models
  # (e.g. gemma-4-12b @ 16k) stop 0-4 tokens short of ctx at 99%-ctx prefill; that IS
  # full-context saturation. EPSILON masks that boundary noise without admitting a
  # genuinely short decode (which would be thousands short, not 8).
  local EPSILON=8
  if [ $((PT + CT)) -ge $((CTX - EPSILON)) ]; then
    log "  Saturation: PASS (prompt_tokens=${PT}, completion_tokens=${CT}, total=$((PT+CT)), ctx=${CTX}, prefill=${SAT_PREFILL_TPS} t/s)"
    return 0
  fi
  log "  Saturation: accepted but no compaction (pt=${PT}+ct=${CT} < ctx=${CTX})"
  return 4
}

long_decode_check() {
  local CTX=$(read_ctx)
  local DECODE_MAX=$(python3 -c "print(max(256, min(6000, $CTX - 64)))")
  log "  Long-decode: essay prompt, max_tokens=${DECODE_MAX}..."
  python3 -c "
import json
with open('/tmp/longdec_payload.json','w') as f:
    json.dump({'model':'$MODEL','messages':[{'role':'user','content':'Write a detailed essay explaining the history of computing.'}],'max_tokens':${DECODE_MAX},'ignore_eos':True}, f)
"
  fire_request /tmp/longdec_payload.json /tmp/longdec_response.json "long-decode" "$(adaptive_timeout $DECODE_MAX)"
  local RC=$?
  if [ "$RC" -eq 2 ]; then return 2; fi
  wait "$FIRE_PID" 2>/dev/null || true
  local OOM=$(oom_count_since_mark)
  if [ "$OOM" -gt 0 ]; then log "  Long-decode: OOM"; return 1; fi
  python3 -c "
import json; d=json.load(open('/tmp/longdec_response.json'))
if 'choices' in d:
    t=d.get('timings',{}); u=d.get('usage',{})
    print(f'  Long-decode: PASS (completion_tokens={u.get(\"completion_tokens\",\"?\")}, decode={t.get(\"predicted_per_second\",0):.1f} t/s)')
else: print('  Long-decode: FAIL'); exit(1)
" 2>/dev/null; return $?
}

# ── Decode-guarded prefill+decode probe ─────────────────────
# Measures both prefill and decode speed at the CURRENT batch.
# Prefill: 75%-ctx prompt, max_tokens=1 → prompt_per_second.
# Decode:  short-prompt 4000-token window → predicted_per_second, plus CPU% polling.
# Echoes "prefill_t_s|decode_t_s|avg_cpu" to stdout (all logs → stderr).
# Returns "0|0|0" on STALL/OOM (caller must reject the rung).
# Optional $2="prefill": skip decode entirely, return "prefill|0|0" (fast search probe).
decode_guarded_probe() {
  local CTX=$1
  local MODE=${2:-full}
  measure_ratio >&2 || true   # progress → stderr; stdout reserved for the result
  local PREFILL_CHARS=0
  if python3 -c "exit(0 if float($CHARS_PER_TOK) > 0 else 1)" 2>/dev/null; then
    PREFILL_CHARS=$(python3 -c "print(int($CTX * 0.75 * $CHARS_PER_TOK))")
  else
    PREFILL_CHARS=$(python3 -c "print(int($CTX * 0.75 * 4))")
  fi

  # Prefill probe (75% ctx, max_tokens=1)
  python3 -c "
import json
filler = 'The history of computing is long and complex. '
target_chars = $PREFILL_CHARS
prompt = (filler * ((target_chars // len(filler)) + 1))[:target_chars]
payload = {'model':'$MODEL','messages':[{'role':'user','content':prompt}],'max_tokens':1,'ignore_eos':True}
with open('/tmp/perf_prefill_payload.json','w') as f: json.dump(payload, f)
"
  fire_request /tmp/perf_prefill_payload.json /tmp/perf_prefill.json "measure-prefill"
  local RC=$?
  if [ "$RC" -eq 2 ]; then echo "0|0|0"; return 0; fi
  wait "$FIRE_PID" 2>/dev/null || true

  local PFC
  PFC=$(python3 -c "
import json
val = 0
try:
    d = json.load(open('/tmp/perf_prefill.json'))
    if 'choices' in d:
        val = d.get('timings', {}).get('prompt_per_second', 0) or 0
except Exception:
    pass
print(f'{val:.1f}')
" 2>/dev/null | tail -1)

  # Prefill-only mode: skip decode, return immediately
  if [ "$MODE" = "prefill" ]; then
    echo "${PFC}|0|0"
    return 0
  fi

  # Decode probe (short prompt, clamped decode window) — poll CPU during it
  # for GPU-residency classification
  local DECODE_MAX=$(python3 -c "print(max(256, min(4000, $CTX - 64)))")
  python3 -c "
import json
payload = {'model':'$MODEL','messages':[{'role':'user','content':'Explain the history of computing in detail.'}],'max_tokens':${DECODE_MAX},'ignore_eos':True}
with open('/tmp/perf_decode_payload.json','w') as f: json.dump(payload, f)
"
  fire_request /tmp/perf_decode_payload.json /tmp/perf_decode.json "measure-decode" "$(adaptive_timeout $DECODE_MAX)"
  local DEC_RC=$?
  if [ "$DEC_RC" -eq 2 ]; then echo "0|0|0"; return 0; fi
  local DEC_PID=$FIRE_PID
  local CPU_SAMPLES=()
  for i in $(seq 1 40); do
    local TOP CPU
    TOP=$(llama_top)
    CPU=$(echo "$TOP" | awk '{print $9}' 2>/dev/null || echo "0")
    [ -n "$CPU" ] && [ "$CPU" != "0.0" ] && CPU_SAMPLES+=("$CPU")
    if ! kill -0 $DEC_PID 2>/dev/null; then break; fi
    sleep 2
  done
  wait $DEC_PID 2>/dev/null || true

  # Avg CPU (skip first sample = warmup), min 2 samples
  local CPU_SUM=0 CPU_CNT=0 AVG_CPU=0
  for idx in $(seq 1 $((${#CPU_SAMPLES[@]} - 1))); do
    [ -z "${CPU_SAMPLES[$idx]:-}" ] && continue
    CPU_SUM=$(echo "$CPU_SUM + ${CPU_SAMPLES[$idx]}" | bc 2>/dev/null || echo 0)
    CPU_CNT=$((CPU_CNT + 1))
  done
  [ "$CPU_CNT" -gt 0 ] && AVG_CPU=$(echo "scale=1; $CPU_SUM / $CPU_CNT" | bc)

  python3 -c "
import json
def ts(path, key):
    try:
        d = json.load(open(path))
        if 'choices' in d:
            return d.get('timings', {}).get(key, 0)
    except Exception: pass
    return 0
p = ts('/tmp/perf_prefill.json', 'prompt_per_second')
d = ts('/tmp/perf_decode.json', 'predicted_per_second')
print(f'{p:.1f}|{d:.1f}|${AVG_CPU:-0}')
"
}

# Fast GPU/CPU residency classification. Unlike decode_guarded_probe, this only needs a
# BINARY verdict (GPU vs CPU-spill), so it skips the prefill probe and kills the
# decode curl as soon as the signal is provable — no full 4000-token wait.
#
# Classification rule (single llama-s process %):
#   cpu > 200  → CPU spillover (all cores pegged ~900-2800%) — regardless of GPU
#   gpu_util > GPU_ACTIVE_PCT AND cpu < GPU_CPU_MAX → GPU-resident (model active on GPU)
#   GPU_CPU_MAX is 150, not 100: gemma-class decode idles one core at 100-105%, so a
#   <100 threshold never early-kills and the probe runs its full 40-sample window.
#   A real draft spill measures 270-1600%, so <150 + GPU is still safe.
#   150-200% is noise/AMBIGUOUS — not proven GPU, not proven CPU (never forced).
# Echoes one of: GPU | CPU | AMBIGUOUS
GPU_ACTIVE_PCT=25
GPU_CPU_MAX=150           # cpu < this + GPU active => GPU-resident
RESID_MIN_FLOOR_SAMPLES=10   # 20s @2s before early-kill verdicts are allowed (belt-and-suspenders)

# The busiest llama-server line of one `top` frame (several routers and the model
# child all match). Sort, width and locale are fixed so the %CPU column read as
# field 9 does not depend on a toprc, COLUMNS or LC_NUMERIC.
llama_top() { LC_ALL=C top -bn1 -w 512 -o %CPU 2>/dev/null | grep llama-s | head -n1 || true; }

# ── Binary placement classifier ─────────
# One classifier shared by residency_probe, decode_sample and cmd_bench so the
# published record never says AMBIGUOUS. A GPU-resident llama.cpp keeps exactly
# one host thread busy feeding the GPU, so its process CPU sits at ~100% and
# wobbles to 105-110; that is not compute on the CPU. GPU utilisation is direct
# evidence of where the matrix work runs, so it decides the 150-200% band.
# Echoes one of: GPU | CPU (never AMBIGUOUS).
classify_placement() {
  local AVG_CPU=$1 AVG_GPU=$2
  if python3 -c "exit(0 if float('$AVG_CPU') > 200 else 1)" 2>/dev/null; then
    echo "CPU"; return 0
  fi
  if python3 -c "exit(0 if float('$AVG_CPU') < $GPU_CPU_MAX else 1)" 2>/dev/null \
     && python3 -c "exit(0 if float('$AVG_GPU') > $GPU_ACTIVE_PCT else 1)" 2>/dev/null; then
    echo "GPU"; return 0
  fi
  # 150-200% CPU: decide by the GPU — busy means a host thread plus sampling (GPU);
  # idle means the compute is on the CPU.
  if python3 -c "exit(0 if float('$AVG_GPU') > $GPU_ACTIVE_PCT else 1)" 2>/dev/null; then
    echo "GPU"
  else
    echo "CPU"
  fi
  return 0
}

# A probe that ends without a single CPU or GPU reading measured nothing, and
# must not be classified: 0%/0% reads as CPU, and a false CPU at rung 256 turns
# residency off for a whole bisect (swift-1.5 2026-10-25: "avg cpu 0%, avg gpu
# 0%" on a model decoding at GPU speed). Re-measure once, then report STALL, which
# every caller already treats as "placement unknown" (abort, ini restored).
residency_probe() {
  local V
  V=$(residency_probe_once)
  if [ "$V" = "NOSAMPLE" ]; then
    log "  residency: no CPU or GPU reading — measuring again" >&2
    V=$(residency_probe_once)
    if [ "$V" = "NOSAMPLE" ]; then
      log "  residency: still no reading — STALL (placement unknown, not CPU)" >&2
      V="STALL"
    fi
  fi
  echo "$V"
}

residency_probe_once() {
  # stdout is reserved for the single verdict (GPU|CPU|STALL|NOSAMPLE); all progress
  # logs go to stderr so command-substitution captures stay clean.
  local CTX=$(read_ctx)
  local DECODE_MAX=$(python3 -c "print(max(256, min(4000, $CTX - 64)))")
  python3 -c "
import json
# stream:true so llama.cpp aborts generation when residency kills the curl early
# (a non-streaming client disconnect is only noticed on the next server write,
# leaving the slot decoding the remaining tokens and stalling the next request).
payload = {'model':'$MODEL','messages':[{'role':'user','content':'Explain the history of computing in detail.'}],'max_tokens':${DECODE_MAX},'ignore_eos':True,'stream':True}
with open('/tmp/resid_payload.json','w') as f: json.dump(payload, f)
"
  fire_request /tmp/resid_payload.json /tmp/resid_response.json "residency" "$(adaptive_timeout $DECODE_MAX)"
  local RC=$?
  if [ "$RC" -eq 2 ]; then
    log "  residency: STALL — model never served (network/HF fetch)" >&2
    echo "STALL"; return 0
  fi
  local R_PID=$FIRE_PID

  local R_CPU_SUM=0 R_CPU_CNT=0 R_GPU_SUM=0 R_GPU_CNT=0 R_GPU_SEEN=0
  local R_CPU=0 R_GPU=0 R_TEMP=0 R_CPU_CONSEC=0 R_GPU_CONSEC=0
  local R_POLLS=0 R_DIAG=0 R_SEEN_BEFORE
  local i
  for i in $(seq 1 40); do
    R_POLLS=$i
    local TOP STATS
    R_SEEN_BEFORE=$((R_CPU_CNT + R_GPU_CNT))
    TOP=$(llama_top)
    R_CPU=$(echo "$TOP" | awk '{print $9}' 2>/dev/null || echo "0")
    STATS=$(nvidia-smi --query-gpu=utilization.gpu,temperature.gpu --format=csv,noheader,nounits 2>/dev/null)
    R_GPU=$(echo "$STATS" | cut -d',' -f1 | tr -d ' ')
    R_TEMP=$(echo "$STATS" | cut -d',' -f2 | tr -d ' ')

    [ -n "$R_CPU" ] && [ "$R_CPU" != "0.0" ] && { R_CPU_SUM=$(echo "$R_CPU_SUM + $R_CPU" | bc 2>/dev/null || echo 0); R_CPU_CNT=$((R_CPU_CNT + 1)); }
    [ -n "$R_GPU" ] && [ "$R_GPU" != "0" ] && { R_GPU_SUM=$(echo "$R_GPU_SUM + $R_GPU" | bc 2>/dev/null || echo 0); R_GPU_CNT=$((R_GPU_CNT + 1)); }
    { [ -n "$R_GPU" ] && [ "$R_GPU" -gt "$GPU_ACTIVE_PCT" ] 2>/dev/null; } && R_GPU_SEEN=1
    # Raw lines of polls that counted nothing (first 5), so a failing run shows
    # which reading was empty and whether the request was still running.
    if [ $((R_CPU_CNT + R_GPU_CNT)) -eq "$R_SEEN_BEFORE" ] && [ "$R_DIAG" -lt 5 ]; then
      R_DIAG=$((R_DIAG + 1))
      log "  residency: poll $i counted nothing — request $(kill -0 $R_PID 2>/dev/null && echo running || echo ended) | top: [${TOP:-none}] | nvidia-smi: [${STATS:-none}]" >&2
    fi

    # CPU-spill: definitive regardless of GPU (only all-cores >200% proves it)
    if [ "$(echo "$R_CPU > 200" | bc -l)" = "1" ]; then
      R_CPU_CONSEC=$((R_CPU_CONSEC + 1)); R_GPU_CONSEC=0
    elif [ "$(echo "$R_CPU < $GPU_CPU_MAX" | bc -l)" = "1" ] && [ "$R_GPU" -gt "$GPU_ACTIVE_PCT" ] 2>/dev/null; then
      R_GPU_CONSEC=$((R_GPU_CONSEC + 1)); R_CPU_CONSEC=0
    else
      # 100-200% is noise — reset both, keep polling
      R_CPU_CONSEC=0; R_GPU_CONSEC=0
    fi

    if [ "$i" -ge "$RESID_MIN_FLOOR_SAMPLES" ]; then
      if [ "$R_CPU_CONSEC" -ge 3 ]; then
        kill $R_PID 2>/dev/null
        wait $R_PID 2>/dev/null || true
        log "  residency: CPU (cpu ${R_CPU}%) — killed early" >&2
        echo "CPU"; return 0
      fi
      if [ "$R_GPU_CONSEC" -ge 3 ]; then
        kill $R_PID 2>/dev/null
        wait $R_PID 2>/dev/null || true
        log "  residency: GPU (cpu ${R_CPU}%, gpu ${R_GPU}%, temp ${R_TEMP}C) — killed early" >&2
        echo "GPU"; return 0
      fi
    fi

    if ! kill -0 $R_PID 2>/dev/null; then break; fi
    sleep 2
  done
  wait $R_PID 2>/dev/null || true

  if [ "$R_CPU_CNT" -eq 0 ] && [ "$R_GPU_CNT" -eq 0 ]; then
    log "  residency: no reading in $R_POLLS poll(s)" >&2
    echo "NOSAMPLE"; return 0
  fi

  # Fallback: classify from the full window averages via the shared binary
  # classifier — never AMBIGUOUS.
  local R_AVG=0 R_GAVG=0
  [ "$R_CPU_CNT" -gt 0 ] && R_AVG=$(echo "scale=1; $R_CPU_SUM / $R_CPU_CNT" | bc)
  [ "$R_GPU_CNT" -gt 0 ] && R_GAVG=$(echo "scale=1; $R_GPU_SUM / $R_GPU_CNT" | bc)
  local R_PL
  R_PL=$(classify_placement "$R_AVG" "$R_GAVG")
  log "  residency: $R_PL (avg cpu ${R_AVG}%, avg gpu ${R_GAVG}%)" >&2
  echo "$R_PL"; return 0
}

# Find the largest GPU-resident batch when the ceiling is CPU-spilled (e.g. a
# 9B that fits 16384 OOM-wise but only runs 100% GPU at 2048). Ladders up from
# 2048 (doubling) via fast residency probes, then bisects on residency at the
# GPU/CPU boundary. Echoes the largest GPU-resident batch. stdout is reserved for
# the numeric result — all progress (set_batch/restart/log) goes to stderr.
residency_descend() {
  local UPPER=$1   # the OOM-validated ceiling to stay below
  local LO=0 HI=$UPPER B R MID
  # Probe the realistic floor (2048): if GPU, ladder up; if CPU-spilled, ladder down.
  set_batch 2048 >&2; restart >&2
  R=$(residency_probe)
  if [ "$R" = "STALL" ]; then
    log "  residency descend: STALL — model can't cold-load (network/HF fetch)" >&2
    return 2
  fi
  if [ "$R" = "GPU" ]; then
    LO=2048
    B=2048
    while [ $((B * 2)) -lt "$HI" ]; do
      B=$((B * 2))
      set_batch "$B" >&2; restart >&2
      R=$(residency_probe)
      if [ "$R" = "STALL" ]; then
        log "  residency descend: STALL at $B — model can't cold-load" >&2
        return 2
      fi
      if [ "$R" = "GPU" ]; then LO=$B
      else HI=$B; break; fi
    done
  else
    # 2048 spilled — halve down until a GPU-resident batch is found
    HI=2048
    B=1024
    while [ "$B" -ge 64 ]; do
      set_batch "$B" >&2; restart >&2
      R=$(residency_probe)
      if [ "$R" = "STALL" ]; then
        log "  residency descend: STALL at $B — model can't cold-load" >&2
        return 2
      fi
      if [ "$R" = "GPU" ]; then LO=$B; break
      else HI=$B; B=$((B / 2 / 64 * 64)); fi
    done
  fi
  if [ "$LO" -eq 0 ]; then
    log "  ERROR: no GPU-resident batch found below $UPPER — using ceiling" >&2
    set_batch "$UPPER" >&2
    echo "$UPPER"; return 0
  fi
  # Bisect on residency between LO (GPU) and HI (CPU/OOM), gap <= 64
  while [ $((HI - LO)) -gt 64 ]; do
    MID=$(((LO + HI) / 2)); MID=$((MID / 64 * 64))
    [ "$MID" -le "$LO" ] && MID=$((LO + 64))
    [ "$MID" -ge "$HI" ] && MID=$((HI - 64))
    set_batch "$MID" >&2; restart >&2
    R=$(residency_probe)
    if [ "$R" = "GPU" ]; then LO=$MID; else HI=$MID; fi
  done
  log "  Largest GPU-resident batch: $LO" >&2
  set_batch "$LO" >&2
  echo "$LO"
}

# ── Short prefill t/s probe (fast, no saturation) ──────────
# Sends a moderate ~8K-token prefill (max_tokens=1, no decode), waits for the request
# to complete, then parses the STREAMING "prompt processing" lines from the llama-cpp
# log (from LOG_MARK forward). Averages the t/s values from the non-warm-up lines.
# Warm-up: fires an untimed probe first to clear the cold-load, then times the second.
# Echoes prefill_t_s to stdout. Logs progress to stderr.
prefill_probe() {
  local CTX=${1:-65536}
  local PROBE_CHARS=$((CTX * 4))  # ~1 char/token worst case; shrink loop handles overshoot
  [ "$PROBE_CHARS" -lt "$CTX" ] && PROBE_CHARS=$CTX     # floor first (ctx-based)
  [ "$PROBE_CHARS" -gt 32000 ] && PROBE_CHARS=32000      # cap wins (keeps probe cheap)
  local MAX_ATTEMPTS=15 ATTEMPT=0

  while [ "$ATTEMPT" -lt "$MAX_ATTEMPTS" ]; do
    ATTEMPT=$((ATTEMPT + 1))
    # Build prompt sized to PROBE_CHARS (ctx-proportional, no chars_per_tok dependency)
    python3 -c "
import json
filler = 'The history of computing is long and complex. '
n = $PROBE_CHARS
prompt = (filler * ((n // len(filler)) + 1))[:n]
payload = {'model':'$MODEL','messages':[{'role':'user','content':prompt}],'max_tokens':1,'ignore_eos':True}
with open('/tmp/pp_timed.json','w') as f: json.dump(payload, f)
"
    fire_request /tmp/pp_timed.json /tmp/pp_out.json "prefill-probe" "$(adaptive_timeout 1)"
    local RC=$?
    if [ "$RC" -eq 2 ]; then echo "0"; return 0; fi

    local WATCH=0
    while kill -0 $FIRE_PID 2>/dev/null; do
      if [ "$(oom_count_since_mark)" -gt 0 ]; then kill $FIRE_PID 2>/dev/null; break; fi
      WATCH=$((WATCH + 1))
      [ $((WATCH % 10)) -eq 0 ] && log "    prefill-probe: still running (${WATCH}x2s)" >&2
      sleep 2
    done
    wait $FIRE_PID 2>/dev/null || true

    # Overflow → shrink and retry (mirrors saturation_test :647-650)
    if grep -q "exceeds the available context" /tmp/pp_out.json 2>/dev/null; then
      PROBE_CHARS=$((PROBE_CHARS * 9 / 10))
      [ "$PROBE_CHARS" -lt "$CTX" ] && PROBE_CHARS=$CTX
      [ "$PROBE_CHARS" -gt 32000 ] && PROBE_CHARS=32000
      log "    prefill-probe: overflow rejected (attempt $ATTEMPT) — shrinking to ${PROBE_CHARS} chars" >&2
      continue
    fi

    local OOM=$(oom_count_since_mark)
    if [ "$OOM" -gt 0 ]; then echo "0"; return 0; fi

    # Parse the "prompt eval time" summary line from LOG_MARK forward.
    local PPMATCH
    PPMATCH=$(docker logs $DOCKER_LOG 2>&1 | tail -n +$((LOG_MARK + 1)) \
      | grep "prompt eval time" | tail -1 \
      | grep -oE '[0-9]+\.?[0-9]* tokens per second' | awk '{print $1}')
    if [ -n "$PPMATCH" ] && [ "$PPMATCH" != "0" ]; then
      log "  prefill-probe: ${PPMATCH} t/s (${PROBE_CHARS} chars)" >&2
      echo "$PPMATCH"
      return 0
    fi
    # Parse failed — no useful data, don't retry (model served but output unreadable)
    echo "0"
    return 0
  done
  echo "0"
}

# ── CPU-compute saturation sweep (find fastest prefill batch) ──
# Doubling ladder from 256, each rung measured via short prefill_probe.
# Golden-section refinement to 64 granularity finds the true fastest batch
# (which may sit between doubling rung siblings). Outputs "BATCH|TPS" to stdout.
# Then confirms winner via full saturation_test (99% ctx). Progress → stderr.
cpu_saturation_sweep() {
  local CTX=$1
  local BATCH_CAP=$(( CTX < MAX_BATCH ? CTX : MAX_BATCH ))
  local PTS=/tmp/cpu_sweep_points.txt
  : > "$PTS"

  # Test a single batch via SHORT prefill probe (fast, no saturation).
  # Warm-up is inside prefill_probe (untimed first request, then timed).
  # Classifies failures externally: prefill_probe returns "0" on both OOM and
  # network-stall; check oom_count_since_mark to distinguish.
  # Echoes: numeric t/s on success, "OOM" or "STALL" on failure.
  # Only appends to $PTS on genuine success (avoids polluting golden-section).
  test_rung() {
    local TB=$1
    set_batch "$TB" >&2; restart >&2
    local TPS
    TPS=$(prefill_probe "$CTX")
    if [ "$TPS" = "0" ]; then
      if [ "$(oom_count_since_mark)" -gt 0 ]; then
        log "  batch=$TB: OOM (short probe)" >&2
        echo "OOM"
      else
        log "  batch=$TB: STALL (short probe)" >&2
        echo "STALL"
      fi
      return 0
    fi
    log "  batch=$TB: prefill=${TPS} t/s (short probe)" >&2
    echo "$TB $TPS" >> "$PTS"
    echo "$TPS"
  }

  log "=== CPU SATURATION SWEEP (ctx=$CTX) ===" >&2

  # ── Phase 1: doubling ladder, peak-anchored bracket ──
  log "  Ladder: doubling from 256..." >&2
  local B=256 BEST_TPS=0 BEST_BATCH=256 DESC=0 STOP=0
  while [ "$B" -le "$BATCH_CAP" ]; do
    log "  Testing batch=$B..." >&2
    local TPS
    TPS=$(test_rung "$B")
    if [ "$TPS" = "STALL" ]; then log "  STALL — aborting sweep" >&2; break; fi
    if [ "$TPS" = "OOM" ]; then
      log "  OOM at batch=$B — can't use this level" >&2
      break
    fi
    if python3 -c "exit(0 if $TPS > $BEST_TPS else 1)" 2>/dev/null; then
      BEST_TPS=$TPS; BEST_BATCH=$B
    fi
    # Descending side confirmed: count consecutive rungs strictly above the peak
    # that are BELOW the best t/s. Two in a row → past the peak (noise-tolerant).
    if [ "$B" -gt "$BEST_BATCH" ] 2>/dev/null \
       && python3 -c "exit(0 if $TPS < $BEST_TPS else 1)" 2>/dev/null; then
      DESC=$((DESC + 1))
      if [ "$DESC" -ge 2 ]; then
        log "  Descending side confirmed past peak batch=$BEST_BATCH (${BEST_TPS} t/s)" >&2
        STOP=1; break
      fi
    else
      DESC=0
    fi
    B=$((B * 2))
  done

  # If we never crossed the peak (monotonic rise to ctx/OOM), best is at the top.
  # Skip golden-section refinement (nothing to refine), but still confirm via saturation.
  if [ "$STOP" -eq 0 ]; then
    log "  No descent seen — peak is at the tested edge. Best: batch=$BEST_BATCH (${BEST_TPS} t/s)" >&2
    set_batch "$BEST_BATCH" >&2
  else
  # Reconstruct bracket: LO = largest tested rung below the peak, HI = smallest
  # tested rung above the peak. The true max lives somewhere in [LO, HI].
  local LO HI
  read -r LO HI < <(python3 -c "
pts = []
with open('$PTS') as f:
    for line in f:
        b, t = line.split(); pts.append((int(b), float(t)))
pts.sort()
peak = $BEST_BATCH
lo = hi = None
for b, t in pts:
    if b < peak: lo = b
    elif b == peak: continue
    elif b > peak and hi is None: hi = b
# default edges if peak is at an endpoint
if lo is None: lo = 256
if hi is None:
    # no tested rung above peak — use next doubling rung or cap
    hi = min($BATCH_CAP, peak * 2)
print(lo, hi)
" 2>/dev/null || echo "256 $BATCH_CAP")
  [ -z "$LO" ] && LO=256
  [ -z "$HI" ] && HI=$BATCH_CAP
  log "  Peak=$BEST_BATCH (${BEST_TPS} t/s) → golden-section bracket [$LO, $HI]" >&2

  # ── Phase 2: golden-section max-search, granularity=64 ──
  # Each step reuses one interior point → at most 1 NEW saturation per iteration.
  # Points already measured (in $PTS) are reused, never re-saturated.
  local A B2 A_MEAS B2_MEAS
  # helper: return stored tps if $1 already in $PTS, else "" (means "measure it")
  lookup_tps() {
    awk -v b="$1" '$1==b{print $2; exit}' "$PTS" 2>/dev/null
  }

  while [ $((HI - LO)) -gt 64 ]; do
    # Round interior points to 64-multiples, clamped strictly inside (LO, HI).
    B2=$((HI - (HI - LO) * 382 / 1000)); B2=$((B2 / 64 * 64))
    A=$((LO + (HI - LO) * 382 / 1000)); A=$((A / 64 * 64))
    [ "$A" -le "$LO" ] && A=$((LO + 64))
    [ "$B2" -ge "$HI" ] && B2=$((HI - 64))
    [ "$B2" -le "$A" ] && B2=$((A + 64))

    # If both interior points are already measured and the bracket can't admit a
    # new 64-granularity point, we've reached the limit of resolution — stop.
    A_MEAS=$(lookup_tps "$A")
    B2_MEAS=$(lookup_tps "$B2")
    if [ -n "$A_MEAS" ] && [ -n "$B2_MEAS" ]; then
      log "  No new 64-granularity point between $LO and $HI — stopping golden-section" >&2
      break
    fi

    # Measure whichever interior point(s) are not yet in $PTS.
    if [ -z "$A_MEAS" ]; then
      log "  Golden: testing A=$A (lo=$LO, hi=$HI)..." >&2
      A_MEAS=$(test_rung "$A")
      [ "$A_MEAS" = "STALL" ] && { log "  STALL — aborting sweep" >&2; break; }
    else
      log "  Golden: reuse A=$A (${A_MEAS} t/s, already measured)" >&2
    fi
    if [ -z "$B2_MEAS" ]; then
      log "  Golden: testing B2=$B2 (lo=$LO, hi=$HI)..." >&2
      B2_MEAS=$(test_rung "$B2")
      [ "$B2_MEAS" = "STALL" ] && { log "  STALL — aborting sweep" >&2; break; }
    else
      log "  Golden: reuse B2=$B2 (${B2_MEAS} t/s, already measured)" >&2
    fi

    # OOM interior points count as -inf (never a max).
    A_MEAS=$(python3 -c "print('$A_MEAS')" 2>/dev/null); [ "$A_MEAS" = "OOM" ] && A_MEAS=-1
    B2_MEAS=$(python3 -c "print('$B2_MEAS')" 2>/dev/null); [ "$B2_MEAS" = "OOM" ] && B2_MEAS=-1

    # Update overall best from these two candidates (never count -inf/OOM).
    if [ "$A_MEAS" != "-1" ] 2>/dev/null && python3 -c "exit(0 if $A_MEAS > $BEST_TPS else 1)" 2>/dev/null; then
      BEST_TPS=$A_MEAS; BEST_BATCH=$A
    fi
    if [ "$B2_MEAS" != "-1" ] 2>/dev/null && python3 -c "exit(0 if $B2_MEAS > $BEST_TPS else 1)" 2>/dev/null; then
      BEST_TPS=$B2_MEAS; BEST_BATCH=$B2
    fi

    # Narrow toward the higher-t/s side (golden-section rule).
    if python3 -c "exit(0 if $A_MEAS > $B2_MEAS else 1)" 2>/dev/null; then
      HI=$B2
    else
      LO=$A
    fi
    [ $((HI - LO)) -le 64 ] && break
  done
  fi  # STOP=1 (golden-section done)

  # ── Confirm: run saturation_test on the top-ranked candidates (99% ctx) ──
  log "  Short-probe sweep done. Top-ranked candidates:" >&2
  python3 -c "
data = []
with open('$PTS') as f:
    for line in f: data.append((int(line.split()[0]), float(line.split()[1])))
data.sort(key=lambda x: -x[1])
for b, t in data[:5]: print(f'    batch={b}  prefill={t} t/s')
" >&2 2>/dev/null

  local CONFIRM_BATCH CONFIRM_TPS CONFIRM_FOUND=0
  while read CONFIRM_BATCH CONFIRM_TPS; do
    log "  Confirm: saturation_test at batch=$CONFIRM_BATCH..." >&2
    set_batch "$CONFIRM_BATCH" >&2; restart >&2
    local C_RC=0
    saturation_test "$CTX" >&2 || C_RC=$?
    if [ "$C_RC" -eq 0 ]; then
      log "  Confirm PASS at batch=$CONFIRM_BATCH (${CONFIRM_TPS} t/s)" >&2
      CONFIRM_FOUND=1; break
    elif [ "$C_RC" -eq 2 ]; then
      log "  STALL during confirm — aborting" >&2; break
    else
      log "  Confirm FAIL at batch=$CONFIRM_BATCH" >&2
    fi
  done < <(python3 -c "
data = []
with open('$PTS') as f:
    for line in f: data.append((int(line.split()[0]), float(line.split()[1])))
data.sort(key=lambda x: -x[1])
for b, t in data[:3]: print(b, t)
")

  if [ "$CONFIRM_FOUND" -eq 1 ]; then
    echo "$CONFIRM_BATCH|$CONFIRM_TPS|${SAT_PREFILL_TPS:-}"
  else
    log "  All top candidates failed confirm — keeping fastest (best-effort): batch=$BEST_BATCH (${BEST_TPS} t/s)" >&2
    set_batch "$BEST_BATCH" >&2
    echo "$BEST_BATCH|$BEST_TPS|${SAT_PREFILL_TPS:-}"
  fi
}

# ── GPU saturation sweep (decode-guarded fastest prefill) ──
# Doubling ladder from 256 → $CEILING, each rung measured via prefill_only_probe
# (75%-ctx prefill, max_tokens=1 — fast, no decode). Golden-section refinement to 64
# granularity finds the true fastest prefill batch. Then a SHORTLIST decode gate runs
# the full 4000-token decode on the top-5 prefill candidates only, rejecting any whose
# decode t/s < 90% of the best decode seen (catches CPU/draft spill on the actual
# winners). This keeps the same gate semantics while cutting full-decode probes from
# ~13-16 per model to ~5 (the shortlist).
# Outputs "BATCH|PREFILL_TPS" to stdout. Confirms winner via saturation_test.
gpu_saturation_sweep() {
  local CTX=$1 CEILING=$2
  local PTS=/tmp/gpu_sweep_points.txt   # batch prefill (2 cols — search is prefill-only)
  : > "$PTS"
  local DECODE_GATE_FACTOR=0.9
  local SHORTLIST_SIZE=5

  # ── test_rung: prefill-only probe (fast, no decode) ──
  test_rung() {
    local TB=$1
    set_batch "$TB" >&2; restart >&2
    local RESULT
    RESULT=$(decode_guarded_probe "$CTX" prefill)
    local PFC
    PFC=$(echo "$RESULT" | cut -d'|' -f1)
    if [ "$PFC" = "0" ]; then
      local RC_OOM
      RC_OOM=$(oom_count_since_mark)
      if [ "$RC_OOM" -gt 0 ]; then
        log "  batch=$TB: OOM" >&2
        echo "OOM"
      else
        log "  batch=$TB: STALL" >&2
        echo "STALL"
      fi
      return 0
    fi
    log "  batch=$TB: prefill=${PFC} t/s (search probe)" >&2
    echo "$TB $PFC" >> "$PTS"
    echo "$PFC"
  }

  log "=== GPU SATURATION SWEEP (ctx=$CTX, ceiling=$CEILING, decode gate=${DECODE_GATE_FACTOR}×, shortlist=$SHORTLIST_SIZE) ===" >&2

  # ── Ceiling below ladder floor: use ceiling directly (already OOM-validated upstream) ──
  if [ "$CEILING" -lt 256 ]; then
    log "  Ceiling $CEILING < 256 — probing ceiling directly (already OOM-validated upstream)" >&2
    set_batch "$CEILING" >&2; restart >&2
    local G_PRE
    G_PRE=$(decode_guarded_probe "$CTX" | cut -d'|' -f1)
    echo "$CEILING|${G_PRE:-0}|"   # no saturation_test on this path — leave prefill field empty
    return 0
  fi

  # ── Phase 1: doubling ladder (prefill-only, fast) ──
  log "  Ladder: doubling from 256..." >&2
  local B=256 BEST_TPS=0 BEST_BATCH=256 DESC=0 STOP=0
  while [ "$B" -le "$CEILING" ]; do
    log "  Testing batch=$B..." >&2
    local TPS
    TPS=$(test_rung "$B")
    if [ "$TPS" = "STALL" ]; then log "  STALL — aborting sweep" >&2; break; fi
    if [ "$TPS" = "OOM" ]; then log "  OOM at batch=$B — can't use this level" >&2; break; fi
    if python3 -c "exit(0 if $TPS > $BEST_TPS else 1)" 2>/dev/null; then
      BEST_TPS=$TPS; BEST_BATCH=$B
    fi
    if [ "$B" -gt "$BEST_BATCH" ] 2>/dev/null \
       && python3 -c "exit(0 if $TPS < $BEST_TPS else 1)" 2>/dev/null; then
      DESC=$((DESC + 1))
      if [ "$DESC" -ge 2 ]; then
        log "  Descending side confirmed past peak batch=$BEST_BATCH (${BEST_TPS} t/s)" >&2
        STOP=1; break
      fi
    else
      DESC=0
    fi
    B=$((B * 2))
  done

  if [ "$STOP" -eq 0 ]; then
    log "  No descent seen — peak at tested edge. Best: batch=$BEST_BATCH (${BEST_TPS} t/s)" >&2
  fi

  # ── Phase 2: golden-section max-search on prefill (pure prefill optimization) ──
  local LO HI
  read -r LO HI < <(python3 -c "
pts = []
with open('$PTS') as f:
    for line in f:
        b, p = line.split()[:2]
        pts.append((int(b), float(p)))
pts.sort()
peak = $BEST_BATCH
lo = hi = None
for b, p in pts:
    if b < peak: lo = b
    elif b == peak: continue
    elif b > peak and hi is None: hi = b
if lo is None: lo = 256
if hi is None: hi = min($CEILING, peak * 2)
print(lo, hi)
" 2>/dev/null || echo "256 $CEILING")
  [ -z "$LO" ] && LO=256
  [ -z "$HI" ] && HI=$CEILING
  log "  Peak=$BEST_BATCH (${BEST_TPS} t/s) → golden-section bracket [$LO, $HI]" >&2

  local A B2 A_MEAS B2_MEAS
  lookup_tps() {
    awk -v b="$1" '$1==b{print $2; exit}' "$PTS" 2>/dev/null
  }

  while [ $((HI - LO)) -gt 64 ]; do
    B2=$((HI - (HI - LO) * 382 / 1000)); B2=$((B2 / 64 * 64))
    A=$((LO + (HI - LO) * 382 / 1000)); A=$((A / 64 * 64))
    [ "$A" -le "$LO" ] && A=$((LO + 64))
    [ "$B2" -ge "$HI" ] && B2=$((HI - 64))
    [ "$B2" -le "$A" ] && B2=$((A + 64))

    A_MEAS=$(lookup_tps "$A")
    B2_MEAS=$(lookup_tps "$B2")
    if [ -n "$A_MEAS" ] && [ -n "$B2_MEAS" ]; then
      log "  No new 64-granularity point between $LO and $HI — stopping golden-section" >&2
      break
    fi

    if [ -z "$A_MEAS" ]; then
      log "  Golden: testing A=$A (lo=$LO, hi=$HI)..." >&2
      A_MEAS=$(test_rung "$A")
      [ "$A_MEAS" = "STALL" ] && { log "  STALL — aborting sweep" >&2; break; }
    else
      log "  Golden: reuse A=$A (${A_MEAS} t/s, already measured)" >&2
    fi
    if [ -z "$B2_MEAS" ]; then
      log "  Golden: testing B2=$B2 (lo=$LO, hi=$HI)..." >&2
      B2_MEAS=$(test_rung "$B2")
      [ "$B2_MEAS" = "STALL" ] && { log "  STALL — aborting sweep" >&2; break; }
    else
      log "  Golden: reuse B2=$B2 (${B2_MEAS} t/s, already measured)" >&2
    fi

    A_MEAS=$(python3 -c "print('$A_MEAS')" 2>/dev/null); [ "$A_MEAS" = "OOM" ] && A_MEAS=-1
    B2_MEAS=$(python3 -c "print('$B2_MEAS')" 2>/dev/null); [ "$B2_MEAS" = "OOM" ] && B2_MEAS=-1

    if [ "$A_MEAS" != "-1" ] 2>/dev/null && python3 -c "exit(0 if $A_MEAS > $BEST_TPS else 1)" 2>/dev/null; then
      BEST_TPS=$A_MEAS; BEST_BATCH=$A
    fi
    if [ "$B2_MEAS" != "-1" ] 2>/dev/null && python3 -c "exit(0 if $B2_MEAS > $BEST_TPS else 1)" 2>/dev/null; then
      BEST_TPS=$B2_MEAS; BEST_BATCH=$B2
    fi

    if python3 -c "exit(0 if $A_MEAS > $B2_MEAS else 1)" 2>/dev/null; then
      HI=$B2
    else
      LO=$A
    fi
    [ $((HI - LO)) -le 64 ] && break
  done

  log "  Prefill search done. Best prefill: batch=$BEST_BATCH (${BEST_TPS} t/s)" >&2

  # ── Shortlist decode gate: run full decode on top-N prefill candidates ──
  local SHORTLIST_PREFILL=$(mktemp)   # top-N by prefill (batch prefill)
  python3 -c "
pts = []
with open('$PTS') as f:
    for line in f:
        b, p = line.split()[:2]
        pts.append((int(b), float(p)))
pts.sort(key=lambda x: -x[1])
for b, p in pts[:$SHORTLIST_SIZE]:
    print(f'{b} {p}')
" > "$SHORTLIST_PREFILL" 2>/dev/null

  log "  Running decode gate on top-${SHORTLIST_SIZE} prefill candidates..." >&2
  local MAX_DECODE=0 DECODE_THRESHOLD
  local SHORTLIST_RAW=$(mktemp)   # batch prefill decode (all decoded entries, prefill-desc)

  # Single pass: decode each shortlist candidate, collect raw values, track MAX_DECODE
  while IFS=' ' read -r SB SP; do
    [ -z "$SB" ] && continue
    set_batch "$SB" >&2; restart >&2
    local D_RESULT
    D_RESULT=$(decode_guarded_probe "$CTX")
    local D_PFC D_DEC
    D_PFC=$(echo "$D_RESULT" | cut -d'|' -f1)
    D_DEC=$(echo "$D_RESULT" | cut -d'|' -f2)
    if [ "$D_PFC" = "0" ] && [ "$D_DEC" = "0" ]; then
      log "  batch=$SB: decode probe STALL/OOM — DECODE-DROPPED" >&2
      echo "$SB $SP 0 STALL" >> "$SHORTLIST_RAW"
      continue
    fi
    echo "$SB $D_PFC $D_DEC HEALTHY" >> "$SHORTLIST_RAW"
    log "  batch=$SB: prefill=${D_PFC} t/s decode=${D_DEC} t/s" >&2
    if python3 -c "exit(0 if $D_DEC > $MAX_DECODE else 1)" 2>/dev/null; then
      MAX_DECODE=$D_DEC
    fi
  done < "$SHORTLIST_PREFILL"
  rm -f "$SHORTLIST_PREFILL"

  # Compute threshold
  DECODE_THRESHOLD=$(python3 -c "print($MAX_DECODE * $DECODE_GATE_FACTOR)" 2>/dev/null || echo 0)
  log "  Max decode (shortlist)=${MAX_DECODE} t/s, gate threshold=${DECODE_THRESHOLD} t/s" >&2

  # Apply decode gate: reclassify HEALTHY → DECODE-DROPPED if below threshold, display all
  local SHORTLIST_HEALTHY=$(mktemp)  # batch prefill (healthy candidates only, prefill-desc)
  while IFS=' ' read -r SB SP SD SR; do
    [ -z "$SB" ] && continue
    local TAG="$SR"
    if [ "$SR" = "HEALTHY" ]; then
      if python3 -c "exit(0 if $SD < $DECODE_THRESHOLD else 1)" 2>/dev/null; then
        TAG="DECODE-DROPPED"
      fi
    fi
    log "    batch=$SB  prefill=${SP} t/s  decode=${SD} t/s  [$TAG]" >&2
    if [ "$TAG" = "HEALTHY" ]; then
      echo "$SB $SP" >> "$SHORTLIST_HEALTHY"
    fi
  done < "$SHORTLIST_RAW"
  rm -f "$SHORTLIST_RAW"

  # ── Confirm: saturation-test decode-healthy candidates (top-3 prefill), fallback to CEILING ──
  log "" >&2
  local CONFIRM_BATCH CONFIRM_PFC CONFIRM_FOUND=0 CONFIRM_COUNT=0 CONFIRM_MAX=3

  while IFS=' ' read -r CONFIRM_BATCH CONFIRM_PFC; do
    [ -z "$CONFIRM_BATCH" ] && continue
    CONFIRM_COUNT=$((CONFIRM_COUNT + 1))
    [ "$CONFIRM_COUNT" -gt "$CONFIRM_MAX" ] && break
    log "  Confirm $CONFIRM_COUNT/$CONFIRM_MAX: saturation_test at batch=$CONFIRM_BATCH (${CONFIRM_PFC} t/s)..." >&2
    set_batch "$CONFIRM_BATCH" >&2; restart >&2
    local C_RC=0
    saturation_test "$CTX" >&2 || C_RC=$?
    if [ "$C_RC" -eq 0 ]; then
      log "  Confirm PASS at batch=$CONFIRM_BATCH (${CONFIRM_PFC} t/s)" >&2
      CONFIRM_FOUND=1; break
    elif [ "$C_RC" -eq 2 ]; then
      log "  STALL during confirm — falling back to CEILING (pre-validated batch=$CEILING)" >&2
      break
    else
      log "  Confirm FAIL at batch=$CONFIRM_BATCH — trying next candidate..." >&2
    fi
  done < "$SHORTLIST_HEALTHY"

  rm -f "$SHORTLIST_HEALTHY"

  if [ "$CONFIRM_FOUND" -eq 1 ]; then
    echo "$CONFIRM_BATCH|$CONFIRM_PFC|${SAT_PREFILL_TPS:-}"
  else
    log "  All decode-healthy candidates failed saturation — using CEILING (pre-validated batch=$CEILING)" >&2
    echo "$CEILING|0|${SAT_PREFILL_TPS:-}"
  fi
}

# ── MTP capability detection (try-it-and-see) ──────────────
# Snapshots the model's section to a temp file, sets MTP config, restarts, probes.
# MTP supported = probe succeeds AND log shows MTP engagement.
# On failure, restores the original section and exits 1 (caller decides).
# wait for a model's HF weights to be fully cached before any timed
# work. llama.cpp's downloader writes a *.downloadInProgress marker during fetch
# and renames it away only on completion (common/download.cpp:369-404). This
# marker, not growth sampling, is the primary signal — it survives container
# restarts, is instant to check, and distinguishes "never fetched" from
# "fetching" from "complete". The function fires ONE load request to start a
# download, then monitors the marker until it disappears (or the download stalls).
# It never restarts the container (restarts abort in-flight downloads). Returns 0
# when cached/downloaded, 2 on a genuine stall (3 min of no progress).
#
# File-scoped cache test: a repo's refs/main only proves SOME file was fetched,
# so a multi-quant repo (e.g. its Q6_K_L cached, its Q5_K_M requested) would
# otherwise report every sibling quant as cached, skip the download-monitor, and let the
# router cold-start a download that fire_request then aborts by restarting the
# container. gguf_present() checks the specific quant's file in the snapshot,
# or the exact file when the section names one with `hf-file` (a repo whose
# quant tag matches two files, e.g. swift-1.5's IQ2_XS and IQ2_XS-mtp).
gguf_present() {
  # $1 = HUB_DIR, $2 = quant tag (may be empty), $3 = hf-file (may be empty)
  local HUB=$1 QUANT=$2 FILE=${3:-} REF SNAP MATCH
  [ -f "$HUB/refs/main" ] || return 1
  REF=$(cat "$HUB/refs/main" 2>/dev/null) || return 1
  [ -n "$REF" ] || return 1
  SNAP="$HUB/snapshots/$REF"
  [ -d "$SNAP" ] || return 1
  if [ -n "$FILE" ]; then
    [ -e "$SNAP/$FILE" ]; return
  fi
  if [ -n "$QUANT" ]; then
    # Single-file: <name>-<quant>.gguf ; split: <name>-<quant>-00001-of-000NN.gguf; either at the
    # snapshot root or in a folder named for the quant (Unsloth's larger repos: UD-Q4_K_XL/<name>-...-0000N-of-0000M.gguf)
    MATCH=$(find "$SNAP" -maxdepth 2 \
      \( -iname "*-${QUANT}.gguf" -o -iname "*-${QUANT}-0*-of-*.gguf" \) \
      -print -quit 2>/dev/null)
  else
    MATCH=$(find "$SNAP" -maxdepth 1 -iname "*.gguf" -print -quit 2>/dev/null)
  fi
  [ -n "$MATCH" ]
}
# The routers run with `offline = true` in [*], so a load never waits on Hugging
# Face (each -hf load otherwise asks HF for the repo's file list first, and a
# failed connection stalls the load ~5 min). Downloads go through here: the one
# section being fetched gets `offline = false` and the router a restart, and the
# wrapper below takes the override out again. The next restart (every probe
# restarts; sync_router_ini at exit) puts the router back offline.
ONLINE_FOR=""
# Fetching online moves the repo's refs/main to the upstream head commit, and an
# offline router looks only in snapshots/<refs/main>/. Files fetched at an older
# commit stay on disk but under the old snapshot, so every other entry using
# them stops loading (2026-11-08: fetching Raon Q6_K stranded the Q4_K_M and
# Q5_K_M entries after KRAFTON pushed new commits). strand_guard runs before
# any fetch goes online: when upstream main differs from the cached refs/main
# it lists the entries (any backend) that would stop loading and asks first.
# Without a terminal it refuses unless BENCH_ALLOW_STRAND=1.
strand_guard() {
  local M=$1 HF HF_FILE REPO HUB REF HEAD TOKEN INIS="" B
  HF=$(MODEL=$M read_ini_val hf)
  [ -n "$HF" ] || return 0
  HF_FILE=$(MODEL=$M read_ini_val hf-file)
  REPO=${HF%%:*}
  HUB="$ROOT/.local/llama-cpp_data/hub/models--${REPO/\//--}"
  [ -f "$HUB/refs/main" ] || return 0
  REF=$(cat "$HUB/refs/main" 2>/dev/null)
  # Gated repos (Raon) need the token; read it from the router's environment
  # so it never appears on a command line or in the log.
  TOKEN=${HF_TOKEN:-$(docker exec "$DOCKER_LOG" printenv HF_TOKEN 2>/dev/null || true)}
  HEAD=$(curl -s --max-time 15 ${TOKEN:+-H "Authorization: Bearer $TOKEN"} \
    "https://huggingface.co/api/models/$REPO/revision/main" 2>/dev/null \
    | python3 -c "import sys,json; print(json.load(sys.stdin).get('sha',''))" 2>/dev/null || true)
  if [ -z "$HEAD" ]; then
    log "  strand check: could not read $REPO's upstream commit — not checked"
    return 0
  fi
  [ "$HEAD" = "$REF" ] && return 0
  for B in $BENCH_BACKENDS; do INIS="$INIS $ROOT/$B/models.ini"; done
  local STRANDED
  STRANDED=$(python3 - "$M" "$HF" "$HF_FILE" "$HUB/snapshots/$REF" $INIS <<'EOF'
import fnmatch, os, re, sys
target, thf, tfile, snap, inis = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5:]
repo = thf.split(':')[0]
files = os.listdir(snap) if os.path.isdir(snap) else []
def present(hf, hf_file):
    if hf_file:
        return hf_file in files
    q = hf.split(':', 1)[1] if ':' in hf else ''
    pats = [f'*-{q}.gguf', f'*-{q}-0*-of-*.gguf'] if q else ['*.gguf']
    return any(fnmatch.fnmatch(f.lower(), p.lower()) for f in files for p in pats)
for ini in inis:
    try: text = open(ini).read()
    except OSError: continue
    for name, body in re.findall(r'^\[([^\]]+)\]\n(.*?)(?=^\[|\Z)', text, re.M | re.S):
        hf = re.search(r'^\s*hf\s*=\s*(\S+)', body, re.M)
        hff = re.search(r'^\s*hf-file\s*=\s*(\S+)', body, re.M)
        hf, hff = (hf.group(1) if hf else ''), (hff.group(1) if hff else '')
        if name == target or hf.split(':')[0] != repo:
            continue
        if (hf, hff) == (thf, tfile):
            continue   # same file: this fetch downloads it into the new snapshot
        if present(hf, hff):
            print(f'{name} ({hf.split(":", 1)[1] if ":" in hf else hff or "default"})')
EOF
  )
  [ -n "$STRANDED" ] || return 0
  log ""
  log "  WARNING: $REPO has new upstream commits (cached ${REF:0:9}, upstream ${HEAD:0:9})."
  log "  Fetching $M moves the cache to ${HEAD:0:9}; these entries' files stay at"
  log "  ${REF:0:9} and will NOT load until they are fetched again:"
  while IFS= read -r l; do log "    - $l"; done <<< "$STRANDED"
  if [ "${BENCH_ALLOW_STRAND:-0}" = 1 ]; then
    log "  BENCH_ALLOW_STRAND=1 — continuing"; return 0
  fi
  if [ ! -t 0 ]; then
    log "  no terminal to ask — refusing (set BENCH_ALLOW_STRAND=1 to allow)"; return 1
  fi
  confirm "  Fetch $M anyway?" && return 0
  log "  $M: fetch cancelled"
  return 1
}
go_online() {
  strand_guard "$1" || return 1
  set_key_for "$1" offline false >/dev/null
  ONLINE_FOR=$1
  restart
}
# A repo that ships no drafter can borrow one: <backend>/drafters.json maps the
# repo to {"repo", "file"}. The file is linked into the model's snapshot like one
# of the repo's own (snapshot link -> blobs/<sha256>), so llama.cpp finds it from
# `-hf` and model-cache can copy it. A drafter of that kind already there is kept.
link_drafter() {
  local HF REPO MAP DREPO DFILE HUB DHUB REF SNAP NAME SHA F CAT="$ROOT/$BACKEND/drafters.json"
  MODEL=$1
  if [ "$BACKEND" = poly-strata ]; then     # its external drafter is the entry's `drafter` (poly-strata/router.py)
    python3 "$ROOT/tools/strata_bench.py" --fetch "$INI" "$ROOT/$BACKEND/models" "$1"
    return
  fi
  HF=$(read_ini_val hf); REPO=${HF%%:*}
  [ -f "$CAT" ] && [ -n "$REPO" ] && [[ $(read_ini_val spec-type) == *draft-* ]] || return 0
  MAP=$(python3 -c 'import json, sys
e = json.load(open(sys.argv[1])).get(sys.argv[2])
if e: print(e["repo"], e["file"])' "$CAT" "$REPO") || { log "  $1: cannot read $CAT"; return 1; }
  [ -n "$MAP" ] || return 0
  read -r DREPO DFILE <<< "$MAP"
  HUB="$ROOT/.local/llama-cpp_data/hub/models--${REPO/\//--}"
  DHUB="$ROOT/.local/llama-cpp_data/hub/models--${DREPO/\//--}"
  REF=$(cat "$HUB/refs/main") && [ -n "$REF" ] || { log "  $1: no cached snapshot of $REPO"; return 1; }
  SNAP="$HUB/snapshots/$REF"
  NAME=${DFILE##*/}
  # one drafter per kind: the repo's own, or an earlier link (a dangling one is redone)
  for F in "$SNAP/${NAME%%-*}-"*.gguf; do [ -f "$F" ] && return 0; done
  "$ROOT/tools/hf_fetch.sh" "$DREPO" "$DFILE" || return 1
  # take only the blob's name: the draft repo's link may point at an NVMe copy
  SHA=$(readlink "$DHUB/snapshots/$(cat "$DHUB/refs/main")/$DFILE") || return 1
  SHA=${SHA##*/}
  mkdir -p "$HUB/blobs"
  [ -e "$HUB/blobs/$SHA" ] || ln "$DHUB/blobs/$SHA" "$HUB/blobs/$SHA" || return 1
  ln -sfn "../../blobs/$SHA" "$SNAP/$NAME" || return 1
  log "  drafter: $NAME from $DREPO"
}
# `draft`: pick the drafter for an entry whose repo ships none, record it in
# <backend>/drafters.json and fetch. An existing mapping is kept.
draft_model() {
  local HF REPO SPEC KIND CAT="$ROOT/$BACKEND/drafters.json"
  MODEL=$1
  HF=$(read_ini_val hf); REPO=${HF%%:*}; SPEC=$(read_ini_val spec-type)
  # spec-type may list several; dflash2 and lilicorr use `dflash-` files
  KIND=$(grep -oE 'draft-(mtp|dflash|lilicorr|eagle3|dspark)' <<< "$SPEC" | head -1)
  KIND=${KIND#draft-}; KIND=${KIND/lilicorr/dflash}
  [[ -n $REPO && -n $KIND ]] || { log "  $1: needs 'hf' and 'spec-type = draft-*'"; return 1; }
  HF_TOKEN=${HF_TOKEN:-$(docker exec "$DOCKER_LOG" printenv HF_TOKEN 2>/dev/null || true)} \
    python3 - "$CAT" "$REPO" "$KIND" "$ROOT/tools" <<'EOF' || return 1
import json, os, sys
path, repo, kind, tools = sys.argv[1:]
data = json.load(open(path)) if os.path.exists(path) else {}
if repo in data:
    sys.exit(print(f"  already mapped in {path}: {data[repo]['repo']} {data[repo]['file']}"))
sys.path.insert(0, tools)
from find_drafter import find, shipped
try:
    if shipped(repo, kind):
        sys.exit(print("  the repo ships its own drafter; nothing to map"))
    found = find(repo, kind)[:5]
except (OSError, ValueError) as e:
    sys.exit(f"  Hugging Face lookup failed: {e}")
if not found:
    sys.exit(f"  no drafter found; add one to {path} by hand")
print("  drafters found (using the first):", *[f"    {r}  {f}" for r, f in found], sep="\n")
data[repo] = {"repo": found[0][0], "file": found[0][1]}
with open(path, "w") as out:
    json.dump(data, out, indent=2)
    out.write("\n")
EOF
  fetch_model "$1"
}
ensure_model_cached() {
  local RC=0
  _ensure_model_cached "$@" || RC=$?
  if [ -n "$ONLINE_FOR" ]; then
    del_key_for "$ONLINE_FOR" offline >/dev/null
    ONLINE_FOR=""
  fi
  [ "$RC" -ne 0 ] || link_drafter "$1" || RC=$?
  return $RC
}
# `fetch`: load the entry online even when its weights are cached, and wait for
# the load to finish, so whatever llama.cpp's -hf loader adds -- the MTP drafter,
# the mmproj of an entry that loads one, a file updated upstream -- is downloaded too.
# Fast path (tools/hf_fetch.sh): resolve the entry's files from the repo's file
# list -- the weights (`hf-file`, else the quant tag; split parts included), an
# `mtp-*.gguf` or `dflash-*.gguf` drafter if the repo ships one, the mmproj
# when the section loads one (`no-mmproj = false`), and extra GGUFs named by
# `shard` or `ple-gguf` -- and download them with the `hf` client,
# pinned to the commit already cached. Ctrl+C is safe (no ini edit, no restart,
# no load) and a rerun resumes. Returns 2 when the files cannot be resolved
# (no tag, HF unreachable), so fetch_model falls back to the online load.
hf_fetch_entry() {
  local M=$1 HF REPO QUANT HF_FILE NOMMPROJ SHARD PLE_GGUF REF_FILE REV TOKEN FILES
  MODEL=$M
  HF=$(read_ini_val hf); [ -n "$HF" ] || return 2
  REPO=${HF%%:*}; QUANT=""; [ "$HF" != "$REPO" ] && QUANT=${HF##*:}
  HF_FILE=$(read_ini_val hf-file)
  NOMMPROJ=$(read_ini_val no-mmproj)
  # `shard` (--shard/--ple) and `ple-gguf`: extra GGUF files the model needs that
  # the quant tag does not match (a repo's n-gram table in a subfolder), comma
  # separated, each a repo-relative path or a path in this repo's cache; the part
  # after `snapshots/<rev>/` is fetched.
  SHARD=$(read_ini_val shard)
  PLE_GGUF=$(read_ini_val ple-gguf)
  REF_FILE="$ROOT/.local/llama-cpp_data/hub/models--${REPO/\//--}/refs/main"
  REV=main; [ -f "$REF_FILE" ] && REV=$(cat "$REF_FILE")
  TOKEN=${HF_TOKEN:-$(docker exec "$DOCKER_LOG" printenv HF_TOKEN 2>/dev/null || true)}
  FILES=$(HF_TOKEN="$TOKEN" python3 - "$REPO" "$REV" "$QUANT" "$HF_FILE" "$NOMMPROJ" "$SHARD" "$PLE_GGUF" <<'EOF'
import json, os, re, sys, urllib.request
repo, rev, quant, hf_file, nommproj, shard, ple_gguf = sys.argv[1:8]
req = urllib.request.Request(f"https://huggingface.co/api/models/{repo}/tree/{rev}?recursive=1")
if os.environ.get("HF_TOKEN"):
    req.add_header("Authorization", "Bearer " + os.environ["HF_TOKEN"])
try:
    tree = json.load(urllib.request.urlopen(req, timeout=20))
except Exception:
    sys.exit(2)
size = {t["path"]: t.get("size", 0) for t in tree if t.get("type") == "file"}
# the repo root, plus a top-level folder named for the quant (Unsloth's larger repos keep a quant's shards there)
root = [p for p in size if p.endswith(".gguf") and ("/" not in p or (quant and p.split("/")[0].lower() == quant.lower()))]
aux = lambda p: p.lower().startswith(("mmproj", "mtp-", "dflash", "dspark"))
if hf_file:
    # A `.gguf` hf-file may be the local link to a `<name>.gguf_file` the repo
    # ships under a non-.gguf name (Unsloth's Mainline_Support/): fetch that.
    if hf_file not in size and hf_file + "_file" in size: hf_file += "_file"
    if hf_file not in size: sys.exit(2)
    want = [hf_file]
elif quant:
    q = quant.lower()
    want = sorted(p for p in root if not aux(p) and (p.lower().endswith(f"-{q}.gguf")
                  or re.search(rf"-{re.escape(q)}-\d{{5}}-of-\d{{5}}\.gguf$", p.lower())))
    if not want: sys.exit(2)
else:
    sys.exit(2)
mtp = sorted((p for p in root if p.lower().startswith("mtp-")), key=size.get)
dflash = sorted((p for p in root if p.lower().startswith("dflash")), key=size.get)
want += mtp[:1] + dflash[:1]
for s in filter(None, (x.strip() for v in (shard, ple_gguf) for x in v.split(","))):
    rel = s.split("/snapshots/", 1)[1].split("/", 1)[1] if "/snapshots/" in s else s
    if rel not in size: sys.exit(2)
    want.append(rel)
if nommproj == "false":
    mm = sorted((p for p in root if p.lower().startswith("mmproj")), key=size.get)
    f16 = [p for p in mm if "f16" in p.lower() and "bf16" not in p.lower()]
    want += (f16 or mm)[:1]
print("\n".join(want))
EOF
) || return 2
  [ -n "$FILES" ] || return 2
  log "  files (pinned to ${REV:0:9}):"
  while IFS= read -r f; do log "    - $f"; done <<< "$FILES"
  # shellcheck disable=SC2086
  HF_TOKEN="$TOKEN" "$ROOT/tools/hf_fetch.sh" "$REPO" $FILES || return $?
  # llama.cpp's cache lookup lists only .gguf names: give each `.gguf_file`
  # a `.gguf` link to the same blob, in the snapshot it was fetched into.
  local SNAP f
  SNAP="$ROOT/.local/llama-cpp_data/hub/models--${REPO/\//--}/snapshots/$(cat "$REF_FILE" 2>/dev/null)"
  while IFS= read -r f; do
    case $f in *.gguf_file)
      [ -e "$SNAP/$f" ] && ln -sfn "$(readlink "$SNAP/$f")" "$SNAP/${f%_file}" \
        && log "  linked ${f%_file} -> $(basename "$(readlink "$SNAP/$f")")" ;;
    esac
  done <<< "$FILES"
}
fetch_model() { fetch_weights "$1" && link_drafter "$1"; }
fetch_weights() {
  local M=$1 RC=0
  MODEL=$M
  hf_fetch_entry "$M" && { log "  $M: downloaded"; return 0; } || RC=$?
  if [ "$RC" -ne 2 ]; then
    log "  $M: download stopped or failed (rc $RC) — run [d]ownload again to resume"
    return 1
  fi
  case " $NON_LLAMA_BACKENDS " in
    *" $BACKEND "*) log "  $M: could not resolve its files from the Hugging Face API (is hf in models.ini a repo:quant?)"; return 1 ;;
  esac
  log "  $M: could not resolve its files — falling back to an online load"
  RC=0
  go_online "$M" || return 1
  python3 -c "
import json
payload = {'model':'$M','messages':[{'role':'user','content':'Say hello'}],'max_tokens':8}
with open('/tmp/fetch_probe.json','w') as f: json.dump(payload, f)
"
  logmark
  curl -s --max-time 7200 -X POST http://localhost:8080/v1/chat/completions \
    -H 'Content-Type: application/json' -H 'X-Cortex-No-Slot-Cache: 1' -d @/tmp/fetch_probe.json \
    > /tmp/fetch_response.json 2>&1 &
  local PID=$! T=0 LAST=""
  while kill -0 "$PID" 2>/dev/null; do
    sleep "$DL_POLL_SEC"; T=$((T + DL_POLL_SEC))
    local NOW
    NOW=$(find "$ROOT/.local/llama-cpp_data/hub" -name '*.downloadInProgress' -printf '%f %s\n' 2>/dev/null | head -1)
    if [ -n "$NOW" ] && [ "$NOW" != "$LAST" ]; then
      log "    downloading: ${NOW%% *} $(( ${NOW##* } / 1048576 )) MB (${T}s)"; LAST=$NOW
    fi
  done
  wait "$PID" 2>/dev/null || true
  if python3 -c "import json; exit(0 if 'choices' in json.load(open('/tmp/fetch_response.json')) else 1)" 2>/dev/null; then
    log "  $M: fetched and loaded (${T}s)"
  else
    log "  $M: fetch FAILED: $(head -c 300 /tmp/fetch_response.json)"
    RC=1
  fi
  del_key_for "$M" offline >/dev/null
  ONLINE_FOR=""
  return $RC
}
_ensure_model_cached() {
  local M=$1
  local HF
  HF=$(python3 -c "
import re
with open('$INI') as f: c = f.read()
m = re.search(r'\['+re.escape('$M')+r'\](.*?)(?=\n\[|\Z)', c, re.DOTALL)
sec = m.group(1) if m else ''
hf = re.search(r'^\s*hf\s*=\s*(\S+)', sec, re.MULTILINE)
print(hf.group(1) if hf else '')
" 2>/dev/null || echo "")
  [ -z "$HF" ] && return 0
  local HF_FILE
  HF_FILE=$(MODEL=$M read_ini_val hf-file)
  local REPO="${HF%%:*}"
  local QUANT=""
  [ "$HF" != "$REPO" ] && QUANT="${HF##*:}"
  # `tr '/' '--'` here was a pre-existing bug: tr maps character-by-character, so
  # a 1-char SET1 only ever uses the FIRST char of SET2 — it produced a single
  # dash (e.g. "models--unsloth-GLM-4.7-Flash-GGUF"), not HF's real double-dash
  # convention ("models--unsloth--GLM-4.7-Flash-GGUF"), so this always missed the
  # real hub dir and made ensure_model_cached report every already-cached model as
  # a stall after the full DL_IDLE_MAX×DL_POLL_SEC wait. cmd_bench's
  # MODEL_FILE_SIZE resolution does this correctly via Python's .replace('/', '--')
  # — mirror that intent with bash parameter substitution.
  local HUB_DIR="$ROOT/.local/llama-cpp_data/hub/models--${REPO/\//--}"
  local REFS_MAIN="$HUB_DIR/refs/main"

  # Check for an active or interrupted download (primary signal).
  local PART=""
  PART=$(find "$HUB_DIR" -name '*.downloadInProgress' -print -quit 2>/dev/null || true)

  # Complete: no partial file AND the specific quant's gguf is present.
  if [ -z "$PART" ] && gguf_present "$HUB_DIR" "$QUANT" "$HF_FILE"; then
    local SIZE
    SIZE=$(du -sh "$HUB_DIR" 2>/dev/null | cut -f1)
    log "  weights cached ($SIZE)"
    return 0
  fi

  log "  preparing weights (hf=$HF)"
  go_online "$M" || return 1

  # Start or resume a download. Fire one request to trigger llama.cpp's -hf loader
  # (which fetches the model), but do NOT wait_served — the download may take
  # minutes. The curl runs in the background; we only care about the marker.
  python3 -c "
import json
payload = {'model':'$M','messages':[{'role':'user','content':'Say hello'}],'max_tokens':8}
with open('/tmp/cache_probe.json','w') as f: json.dump(payload, f)
" 2>/dev/null
  logmark
  curl -s --max-time 7200 -X POST http://localhost:8080/v1/chat/completions \
    -H 'Content-Type: application/json' -H 'X-Cortex-No-Slot-Cache: 1' -d @/tmp/cache_probe.json \
    > /dev/null 2>&1 &
  local CURL_PID=$!

  # Wait for the marker to appear, or for refs/main to show the model loaded from
  # cache. Use the download-monitor's idle counter (DL_IDLE_MAX × DL_POLL_SEC = 3
  # min) rather than a fixed 60s — a slow router, a slow connection, or a large
  # first repo resolution can legitimately exceed 60s.
  local WAIT=0 MARKER_FOUND=0
  while [ "$WAIT" -lt $((DL_IDLE_MAX * DL_POLL_SEC)) ]; do
    PART=$(find "$HUB_DIR" -name '*.downloadInProgress' -print -quit 2>/dev/null || true)
    if [ -n "$PART" ]; then MARKER_FOUND=1; break; fi
    # If the model's file is already present, it loaded from cache.
    if gguf_present "$HUB_DIR" "$QUANT" "$HF_FILE"; then
      kill "$CURL_PID" 2>/dev/null; wait "$CURL_PID" 2>/dev/null || true
      local SIZE
      SIZE=$(du -sh "$HUB_DIR" 2>/dev/null | cut -f1)
      log "  weights cached ($SIZE)"
      return 0
    fi
    sleep "$DL_POLL_SEC"; WAIT=$((WAIT + DL_POLL_SEC))
  done

  if [ "$MARKER_FOUND" -eq 0 ]; then
    # No marker appeared and refs/main absent after DL_IDLE_MAX × DL_POLL_SEC:
    # the download never started or the server is unresponsive. Return 2 (stall)
    # so callers skip the model — never assume cached when refs/main is absent.
    log "  weights not cached, no download started (${DL_IDLE_MAX}×${DL_POLL_SEC}s)"
    kill "$CURL_PID" 2>/dev/null; wait "$CURL_PID" 2>/dev/null || true
    return 2
  fi

  local ELAPSED=0 IDLE=0 LAST_SIZE=0
  LAST_SIZE=$(stat -c %s "$PART" 2>/dev/null || echo 0)
  if [ "$LAST_SIZE" -gt 0 ]; then
    log "  downloading weights: $((LAST_SIZE / 1048576)) MB fetched"
  fi

  # Monitor until complete or stall. Never restart the container while downloading.
  while :; do
    sleep "$DL_POLL_SEC"
    ELAPSED=$((ELAPSED + DL_POLL_SEC))
    PART=$(find "$HUB_DIR" -name '*.downloadInProgress' -print -quit 2>/dev/null || true)

    # Download complete: marker gone AND the quant's file is present.
    if [ -z "$PART" ] && gguf_present "$HUB_DIR" "$QUANT" "$HF_FILE"; then
      local SIZE
      SIZE=$(du -sh "$HUB_DIR" 2>/dev/null | cut -f1)
      log "  download complete ($SIZE, ${ELAPSED}s)"
      kill "$CURL_PID" 2>/dev/null; wait "$CURL_PID" 2>/dev/null || true
      return 0
    fi

    # Still downloading: check progress.
    if [ -n "$PART" ]; then
      local CUR_SIZE
      CUR_SIZE=$(stat -c %s "$PART" 2>/dev/null || echo 0)
      local DELTA=$((CUR_SIZE - LAST_SIZE))
      if [ "$DELTA" -gt 0 ]; then
        log "    downloading: $((CUR_SIZE / 1048576)) MB (+$((DELTA / 1048576)) MB, ${ELAPSED}s)"
        LAST_SIZE=$CUR_SIZE; IDLE=0
      else
        IDLE=$((IDLE + 1))
      fi
    else
      # Marker disappeared but refs/main not found — possibly the file was
      # renamed in-flight. Wait one more cycle to confirm.
      IDLE=$((IDLE + 1))
    fi

    if [ "$IDLE" -ge "$DL_IDLE_MAX" ]; then
      log "  download stalled (${DL_IDLE_MAX}×${DL_POLL_SEC}s — no progress)"
      kill "$CURL_PID" 2>/dev/null; wait "$CURL_PID" 2>/dev/null || true
      return 2
    fi
  done
}

detect_mtp() {
  local CTX=$(read_ctx)
  SERVED_GRACE=$(served_grace "$CTX")
  log ""; log "=== MTP DETECTION: $MODEL ==="
  local SNAP=/tmp/mtp_section_${MODEL}.snap
  read_section > "$SNAP"
  # Keep an existing draft-* spec-type (e.g. draft-dflash); only add draft-mtp
  # when the entry has no drafter configured.
  local SPEC_KIND; SPEC_KIND=$(drafter_kind)
  if [ -n "$SPEC_KIND" ]; then
    log "  Drafter already configured ($(read_ini_val spec-type)) — kept"
  else
    log "  Applying MTP config (spec-type=draft-mtp)..."
    set_key spec-type draft-mtp
  fi
  # only set draft params if absent — preserve prior winning values on resume.
  # MTP: n_max 2, p_min 0.7 (tuned values). External drafters (DFlash): the
  # model card recommends n_max 15 and the engine default p_min 0.0.
  local DEF_NMAX=2 DEF_PMIN=0.7
  case "$SPEC_KIND" in dflash*|dspark) DEF_NMAX=15; DEF_PMIN=0.0 ;; esac
  if ! grep -q "spec-draft-n-max" "$SNAP"; then
    log "    (adding spec-draft-n-max=$DEF_NMAX)"
    set_key spec-draft-n-max "$DEF_NMAX"
  fi
  if ! grep -q "spec-draft-p-min" "$SNAP"; then
    log "    (adding spec-draft-p-min=$DEF_PMIN)"
    set_key spec-draft-p-min "$DEF_PMIN"
  fi

  local CUR_BATCH
  CUR_BATCH=$(read_batch)
  local ATTEMPT=0
  local PROBE_RETRY=0
  while true; do
    ATTEMPT=$((ATTEMPT + 1))
    log "  --- MTP load attempt $ATTEMPT (batch=$CUR_BATCH) ---"
    restart
    python3 -c "
import json
payload = {'model':'$MODEL','messages':[{'role':'user','content':'Say hello'}],'max_tokens':8}
with open('/tmp/mtp_payload.json','w') as f: json.dump(payload, f)
"
    fire_request /tmp/mtp_payload.json /tmp/mtp_detect.json "mtp-detect"
    local RC=$?
    if [ "$RC" -eq 2 ]; then
      log "  STALL during MTP detection (network/HF fetch) — aborting"
      restore_section "$SNAP"
      # write stall status so cmd_mtpcheck can distinguish
      # this from NOT MTP. A model whose weights won't load must not produce a
      # record at all.
      MTP_STAT="$(mtp_status_file)" python3 -c "
import json, os, datetime
open(os.environ['MTP_STAT'],'w').write(json.dumps({'status':'stall','reason':'model never served (network/download failure)','written_at':datetime.datetime.now().isoformat()}))
" 2>/dev/null || true
      exit 2
    fi
    wait "$FIRE_PID" 2>/dev/null || true

    local OOM LOGS
    OOM=$(oom_count_since_mark)
    LOGS=$(docker logs $DOCKER_LOG 2>&1 | tail -n +$((LOG_MARK + 1)))

    local PROBE_OK=0
    python3 -c "import json; d=json.load(open('/tmp/mtp_detect.json')); exit(0 if 'choices' in d else 1)" 2>/dev/null && PROBE_OK=1

    local MTP_ENGAGED=0
    if echo "$LOGS" | grep -q -- "--spec-type" && echo "$LOGS" | grep -qiE "draft-mtp|loading draft model|n_layer_nextn[^0-9]*[1-9]"; then
      MTP_ENGAGED=1
    fi

    # Distinguish the two 'failed to create MTP context' causes:
    #   (a) 'model doesn't contain MTP layers' → genuinely NOT an MTP model (no retry helps)
    #   (b) VRAM OOM at load (no such line) → MTP draft context couldn't fit — step batch down.
    if echo "$LOGS" | grep -q "model doesn't contain MTP layers"; then
      log "  ✗ NOT MTP-SUPPORTED: GGUF has no MTP layers"
      log "    $(echo "$LOGS" | grep "model doesn't contain MTP layers" | head -1)"
      log "  Restoring original config..."
      restore_section "$SNAP"
      log "  Exiting."
      exit 1
    fi

    if [ "$OOM" -gt 0 ]; then
      if [ "$CUR_BATCH" -gt 2048 ]; then
        local PREV=$CUR_BATCH
        CUR_BATCH=$((CUR_BATCH / 2))
        log "  MTP draft context OOM at batch=$PREV — stepping down to $CUR_BATCH"
        set_batch "$CUR_BATCH"
        PROBE_RETRY=0
        continue
      fi
      log "  ✗ MTP context OOM persists down to batch=$CUR_BATCH (2048 floor)"
      log "    OOM/load error: $(oom_since_mark | head -1)"
      log "  Restoring original config..."
      restore_section "$SNAP"
      log "  Exiting."
      exit 1
    fi

    # Probe failed with no OOM marker → transient (first request after a fresh
    # restart can take >20s and time out while the model loads fine). Retry the
    # SAME batch once before concluding anything.
    if [ "$PROBE_OK" -eq 0 ]; then
      if [ "$PROBE_RETRY" -lt 1 ]; then
        PROBE_RETRY=$((PROBE_RETRY + 1))
        log "  Probe failed (no OOM marker) — transient retry at batch=$CUR_BATCH"
        continue
      fi
      log "  ✗ NOT MTP-SUPPORTED: probe failed twice with no OOM marker"
      log "    probe request failed (no response)"
      log "  Restoring original config..."
      restore_section "$SNAP"
      log "  Exiting."
      exit 1
    fi

    if [ "$MTP_ENGAGED" -eq 0 ]; then
      log "  ✗ NOT MTP-SUPPORTED: model loaded but MTP did not engage"
      log "    no draft engagement in load log (--spec-type / draft model / n_layer_nextn)"
      log "  Restoring original config..."
      restore_section "$SNAP"
      log "  Exiting."
      exit 1
    fi

    break
  done
  log "  ✓ MTP engaged — checking placement"

  # Placement gate: -fit never budgets the MTP draft, so on a model whose weights
  # nearly fill VRAM the draft loads and engages fine yet runs on the CPU (dirk
  # IQ2_S @ 64K: GPU at 20.9 t/s with MTP off, CPU at ~13 t/s with it on, even
  # with q4_0 draft KV). Probe at batch 256, the residency rung: if the draft
  # spills there, no batch the ladder can pick will keep it on the GPU. Reject
  # MTP only when it is the cause, i.e. the same model is GPU-resident without
  # it; a model that is CPU either way keeps MTP and is left to cmd_mtp.
  local ON_SNAP=/tmp/mtp_on_section_${MODEL}.snap
  read_section > "$ON_SNAP"
  set_batch 256 >/dev/null
  restart
  local PL_ON PL_OFF=""
  PL_ON=$(residency_probe)
  if [ "$PL_ON" = "CPU" ]; then
    log "  MTP on: CPU at batch 256 — re-probing with MTP off"
    restore_section "$SNAP" >/dev/null
    # the snapshot can itself hold spec-type from an earlier mtpcheck, so
    # clear the MTP keys explicitly rather than trusting the restore
    del_key spec-type >/dev/null
    set_batch 256 >/dev/null
    restart
    PL_OFF=$(residency_probe)
  fi
  if [ "$PL_ON" = "STALL" ] || [ "$PL_OFF" = "STALL" ]; then
    log "  STALL during MTP placement check — aborting"
    restore_section "$SNAP"
    rm -f "$ON_SNAP"
    MTP_STAT="$(mtp_status_file)" python3 -c "
import json, os, datetime
open(os.environ['MTP_STAT'],'w').write(json.dumps({'status':'stall','reason':'model never served during MTP placement check','written_at':datetime.datetime.now().isoformat()}))
" 2>/dev/null || true
    exit 2
  fi
  if [ "$PL_ON" = "CPU" ] && [ "$PL_OFF" = "GPU" ]; then
    log "  ✗ MTP REJECTED: draft spills the model to CPU (GPU with MTP off, CPU with it on, batch 256)"
    log "  Restoring original config without MTP..."
    restore_section "$SNAP" >/dev/null
    del_key spec-type >/dev/null
    del_key spec-draft-n-max >/dev/null
    del_key spec-draft-p-min >/dev/null
    rm -f "$ON_SNAP" "$SNAP"
    # cmd_mtpcheck keeps this reason when it stamps not_mtp
    MTP_STAT="$(mtp_status_file)" python3 -c "
import json, os, datetime
open(os.environ['MTP_STAT'],'w').write(json.dumps({'status':'not_mtp','reason':'mtp_spills: GPU-resident without MTP, CPU with it (batch 256)','written_at':datetime.datetime.now().isoformat()}))
" 2>/dev/null || true
    exit 1
  fi
  # MTP stays: back to the MTP-on section at its own batch
  restore_section "$ON_SNAP" >/dev/null
  rm -f "$ON_SNAP"
  if [ "$PL_ON" = "CPU" ]; then
    log "  ✓ MTP-SUPPORTED: model is CPU-resident with or without MTP — keeping it"
  else
    log "  ✓ MTP-SUPPORTED: model loaded, MTP engaged, GPU-resident"
  fi
  rm -f "$SNAP"
}

# ── Natural-stop decode sample ─────────────────────────
# A speed/quality sample that lets the model stop at EOS (NO ignore_eos), so a
# looping forced decode cannot inflate t/s or acceptance. Polls placement exactly
# as run_decode_test does. Retries once with DECODE_PROMPT_LONG if the model
# stops short of MIN_DECODE_TOKENS, then tags the sample SHORT (callers treat
# SHORT as missing — never as a batch/MTP failure).
# Echoes (stdout, pipe-delimited):
#   SPEED|ACCEPT|PLACEMENT|AVG_CPU|QUALITY|OOM|TOKENS|MEANLEN|FINISH
#   SPEED   decode t/s (timings.predicted_per_second)
#   ACCEPT  draft acceptance rate (numeric; '' when not MTP / not parseable)
#   PLACEMENT GPU|CPU|AMBIGUOUS
#   AVG_CPU averaged llama CPU %
#   QUALITY 8-gram degeneracy on the natural-stop text
#   OOM     0/1
#   TOKENS  completion_tokens (0 → sample is SHORT)
#   MEANLEN mean draft length (numeric; '' when not MTP)
#   FINISH  finish_reason (stop|length)
# Caller must set MODEL and have a warm (post-restart) server. rc 2 = STALL.
decode_sample() {
  local LABEL=${1:-decode}
  local CTX=$(read_ctx)
  local MAX_TOK=$(python3 -c "print(max(256, min(${DECODE_SAMPLE_MAX:-4000}, $CTX - 256)))")
  # progress to stderr (stdout is reserved for the pipe-delimited result)
  plog() { echo "$1" | tee -a "$LOG_FILE" >&2; }

  local PROMPT="$DECODE_PROMPT"
  local ATTEMPT=0
  while :; do
    ATTEMPT=$((ATTEMPT + 1))
    plog ""; plog "=== DECODE SAMPLE: $LABEL (attempt $ATTEMPT) ==="
    export DECODE_PROMPT_VAL="$PROMPT"
    python3 -c "
import json, os
payload = {'model':'$MODEL','messages':[{'role':'user','content':os.environ['DECODE_PROMPT_VAL']}],'max_tokens':$MAX_TOK}
with open('/tmp/decode_payload.json','w') as f: json.dump(payload, f)
"
    fire_request /tmp/decode_payload.json /tmp/decode_out.json "decode" "$(adaptive_timeout $MAX_TOK)"
    local RC=$?
    if [ "$RC" -eq 2 ]; then
      plog "  STALL — model never served (network/HF fetch)"
      return 2
    fi
    local PID=$FIRE_PID

    plog "  Polling CPU/GPU until request completes (max $((POLL_MAX_SAMPLES * 2))s)..."
    local CPU_SAMPLES=() GPU_SAMPLES=()
    local POLL_T0=$(date +%s)
    for i in $(seq 1 $POLL_MAX_SAMPLES); do
      local TOP CPU GPU
      TOP=$(llama_top)
      CPU=$(echo "$TOP" | awk '{print $9}' 2>/dev/null || echo "0")
      GPU=$(nvidia-smi --query-gpu=utilization.gpu --format=csv,noheader,nounits 2>/dev/null | tr -d ' ')
      [ -n "$CPU" ] && [ "$CPU" != "0.0" ] && CPU_SAMPLES+=("$CPU")
      [ -n "$GPU" ] && [ "$GPU" != "0" ] && GPU_SAMPLES+=("$GPU")
      [ $((i % 20)) -eq 0 ] && plog "    ...${i}x2s (CPU ${CPU}% GPU ${GPU}%)"
      sleep 2
      if [ "$i" -ge "$POLL_MIN_SAMPLES" ] && ! kill -0 $PID 2>/dev/null; then
        plog "    Request complete after ~$(( $(date +%s) - POLL_T0 ))s — stopping poll"
        break
      fi
    done
    wait $PID 2>/dev/null || true

    # Averages (skip first 10 samples as warmup if enough were collected)
    local CPU_SUM=0 CPU_CNT=0 AVG_CPU=0 AVG_START=0
    [ "${#CPU_SAMPLES[@]}" -gt 10 ] && AVG_START=10
    for idx in $(seq $AVG_START $((${#CPU_SAMPLES[@]} - 1))); do
      [ -z "${CPU_SAMPLES[$idx]:-}" ] && continue
      CPU_SUM=$(echo "$CPU_SUM + ${CPU_SAMPLES[$idx]}" | bc 2>/dev/null || echo 0)
      CPU_CNT=$((CPU_CNT + 1))
    done
    [ "$CPU_CNT" -gt 0 ] && AVG_CPU=$(echo "scale=1; $CPU_SUM / $CPU_CNT" | bc)
    local GPU_SUM=0 GPU_CNT=0 AVG_GPU=0
    for idx in $(seq $AVG_START $((${#GPU_SAMPLES[@]} - 1))); do
      [ -z "${GPU_SAMPLES[$idx]:-}" ] && continue
      GPU_SUM=$(echo "$GPU_SUM + ${GPU_SAMPLES[$idx]}" | bc 2>/dev/null || echo 0)
      GPU_CNT=$((GPU_CNT + 1))
    done
    [ "$GPU_CNT" -gt 0 ] && AVG_GPU=$(echo "scale=1; $GPU_SUM / $GPU_CNT" | bc)

    local PLACEMENT
    PLACEMENT=$(classify_placement "$AVG_CPU" "$AVG_GPU")

    local OOM=$(oom_count_since_mark)
    local RESULT
    RESULT=$(python3 -c "
import json
try:
    d = json.load(open('/tmp/decode_out.json'))
    if 'choices' not in d or not d['choices']: print('FAIL'); exit()
    ch = d['choices'][0]
    t = d.get('timings', {})
    u = d.get('usage', {})
    text = ch['message']['content']
    ct = u.get('completion_tokens', 0) or 0
    spd = t.get('predicted_per_second', 0)
    print('%s|%s|%s' % (('%.1f'%spd) if spd else '0', ct, ch.get('finish_reason') or ''))
except Exception as e:
    print('FAIL')
" 2>/dev/null)

    if [ "$RESULT" = "FAIL" ] || [ -z "$RESULT" ]; then
      plog "  Decode response parse failed (model error / 500)"
      echo "0||$PLACEMENT|${AVG_CPU:-0}|0|$OOM|0||length"
      return 0
    fi
    local SPEED TOKENS FINISH
    IFS='|' read -r SPEED TOKENS FINISH <<< "$RESULT"
    # If valid length (>= MIN_DECODE_TOKENS) or OOM, stop; else retry once with the long prompt.
    if [ "$OOM" -gt 0 ] || [ "${TOKENS:-0}" -ge "$MIN_DECODE_TOKENS" ] || [ "$ATTEMPT" -ge 2 ]; then
      local QUALITY ACCEPT MEANLEN
      QUALITY=$(python3 -c "
import json
try:
    d=json.load(open('/tmp/decode_out.json'))
    text=d['choices'][0]['message']['content']
except: print('?'); exit()
lines=[ln for ln in text.split('\n') if not ln.lstrip().startswith('#')]
words=(' '.join(lines)).split()
if len(words)<8: print('0'); exit()
ng=[' '.join(words[i:i+8]) for i in range(len(words)-7)]
from collections import Counter
c=Counter(ng); print(round(sum(v for v in c.values() if v>1)/len(ng),4))
")
      # acceptance parse: 'draft acceptance = X (a accepted / g generated), mean len = L'
      local ACCEPT MEANLEN
      ACCEPT=$(docker logs $DOCKER_LOG 2>&1 | tail -n +$((LOG_MARK + 1)) | grep -oE "draft acceptance = [0-9.]+" | tail -1 | awk '{print $4}')
      MEANLEN=$(docker logs $DOCKER_LOG 2>&1 | tail -n +$((LOG_MARK + 1)) | grep -oE "mean len =\s*[0-9.]+" | tail -1 | awk '{print $4}')
      local SHORT_TAG=""
      [ "${TOKENS:-0}" -lt "$MIN_DECODE_TOKENS" ] && SHORT_TAG=" (SHORT: ${TOKENS} tokens < $MIN_DECODE_TOKENS)"
      plog "  Result: decode=${SPEED:-0} t/s | acc=${ACCEPT:-n/a} | placement=$PLACEMENT (cpu ${AVG_CPU}%) | degeneracy=${QUALITY:-?} | tokens=${TOKENS:-0} | finish=$FINISH | OOM=$OOM$SHORT_TAG"
      echo "$SPEED|${ACCEPT:-}|$PLACEMENT|${AVG_CPU:-0}|${QUALITY:-0}|$OOM|${TOKENS:-0}|${MEANLEN:-}|${FINISH:-}"
      return 0
    fi
    plog "  Sample short (${TOKENS} tokens < $MIN_DECODE_TOKENS) — retrying with the longer prompt"
    PROMPT="$DECODE_PROMPT_LONG"
  done
}

# ── MTP tuning decode test (thin wrapper over decode_sample) ──
# Keeps the historical SPEED|ACCEPT|PLACEMENT|AVG_CPU|QUALITY|OOM shape so
# existing cmd_mtp callers parse unchanged, appends TOKENS and MEANLEN.
run_decode_test() {
  local LABEL=$1
  local CTX=$(read_ctx)
  # progress to stderr (stdout is reserved for the pipe-delimited result)
  plog() { echo "$1" | tee -a "$LOG_FILE" >&2; }
  plog ""; plog "=== TEST: $LABEL ==="
  local RESULT
  RESULT=$(decode_sample "$LABEL")
  local RC=$?
  if [ "$RC" -eq 2 ]; then
    plog "  STALL — model never served (network/HF fetch)"
    return 2
  fi
  local SPEED ACCEPT PLACEMENT AVGCPU QUALITY OOM TOKENS MEANLEN FINISH
  IFS='|' read -r SPEED ACCEPT PLACEMENT AVGCPU QUALITY OOM TOKENS MEANLEN FINISH <<< "$RESULT"
  plog "  Result: decode=${SPEED:-0} t/s | acc=${ACCEPT:-n/a} | placement=$PLACEMENT (cpu ${AVGCPU:-0}%) | degeneracy=${QUALITY:-?} | tokens=${TOKENS:-0} | OOM=$OOM"
  echo "$SPEED|$ACCEPT|$PLACEMENT|$AVGCPU|$QUALITY|$OOM|$TOKENS|$MEANLEN|$FINISH"
}

# ── MTP tuning status plumbing ───────────────
# Both tuners (cmd_mtp_thorough and cmd_mtp_discover) and mtpcheck write
# /tmp/mtp_status_<model>.json on every exit path so cmd_bench can distinguish
# not_mtp / failed / stall / not_run / ok. Samples are accumulated line by line
# into a per-model TSV (so the EXIT trap, which runs in the tuning subshell, can
# read everything that was measured) and folded into the status JSON by
# write_mtp_status.
mtp_status_file() { echo "/tmp/mtp_status_${MODEL}.json"; }
mtp_sample_file() { echo "/tmp/mtp_samples_${MODEL}.tsv"; }

mtp_init_samples() {
  : > "$(mtp_sample_file)"
  MTP_DIE_STATUS=""
  MTP_DIE_REASON=""
  MTP_TUNED_NMAX="null"
  MTP_TUNED_PMIN="null"
  MTP_AB_DECISION="" MTP_AB_ON="" MTP_AB_OFF="" MTP_AB_SPEEDUP="" MTP_AB_ROUNDS="" MTP_AB_ON_SOURCE=""
}

# Append one measured sample to the per-model TSV.
# Fields (pipe-delimited): n_max p_min tps tokens placement accept degeneracy oom meanlen
mtp_add_sample() {
  printf '%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
    "${1:-}" "${2:-}" "${3:-0}" "${4:-0}" "${5:-}" "${6:-}" "${7:-}" "${8:-0}" "${9:-}" \
    >> "$(mtp_sample_file)"
}

# Write the status JSON from the collected samples. Args: status reason tuned_n_max tuned_p_min.
# tuned values may be 'null'. Best-effort; never let a status write fail a run.
mtp_write_status() {
  local SF; SF=$(mtp_status_file)
  MTP_STATUS="$1" MTP_REASON="$2" MTP_TN="$3" MTP_TP="$4" \
  MTP_AB_DEC="${MTP_AB_DECISION:-}" MTP_AB_ONV="${MTP_AB_ON:-}" MTP_AB_OFFV="${MTP_AB_OFF:-}" \
  MTP_AB_SPD="${MTP_AB_SPEEDUP:-}" MTP_AB_TIEV="$MTP_AB_TIE" MTP_AB_TSVF="/tmp/mtp_ab_${MODEL}.tsv" \
  MTP_AB_RND="${MTP_AB_ROUNDS:-}" MTP_AB_SRC="${MTP_AB_ON_SOURCE:-}" MTP_AB_CLR="$MTP_AB_CLEAR" \
  MTP_AB_KIND="${MTP_AB_KIND:-}" \
  MTP_SAMP="$(mtp_sample_file)" MTP_SF="$SF" python3 -c '
import json, os, datetime
samples = []
sf = os.environ["MTP_SAMP"]
if os.path.exists(sf):
    for ln in open(sf):
        p = ln.rstrip("\n").split("|")
        if len(p) < 9: continue
        def num(x):
            try: return int(x)
            except ValueError: pass
            try: return float(x)
            except ValueError: return x
        samples.append({
            "n_max": num(p[0]), "p_min": num(p[1]), "tps": num(p[2]),
            "tokens": num(p[3]), "placement": p[4] or None,
            "accept": num(p[5]), "degeneracy": num(p[6]),
            "oom": num(p[7]), "mean_draft_len": num(p[8]),
        })
def n_or_null(s):
    s = s.strip()
    if s == "" or s == "null": return None
    try: return int(s)
    except ValueError: pass
    try: return float(s)
    except ValueError: return None
out = {
    "status": os.environ["MTP_STATUS"],
    "reason": os.environ["MTP_REASON"] or None,
    "written_at": datetime.datetime.now().isoformat(),
    "placement_baseline": os.environ.get("MTP_BASE") or None,
    "tuned_n_max": n_or_null(os.environ["MTP_TN"]),
    "tuned_p_min": n_or_null(os.environ["MTP_TP"]),
    "samples": samples,
    "ab": None,
}
# MTP A/B: decision + both means + raw samples.
def fnum(x):
    try: return float(x)
    except (TypeError, ValueError): return None
if os.environ.get("MTP_AB_DEC"):
    ab_samples = []
    tsv = os.environ.get("MTP_AB_TSVF", "")
    if tsv and os.path.exists(tsv):
        for ln in open(tsv):
            p = ln.rstrip("\n").split("|")
            if len(p) < 6: continue
            ab_samples.append({"side": p[0], "tps": fnum(p[1]),
                               "tokens": int(fnum(p[2]) or 0), "placement": p[3] or None,
                               "oom": int(fnum(p[4]) or 0), "accept": fnum(p[5]),
                               "source": p[6] if len(p) > 6 else "ab"})
    out["ab"] = {
        "decision": os.environ["MTP_AB_DEC"],
        "drafter": os.environ.get("MTP_AB_KIND") or None,
        "on_tps": fnum(os.environ.get("MTP_AB_ONV")),
        "off_tps": fnum(os.environ.get("MTP_AB_OFFV")),
        "speedup": fnum(os.environ.get("MTP_AB_SPD")),
        "tie": fnum(os.environ.get("MTP_AB_TIEV")),
        "clear": fnum(os.environ.get("MTP_AB_CLR")),
        "rounds": int(fnum(os.environ.get("MTP_AB_RND")) or 0) or None,
        "on_source": os.environ.get("MTP_AB_SRC") or None,
        "samples": ab_samples,
    }
try:
    open(os.environ["MTP_SF"], "w").write(json.dumps(out))
except Exception:
    pass
' 2>/dev/null || true
}

# Called from each tuner's EXIT trap with the subshell's exit code. On success
# (rc 0) writes "ok" with the tuned values the tuner set on MTP_TUNED_NMAX/PMIN;
# on failure writes failed/stall as recorded by mtp_die / mtp_die_stall.
mtp_trap_exit() {
  local RC=$1
  if [ "$RC" -eq 0 ]; then
    mtp_write_status ok "${MTP_STATUS_NOTE:-}" "${MTP_TUNED_NMAX:-null}" "${MTP_TUNED_PMIN:-null}"
  else
    mtp_write_status "${MTP_DIE_STATUS:-failed}" "${MTP_DIE_REASON:-unknown failure}" null null
  fi
}
mtp_die()       { MTP_DIE_STATUS=failed; MTP_DIE_REASON="$1"; exit 1; }
mtp_die_stall() { MTP_DIE_STATUS=stall;   MTP_DIE_REASON="$1"; exit 1; }

# Generic ini key reader (echoes the value or empty).
read_ini_val() {
  python3 -c "
import re
with open('$INI') as f: c = f.read()
m = re.search(r'\['+re.escape('$MODEL')+r'\](.*?)(?=\n\[|\Z)', c, re.DOTALL)
sec = m.group(1) if m else ''
v = re.search(r'^\s*'+re.escape('$1')+r'\s*=\s*(\S+)', sec, re.MULTILINE)
print(v.group(1) if v else '')
"
}

# Drafter kind from the section's spec-type (draft-mtp -> mtp, draft-dflash -> dflash).
drafter_kind() {
  local SPEC K
  SPEC=$(read_ini_val spec-type)
  K=$(grep -oE 'draft-[a-z0-9]+' <<< "$SPEC" | head -1)
  echo "${K#draft-}"
}

# ── SUBCOMMAND: residency ───────────────────────────────────
# Fast GPU/CPU pre-check for a quant or model: load it once at the batch
# ladder's residency rung (batch 256 — the same rung cmd_bisect_discover uses to
# set MODE) and print the binary verdict from residency_probe. No bench JSON, no
# metrics, no tuning. The section is snapshotted and restored on EVERY exit path
# (Ctrl-C included), so models.ini is never left modified — it only reports.
# Use it to decide whether a quant fits in GPU before committing to a full
# bisect+bench (a non-resident quant never OOMs; -fit silently spills it to CPU).
# The restore state is global, not a cmd_residency local: the EXIT trap can fire
# after the function returns, when locals are out of scope (set -u would abort).
RESID_SNAP=""
RESID_RESTORED=0
resid_restore() {
  if [ "${RESID_RESTORED:-0}" -eq 1 ]; then return 0; fi
  if [ -n "$RESID_SNAP" ]; then
    restore_section "$RESID_SNAP" >/dev/null 2>&1 || true
    rm -f "$RESID_SNAP"
  fi
  RESID_RESTORED=1
  return 0
}
cmd_residency() {
  local CTX
  CTX=$(read_ctx)
  [ -z "$CTX" ] && { log "ERROR: ctx-size not found for [$MODEL]"; exit 1; }
  SERVED_GRACE=$(served_grace "$CTX")

  RESID_SNAP="/tmp/residency_section_$$.snap"
  RESID_RESTORED=0
  read_section > "$RESID_SNAP"
  # Restore on any exit (success, error, Ctrl-C) so models.ini is never changed.
  trap 'resid_restore' EXIT

  log "Model: $MODEL | ctx: $CTX | residency rung: batch 256"
  set_batch 256 >/dev/null
  restart

  local V
  V=$(residency_probe)

  log ""
  log "=== RESIDENCY ==="
  log "  $MODEL: $V (batch 256, ctx $CTX)"
  resid_restore
}

# ── SUBCOMMAND: ctxmax ──────────────────────────────────────
# Find the largest ctx-size at which an entry stays GPU-resident, at its own
# batch and MTP settings. The source section is copied verbatim into a probe
# section ([<src>-ctxmax], inserted after the source) and only the copy's
# ctx-size changes; the source is never touched. Bounds: the source's ctx-size
# (must be GPU, or the run stops) and the model's trained context (GGUF
# <arch>.context_length). Bisection in 1024-token steps, each step one restart:
# tiny_probe (OOM), a check that the server really allocated the requested ctx
# (n_ctx_slot, so a silent clamp cannot pass), then residency_probe (GPU/CPU).
# No saturation / long-decode confirm: the full suite run on the new entry does
# that (its bisect confirms the pick at ~99% ctx). On success the probe section is renamed
# after the new ctx (the source's -NNk suffix swapped, e.g. -64k → -112k); on
# any failure exit (Ctrl-C included) it is removed.
CTXMAX_PROBE=""
CTXMAX_DONE=0

# Print the model's trained context length from the GGUF header (empty if unknown).
gguf_ctx_train() {
  local M=$1 HF REPO QUANT
  HF=$(MODEL=$M read_ini_val hf)
  [ -z "$HF" ] && return 0
  REPO="${HF%%:*}"; QUANT=""
  [ "$HF" != "$REPO" ] && QUANT="${HF##*:}"
  python3 - "$ROOT/.local/llama-cpp_data/hub/models--${REPO/\//--}" "$QUANT" <<'EOF' 2>/dev/null || true
import glob, os, struct, sys
hub, quant = sys.argv[1], sys.argv[2]
ref = open(os.path.join(hub, 'refs', 'main')).read().strip()
files = sorted(f for f in glob.glob(os.path.join(hub, 'snapshots', ref, '*.gguf'))
               if 'mmproj' not in os.path.basename(f).lower())
if quant:
    q = quant.lower()
    files = [f for f in files if os.path.basename(f).lower().endswith(f'-{q}.gguf')
             or f'-{q}-00001-of-' in os.path.basename(f).lower()]
f = open(files[0], 'rb')
if f.read(4) != b'GGUF': sys.exit(1)
_ver, _ntensors, nkv = struct.unpack('<IQQ', f.read(20))
FIX = {0:1, 1:1, 2:2, 3:2, 4:4, 5:4, 6:4, 7:1, 10:8, 11:8, 12:8}
INT = {0:'<B', 1:'<b', 2:'<H', 3:'<h', 4:'<I', 5:'<i', 10:'<Q', 11:'<q'}
def rstr(): n, = struct.unpack('<Q', f.read(8)); return f.read(n).decode('utf-8', 'replace')
def skip(t):
    if t == 8: n, = struct.unpack('<Q', f.read(8)); f.seek(n, 1)
    elif t == 9:
        et, n = struct.unpack('<IQ', f.read(12))
        if et in FIX: f.seek(FIX[et] * n, 1)
        else:
            for _ in range(n): skip(et)
    else: f.seek(FIX[t], 1)
arch, vals = None, {}
for _ in range(nkv):
    k = rstr(); t, = struct.unpack('<I', f.read(4))
    if k == 'general.architecture' and t == 8: arch = rstr()
    elif k.endswith('.context_length') and t in INT:
        vals[k], = struct.unpack(INT[t], f.read(FIX[t]))
    else: skip(t)
v = vals.get(f'{arch}.context_length') or next(iter(vals.values()), None)
if v: print(v)
EOF
}

# Copy section $1 to a new section $2, inserted right after $1's last key line
# (so the comment block heading the next section stays with that section).
clone_section() {
  SRC=$1 DST=$2 INI=$INI python3 - <<'EOF'
import os, re
src, dst, ini = os.environ['SRC'], os.environ['DST'], os.environ['INI']
c = open(ini).read()
m = re.search(r'\[' + re.escape(src) + r'\](.*?)(?=\n\[|\Z)', c, re.DOTALL)
lines = m.group(1).split('\n')
last = max(i for i, l in enumerate(lines) if '=' in l and not l.strip().startswith((';', '#')))
body = '\n'.join(lines[:last + 1])
at = m.start(1) + len(body)
open(ini, 'w').write(c[:at] + '\n\n[' + dst + ']' + body + c[at:])
EOF
}

# Remove section $1 inserted by clone_section (its key lines only; any trailing
# comment lines belong to the next section and are kept).
drop_section() {
  DST=$1 INI=$INI python3 - <<'EOF'
import os, re
dst, ini = os.environ['DST'], os.environ['INI']
c = open(ini).read()
m = re.search(r'\n*\[' + re.escape(dst) + r'\](.*?)(?=\n\[|\Z)', c, re.DOTALL)
if not m: raise SystemExit
lines = m.group(1).split('\n')
keys = [i for i, l in enumerate(lines) if '=' in l and not l.strip().startswith((';', '#'))]
tail = '\n' + '\n'.join(lines[keys[-1] + 1:]) if keys else m.group(1)
open(ini, 'w').write(c[:m.start()] + tail + c[m.end():])
EOF
}

ctxmax_cleanup() {
  if [ "${CTXMAX_DONE:-0}" -eq 0 ] && [ -n "$CTXMAX_PROBE" ]; then
    drop_section "$CTXMAX_PROBE" >/dev/null 2>&1 || true
    log "  ctxmax: probe section [$CTXMAX_PROBE] removed"
  fi
  CTXMAX_DONE=1
}

# One step at ctx $1 on the probe section.
# Returns 0 = fits on GPU, 1 = does not (OOM / clamped / CPU), 2 = STALL.
ctxmax_try() {
  local C=$1
  log ""; log "--- ctx=$C ---"
  set_key ctx-size "$C" >/dev/null
  SERVED_GRACE=$(served_grace "$C")
  restart
  local RC=0
  tiny_probe || RC=$?
  if [ "$RC" -eq 2 ]; then return 2; fi
  if [ "$RC" -ne 0 ]; then log "  ctx=$C: OOM / load failure"; return 1; fi
  local GOT
  GOT=$(docker logs $DOCKER_LOG 2>&1 | tail -n +$((LOG_MARK + 1)) \
        | grep -oE "n_ctx_slot = [0-9]+" | tail -1 | grep -oE "[0-9]+" || true)
  if [ -n "$GOT" ] && [ "$GOT" -ne "$C" ]; then
    log "  ctx=$C: server allocated n_ctx_slot=$GOT, not $C — treating as not fitting"
    return 1
  fi
  local V
  V=$(residency_probe)
  if [ "$V" = "STALL" ]; then return 2; fi
  if [ "$V" != "GPU" ]; then log "  ctx=$C: $V-resident"; return 1; fi
  log "  ctx=$C: GPU-resident"
  return 0
}

cmd_ctxmax() {
  local SRC=$MODEL STEP=1024
  local CTX0 TRAIN
  CTX0=$(read_ctx)
  [ -z "$CTX0" ] && { log "ERROR: ctx-size not found for [$SRC]"; exit 1; }
  TRAIN=$(gguf_ctx_train "$SRC")
  [ -z "$TRAIN" ] && { log "ERROR: could not read the trained context from the GGUF for [$SRC]"; exit 1; }
  TRAIN=$((TRAIN / STEP * STEP))
  log "Model: $SRC | ctx: $CTX0 | trained ctx: $TRAIN | batch: $(read_batch) | MTP: $(read_ini_val spec-type)"
  if [ "$CTX0" -ge "$TRAIN" ]; then
    log "  [$SRC] is already at the trained context ($TRAIN) — nothing to search"
    return 0
  fi

  CTXMAX_PROBE="${SRC}-ctxmax"
  if grep -qF "[$CTXMAX_PROBE]" "$INI"; then
    log "ERROR: [$CTXMAX_PROBE] already exists in models.ini (left by a killed run?) — remove it first"
    exit 1
  fi
  CTXMAX_DONE=0
  clone_section "$SRC" "$CTXMAX_PROBE"
  trap 'ctxmax_cleanup' EXIT
  MODEL=$CTXMAX_PROBE
  log "  probe section [$CTXMAX_PROBE] created (copy of [$SRC])"

  local LO HI MID RC
  RC=0; ctxmax_try "$CTX0" || RC=$?
  [ "$RC" -eq 2 ] && { log "  STALL — aborting"; exit 2; }
  if [ "$RC" -ne 0 ]; then
    log "  [$SRC] is not GPU-resident at its own ctx ($CTX0) — no larger ctx will be; stopping"
    exit 1
  fi
  LO=$CTX0
  # Try the top of the range first: some entries fit the full trained ctx.
  RC=0; ctxmax_try "$TRAIN" || RC=$?
  [ "$RC" -eq 2 ] && { log "  STALL — aborting"; exit 2; }
  if [ "$RC" -eq 0 ]; then LO=$TRAIN; HI=$TRAIN; else HI=$TRAIN; fi
  while [ $((HI - LO)) -gt "$STEP" ]; do
    MID=$(( (LO + HI) / 2 / STEP * STEP ))
    [ "$MID" -le "$LO" ] && MID=$((LO + STEP))
    RC=0; ctxmax_try "$MID" || RC=$?
    [ "$RC" -eq 2 ] && { log "  STALL — aborting"; exit 2; }
    if [ "$RC" -eq 0 ]; then LO=$MID; else HI=$MID; fi
  done
  log ""; log "  bisect: largest GPU-resident ctx = $LO"

  if [ "$LO" -eq "$CTX0" ]; then
    log ""; log "=== CTXMAX: $SRC ==="
    log "  no ctx above $CTX0 stays GPU-resident — [$SRC] is already at its ceiling"
    return 0
  fi

  local NEW
  NEW=$(python3 -c "
import re, sys
src, k = sys.argv[1], int(sys.argv[2]) // 1024
new = re.sub(r'-\d+k(?=(-|$))', f'-{k}k', src, count=1)
print(new if new != src else f'{src}-{k}k')
" "$SRC" "$LO")
  if grep -qF "[$NEW]" "$INI"; then
    log "  [$NEW] already exists — keeping the result as [$CTXMAX_PROBE]"
    NEW=$CTXMAX_PROBE
  fi
  local WHY="$((LO + STEP)) does not fit"
  [ "$LO" -eq "$TRAIN" ] && WHY="the trained ctx"
  set_key ctx-size "$LO ; ctxmax pick (GPU-resident ceiling, ${STEP}-step; $WHY)" >/dev/null
  CTXMAX_PROBE_OLD=$CTXMAX_PROBE NEW=$NEW INI=$INI python3 -c "
import os
c = open(os.environ['INI']).read()
open(os.environ['INI'], 'w').write(c.replace('[' + os.environ['CTXMAX_PROBE_OLD'] + ']', '[' + os.environ['NEW'] + ']', 1))
"
  CTXMAX_DONE=1
  log ""; log "=== CTXMAX: $SRC ==="
  log "  max GPU-resident ctx: $LO (trained ctx $TRAIN, source ctx $CTX0, batch $(MODEL=$NEW read_batch))"
  log "  new entry: [$NEW] — a new family head (same hf, new ctx); run the full suite on it to record a bench"
  log "  (restart $SERVICE, or run the suite, before using it — the router reads models.ini only at start)"
}

# ── SUBCOMMAND: vision ──────────────────────────────────────
# Add a -vision entry for an existing one when its model can take images. The
# repo must ship an mmproj-*.gguf (HF file listing, else the local cache); then
# the section is copied to [<src>-vision] (inserted after the source, which is
# never modified) with no-mmproj = false, and the copy is tested with a real
# image request. The router downloads the projector on that first load. The copy
# is kept only if the image request is answered; a load OOM at the source's
# batch is retried once at batch 256 (the bisect's first rung). The new entry is
# its own family head (the projector costs VRAM), so it has no bench record
# until the full suite runs on it. On any failure exit the copy is removed.
# One result line per model goes to $VISION_RESULTS for the summary.
VISION_ENTRY=""
VISION_DONE=0
VISION_RESULTS="/tmp/bench_vision_results_$$"

vision_cleanup() {
  if [ "${VISION_DONE:-0}" -eq 0 ] && [ -n "$VISION_ENTRY" ]; then
    drop_section "$VISION_ENTRY" >/dev/null 2>&1 || true
    log "  vision: section [$VISION_ENTRY] removed"
  fi
  VISION_DONE=1
}

vision_result() { echo "$1|$2" >> "$VISION_RESULTS"; log "  $1: $2"; }

# Print the repo's mmproj file names (space-separated; empty = none), or
# "unknown" when neither the HF listing nor the local cache can answer.
repo_mmproj() {
  local HF REPO
  HF=$(read_ini_val hf)
  [ -z "$HF" ] && { echo unknown; return 0; }
  REPO="${HF%%:*}"
  curl -s --max-time 15 "https://huggingface.co/api/models/$REPO" 2>/dev/null \
    | HUB="$ROOT/.local/llama-cpp_data/hub/models--${REPO/\//--}" python3 -c "
import glob, json, os, sys
try:
    files = [s['rfilename'] for s in json.load(sys.stdin)['siblings']]
except Exception:
    snaps = glob.glob(os.path.join(os.environ['HUB'], 'snapshots', '*', '*'))
    if not snaps: print('unknown'); sys.exit()
    files = [os.path.basename(f) for f in snaps]
print(' '.join(sorted({os.path.basename(f) for f in files
                       if 'mmproj' in os.path.basename(f).lower() and f.endswith('.gguf')})))
"
}

# One image request on [$MODEL]. Returns 0 = answered, 1 = OOM / load failure,
# 3 = served but the image was refused (no projector loaded), 2 = STALL.
vision_probe() {
  python3 - "$MODEL" <<'EOF'
import base64, json, struct, sys, zlib
def chunk(t, d): return struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)
w = h = 256
raw = b''.join(b'\x00' + b'\xd0\x10\x10' * w for _ in range(h))   # solid red
png = (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0))
       + chunk(b'IDAT', zlib.compress(raw)) + chunk(b'IEND', b''))
url = 'data:image/png;base64,' + base64.b64encode(png).decode()
payload = {'model': sys.argv[1], 'max_tokens': 1024, 'messages': [{'role': 'user', 'content': [
    {'type': 'image_url', 'image_url': {'url': url}},
    {'type': 'text', 'text': 'What colour fills this image? Answer with one word.'}]}]}
json.dump(payload, open('/tmp/vision_payload.json', 'w'))
EOF
  local RC=0
  fire_request /tmp/vision_payload.json /tmp/vision_response.json "vision-probe" 900 || RC=$?
  [ "$RC" -eq 2 ] && return 2
  wait "$FIRE_PID" 2>/dev/null || true
  if [ "$(oom_count_since_mark)" -gt 0 ]; then
    log "  OOM: $(oom_since_mark | head -1)"
    return 1
  fi
  local OUT
  RC=0
  OUT=$(python3 - 2>&1 <<'EOF'
import json, sys
try:
    d = json.load(open('/tmp/vision_response.json'))
except Exception:
    print('  vision-probe: no JSON response', file=sys.stderr); sys.exit(1)
if 'choices' not in d:
    msg = json.dumps(d.get('error', d))[:300]
    print('  vision-probe: refused: ' + msg, file=sys.stderr)
    sys.exit(3 if any(k in msg.lower() for k in ('image', 'multimodal', 'mmproj')) else 1)
m = d['choices'][0].get('message', {})
text = ((m.get('content') or '') + ' ' + (m.get('reasoning_content') or '')).lower()
print('  vision-probe: answered (%s) — %r' % ('saw red' if 'red' in text else 'did not name the colour',
                                             (m.get('content') or '').strip()[:80]), file=sys.stderr)
EOF
) || RC=$?
  log "$OUT"
  return "$RC"
}

# The copied batch and spec-* values were tuned without the projector. Note that
# on each line until the full suite retunes them (set_batch / set_key rewrite the
# whole line, so the note goes away with the first tuned value).
vision_mark_untuned() {
  SRC=$1 MODEL=$MODEL INI=$INI python3 - <<'EOF'
import os, re
src, model, ini = os.environ['SRC'], os.environ['MODEL'], os.environ['INI']
c = open(ini).read()
m = re.search(r'(\[' + re.escape(model) + r'\])(.*?)(?=\n\[|\Z)', c, re.DOTALL)
note = '; from [%s], untuned with the projector — run bench.sh all %s' % (src, model)
out = []
for line in m.group(2).split('\n'):
    # Numeric keys only: inline comments after a number are already used here
    # (discover pick, ctxmax pick); none follow a string value like spec-type.
    if re.match(r'\s*(u?batch-size|spec-draft-n-max|spec-draft-p-min)\s*=', line):
        line = line.split(';')[0].rstrip() + ' ' + note
    out.append(line)
open(ini, 'w').write(c[:m.start(2)] + '\n'.join(out) + c[m.end(2):])
EOF
}

cmd_vision() {
  local SRC=$MODEL NAME="${MODEL}-vision"
  case "$SRC" in *-vision) vision_result "$SRC" "skipped (already a vision entry)"; return 0 ;; esac
  if [ "$(read_ini_val no-mmproj)" = "false" ]; then
    vision_result "$SRC" "skipped (no-mmproj = false already: it loads the projector)"; return 0
  fi
  if grep -qF "[$NAME]" "$INI"; then
    vision_result "$SRC" "skipped ([$NAME] already exists)"; return 0
  fi
  local MMPROJ
  MMPROJ=$(repo_mmproj)
  log "Model: $SRC | hf: $(read_ini_val hf) | mmproj: ${MMPROJ:-none}"
  if [ "$MMPROJ" = "unknown" ]; then
    vision_result "$SRC" "skipped (could not list the repo's files)"; return 0
  fi
  if [ -z "$MMPROJ" ]; then
    vision_result "$SRC" "no vision (the repo ships no mmproj)"; return 0
  fi

  local CTX
  CTX=$(read_ctx)
  SERVED_GRACE=$(served_grace "${CTX:-0}")
  VISION_ENTRY=$NAME; VISION_DONE=0
  clone_section "$SRC" "$NAME"
  trap 'vision_cleanup' EXIT
  MODEL=$NAME
  set_key no-mmproj false >/dev/null
  log "  section [$NAME] created (copy of [$SRC], no-mmproj = false)"
  # The routers are offline; download the mmproj (not fetched for text-only
  # entries) with one online load before the test.
  fetch_model "$NAME" || { vision_result "$SRC" "failed (could not download the mmproj)"; exit 1; }

  local RC=0
  restart
  vision_probe || RC=$?
  if [ "$RC" -eq 1 ]; then
    log "  load failed at batch $(read_batch) — retrying at batch 256"
    set_batch 256 >/dev/null
    RC=0; restart; vision_probe || RC=$?
  fi
  case "$RC" in
    0) vision_mark_untuned "$SRC"
       VISION_DONE=1
       vision_result "$SRC" "added [$NAME] (batch $(read_batch); own family head — run 'bench.sh all $NAME')" ;;
    2) vision_result "$SRC" "STALL (model never served)"; exit 2 ;;
    3) vision_result "$SRC" "no vision (the image was refused with the projector enabled)"; exit 1 ;;
    *) vision_result "$SRC" "failed (load / OOM even at batch 256)"; exit 1 ;;
  esac
}

# ── SUBCOMMAND: mtpcheck ────────────────────────────────────
# Empirically determine MTP capability, write spec-type to models.ini.
# Exit 0 = MTP-capable (spec-type left set), 1 = not MTP (config restored).
# Writes {"status":"not_mtp"} when the model is not MTP-capable.
# detect_mtp is run in a subshell because it exits (not returns) on the
# not-capable paths; we need its exit code so we can stamp the status file.
cmd_mtpcheck() {
  # clear any prior status BEFORE detection, so the file can only ever
  # describe this run. detect_mtp writes a status only on its own STALL path —
  # its other four failure exits (no MTP layers, MTP-context OOM, probe failed
  # twice, MTP did not engage) leave whatever was there before. Without this, a
  # stall recorded while the weights were still downloading would be re-read on
  # the next run and skip a model that is simply not MTP, permanently.
  rm -f "$(mtp_status_file)"
  if ( detect_mtp ); then
    # MTP-capable: stamp a fresh not_run status so a later cmd_bench that runs
    # without mtp tuning (or after a crash) does not report a stale prior tune as
    # ok. cmd_mtp overwrites this with ok/failed on a real tune.
    MTP_STAT="$(mtp_status_file)" python3 -c "
import json, os, datetime
open(os.environ['MTP_STAT'],'w').write(json.dumps({'status':'not_run','written_at':datetime.datetime.now().isoformat()}))
" 2>/dev/null || true
    return 0
  else
    # Check if detect_mtp wrote a stall status (it catches STALL itself and writes
    # to the status file before exit 2). Return 2 so callers can skip the model
    # rather than recording it as non-MTP.
    local SF; SF=$(mtp_status_file)
    if [ -f "$SF" ] && grep -q '"stall"' "$SF" 2>/dev/null; then
      log "  mtpcheck: STALL (model never served — network/download failure)"
      # Clear MTP_DIE_STATUS so the EXIT trap does not overwrite the stall status
      # file with "not_mtp".
      MTP_DIE_STATUS=""
      return 2
    fi
    # keep the reason detect_mtp left (e.g. mtp_spills from its placement gate)
    MTP_STAT="$SF" python3 -c "
import json, os, datetime
reason = None
try:
    prev = json.load(open(os.environ['MTP_STAT']))
    if prev.get('status') == 'not_mtp': reason = prev.get('reason')
except Exception: pass
d = {'status':'not_mtp','written_at':datetime.datetime.now().isoformat()}
if reason: d['reason'] = reason
open(os.environ['MTP_STAT'],'w').write(json.dumps(d))
" 2>/dev/null || true
    return 1
  fi
}

# Remove a key (and its whole line) from the model's section in models.ini.
# Used by mtpverify to clear spec-type (MTP-off) without disturbing siblings.
del_key() {
  local KEY=$1
  python3 -c "
import re, sys
key='$KEY'; model='$MODEL'; ini='$INI'
with open(ini) as f: content = f.read()
m = re.search(r'(\['+re.escape(model)+r'\])(.*?)(?=\n\[|\Z)', content, re.DOTALL)
if not m: print('ERROR: section not found'); sys.exit(1)
section = m.group(2)
kept = [ln for ln in section.split('\n') if not re.match(r'\s*'+re.escape(key)+r'\s*=', ln)]
with open(ini, 'w') as f:
    f.write(content[:m.start(2)] + '\n'.join(kept) + content[m.end(2):])
print('  removed ' + key)
"
}

# ── SUBCOMMAND: mtpverify (diagnostic, premise test) ────────
# Not part of the suite. Empirically checks whether speculative decoding (MTP)
# changes the sampled output distribution. Two restarts on the SAME model:
#   run 1: spec-type removed (MTP off), run 2: spec-type=draft-mtp (MTP on).
# Both requests use temperature=0, seed=42, logprobs=true, top_logprobs=10,
# max_tokens=1024 and the identical prompt (passed via env var, not spliced).
#
# Criterion is OFF-only. The OFF (no-speculation) run is the reference sampler
# and carries real probabilities at every position; the server does NOT populate
# probabilities for speculatively-accepted tokens in the ON run (they carry a
# placeholder, so any number read from tops_on[d] at such a position is invalid).
# At the first differing token index d:
#   gap_off  = lp_off[d](off-chosen) − lp_off[d](on-chosen)
# PASS      if on-chosen ∈ OFF top-10 at d  AND  gap_off < MTP_TIE_NATS
# FAIL      otherwise — the ON run chose a token the reference distribution
#           considered clearly worse.
# REPORT    gap_on and top-5 overlap only when the ON run has real probabilities
#           at d (non-empty tops_on[d]); never gate on them.
# DRIFT     mean |lp_off − lp_on| over positions i<d where the ON run has real
#           probabilities; print "n/a" if none.
cmd_mtpverify() {
  local CTX=$(read_ctx)
  SERVED_GRACE=$(served_grace "$CTX")
  log ""; log "=== MTP VERIFY: $MODEL ==="

  # Snapshot and restore the whole section on every exit (Ctrl-C included) so a
  # run can never leave spec-type removed from a production entry. SNAP is a
  # global (not local) so it stays in scope when the subshell EXIT trap fires.
  MTPV_SNAP=/tmp/mtpverify_section_${MODEL}.snap
  read_section > "$MTPV_SNAP"
  trap 'RC=$?; [ -f "$MTPV_SNAP" ] && restore_section "$MTPV_SNAP" >/dev/null 2>&1; exit $RC' EXIT

  export MTPV_PROMPT="Write a detailed technical report on the history of computing, covering its major eras in chronological order."
  local MAX_TOK=1024
  local OFF_JSON=/tmp/mtpv_${MODEL}_off.json
  local ON_JSON=/tmp/mtpv_${MODEL}_on.json

  # ── Shared deterministic request runner (fires against the CURRENT config) ──
  mtpv_request() {
    local OUT=$1 LABEL=$2
    python3 -c "
import json, os
payload = {'model':'$MODEL','messages':[{'role':'user','content':os.environ['MTPV_PROMPT']}],'max_tokens':$MAX_TOK,'temperature':0,'seed':42,'logprobs':True,'top_logprobs':10}
with open('${OUT}.payload','w') as f: json.dump(payload, f)
"
    fire_request "${OUT}.payload" "$OUT" "mtpverify-$LABEL" "$(adaptive_timeout $MAX_TOK)"
    local RC=$?
    if [ "$RC" -eq 2 ]; then
      log "  STALL on $LABEL run — aborting (network/HF fetch)"
      return 2
    fi
    wait "$FIRE_PID" 2>/dev/null || true
    return 0
  }

  # ── Run 1: MTP off ──
  log "  Run 1: MTP OFF (spec-type removed)"
  del_key spec-type
  restart
  if ! mtpv_request "$OFF_JSON" off; then return 1; fi
  local OOM_OFF=$(oom_count_since_mark)

  # ── Run 2: MTP on ──
  log "  Run 2: MTP ON (spec-type=draft-mtp)"
  set_key spec-type draft-mtp
  restart
  if ! mtpv_request "$ON_JSON" on; then return 1; fi
  local OOM_ON=$(oom_count_since_mark)

  # ── Optional control: MTP off at batch/2 vs MTP off at current batch ──
  # Same near-tie signature with no MTP involved → proof the flip class is not an
  # MTP effect. Non-gating. Enable with MTPV_CONTROL=1.
  local CTRL_RESULT=""
  if [ "${MTPV_CONTROL:-0}" -eq 1 ]; then
    local CUR_B=$(read_batch)
    local HALF_B=$(( CUR_B / 2 / 64 * 64 ))
    [ "$HALF_B" -lt 64 ] && HALF_B=64
    log "  CONTROL: MTP off at batch=$HALF_B vs batch=$CUR_B (non-gating)"
    local C1=/tmp/mtpv_${MODEL}_ctl1.json C2=/tmp/mtpv_${MODEL}_ctl2.json
    del_key spec-type
    set_batch "$HALF_B"; restart
    mtpv_request "$C1" "ctl1"; local O1=$(oom_count_since_mark)
    set_batch "$CUR_B"; restart
    mtpv_request "$C2" "ctl2"; local O2=$(oom_count_since_mark)
    CTRL_RESULT=$(MTPV_A="$C1" MTPV_B="$C2" MTPV_TIE=$MTP_TIE_NATS python3 -c "
import json, os
def load(p):
    d=json.load(open(p)); ch=d['choices'][0]
    lp=ch['logprobs']['content']
    ids=[t['id'] for t in lp]
    tops=[{x['id']:x['logprob'] for x in t.get('top_logprobs',[])} for t in lp]
    chos=[t['logprob'] for t in lp]
    return ids, tops, chos
a=load(os.environ['MTPV_A']); b=load(os.environ['MTPV_B'])
ia,ta,ca=a; ib,tb,cb=b
d=next((i for i in range(min(len(ia),len(ib))) if ia[i]!=ib[i]),None)
out='  CONTROL: '
if d is None: out+='identical (%d tokens)'%min(len(ia),len(ib))
else:
    # OFF-only gap (both runs are OFF; treat run A's distribution as reference)
    if ib[d] in ta[d]:
        gap=ca[d]-ta[d][ib[d]]
        out+='divergence at %d; reference chose id %d lp %.3f, other id %d lp %.3f → gap=%.3f'%(d, ia[d], ca[d], ib[d], ta[d][ib[d]], gap)
    else:
        out+='divergence at %d; other-chosen id %d absent from reference top-10'%(d, ib[d])
print(out)
")
  fi

  # ── Compare with the OFF-only margin criterion ──
  python3 -c "
import json, os
MTPV_OFF='$OFF_JSON'; MTPV_ON='$ON_JSON'
MTP_TIE=float($MTP_TIE_NATS)
def load(p):
    d=json.load(open(p))
    if 'choices' not in d or not d['choices']: return None, None, None
    ch=d['choices'][0]
    lp=ch.get('logprobs',{})
    cont=lp.get('content',[]) if isinstance(lp,dict) else []
    ids=[t.get('id') for t in cont]
    # tops: dict token_id -> logprob (may be empty at draft-accepted positions on the ON run)
    tops=[]
    for t in cont:
        tl=t.get('top_logprobs',[])
        tops.append({x.get('id'):x.get('logprob') for x in tl})
    spd=d.get('timings',{}).get('predicted_per_second',0)
    return ids, tops, spd

ids_off, tops_off, spd_off = load(MTPV_OFF)
ids_on,  tops_on,  spd_on  = load(MTPV_ON)

if ids_off is None or ids_on is None:
    print('  RESULT: could not parse token ids (off=%s on=%s)' % (ids_off is None, ids_on is None))
else:
    n = min(len(ids_off), len(ids_on))
    d = next((i for i in range(n) if ids_off[i] != ids_on[i]), None)

    # drift: mean |chosen_lp_off[i] - chosen_lp_on[i]| over i<d where the ON run has
    # REAL probabilities (non-empty tops_on[i]); skip placeholder positions.
    drift_sum=0.0; drift_cnt=0
    for i in range(min(n, d if d is not None else n)):
        if tops_on[i] and ids_off[i] in tops_off[i] and ids_on[i] in tops_on[i]:
            lo=tops_off[i].get(ids_off[i]); ln=tops_on[i].get(ids_on[i])
            if lo is not None and ln is not None:
                drift_sum += abs(lo-ln); drift_cnt += 1
    drift = (drift_sum/drift_cnt) if drift_cnt else None

    print('  off: %d tokens, %.1f t/s | on: %d tokens, %.1f t/s' % (len(ids_off), spd_off, len(ids_on), spd_on))
    if d is None:
        print('  RESULT: PASS (identical over common prefix, %d tokens)' % min(len(ids_off), len(ids_on)))
    else:
        off_chosen = ids_off[d]; on_chosen = ids_on[d]
        lp_off_off = tops_off[d].get(off_chosen)
        lp_off_on  = tops_off[d].get(on_chosen)
        in_top10 = (on_chosen in tops_off[d])
        # ON-side numbers are reported only when real (non-empty tops_on[d]); never gated.
        on_real = bool(tops_on[d])
        gap_on = None; overlap = None
        if on_real:
            lp_on_on=tops_on[d].get(on_chosen); lp_on_off=tops_on[d].get(off_chosen)
            if lp_on_on is not None and lp_on_off is not None: gap_on = lp_on_on - lp_on_off
            s5_off=set(list(tops_off[d].keys())[:5]); s5_on=set(list(tops_on[d].keys())[:5])
            overlap = len(s5_off & s5_on)

        if not in_top10 or lp_off_off is None or lp_off_on is None:
            print('  divergence at token %d' % d)
            print('    off chose id %s lp %s ; on-chosen id %s present in OFF top-10: %s' % (off_chosen, ('%.4f'%lp_off_off) if lp_off_off is not None else 'n/a', on_chosen, in_top10))
            print('  RESULT: FAIL — on-run chose a token the reference (OFF) distribution did not rank in its top 10')
        else:
            gap_off = lp_off_off - lp_off_on
            ok = (in_top10 and gap_off < MTP_TIE)
            verdict = 'PASS' if ok else 'FAIL'
            print('  divergence at token %d' % d)
            print('    off chose id %s lp %.4f ; on-chosen id %s lp %.4f (OFF top-10 rank) → gap_off=%.4f' % (off_chosen, lp_off_off, on_chosen, lp_off_on, gap_off))
            if on_real and gap_on is not None and overlap is not None:
                print('    on-side (real probs present): gap_on=%.4f  overlap(top5)=%d' % (gap_on, overlap))
            else:
                print('    on-side: no real probabilities at d (draft-accepted position); not gated')
            drift_str = ('%.4f'%drift) if drift is not None else 'n/a'
            print('    drift(prefix, real ON probs)=%s' % drift_str)
            print('  RESULT: %s (on-chosen ∈ OFF top-10 AND gap_off < %.2f)' % (verdict, MTP_TIE))
            if ok: print('  Premise holds: divergence is a near-tie flip under kernel logit noise.')
            else:  print('  WARNING: on-run chose a token the reference distribution considered clearly worse — output distribution appears to change.')
"
  log "  OOM: off=$OOM_OFF on=$OOM_ON (should be 0 both)"
  [ -n "$CTRL_RESULT" ] && log "$CTRL_RESULT"
  log "  MTP verify complete. Original spec-type state restored."
}

# ── MTP tuning: THOROUGH variant (old exhaustive tuner) ─────
# Empirically determines optimal n_max and p_min per model. This is the OLD
# quality-gated, fail-hard, exhaustive tuner (Phase 1 confirm + Phase 3 strict
# degeneracy confirm). Kept verbatim (plus the status-file writes that apply
# to both tuners) and dispatched only for --thorough / the default this step.
# Phase 1: n_max sweep {2,3,4,5} at p_min=0.7 (speed axis).
# Phase 2: p_min sweep {0.5-0.9} at winning n_max (quality axis).
# Phase 3: final confirm (strict degeneracy gate).
# Total: 4 + 5 + 1 = 10 runs (~12-15 min).
cmd_mtp_thorough() {
  if ! grep -q "spec-type.*draft-" <(read_section); then
    echo "  ERROR: $MODEL has no spec-type=draft-* — run 'bench.sh mtpcheck $MODEL' first"
    exit 1
  fi
  local CTX=$(read_ctx)
  SERVED_GRACE=$(served_grace "$CTX")

  # Snapshot original n_max/p_min so a failed run restores the pre-run config
  # (mirrors cmd_bisect's restore_batch EXIT trap).
  local ORIG_NMAX ORIG_PMIN
  ORIG_NMAX=$(read_ini_val spec-draft-n-max)
  ORIG_PMIN=$(read_ini_val spec-draft-p-min)
  local RESTORED=0
  restore_mtp() {
    [ "${RESTORED:-0}" -eq 1 ] && return
    RESTORED=1
    log "  Restoring original spec-draft-n-max=${ORIG_NMAX:-unset} spec-draft-p-min=${ORIG_PMIN:-unset} (run did not complete)"
    [ -n "${ORIG_NMAX:-}" ] && set_key spec-draft-n-max "$ORIG_NMAX" >/dev/null 2>&1
    [ -n "${ORIG_PMIN:-}" ] && set_key spec-draft-p-min "$ORIG_PMIN" >/dev/null 2>&1
  }
  # On failure restore the ini AND stamp the status file; on success (rc 0) the
  # ok status is written explicitly below (this tuner clears the trap).
  trap 'RC=$?; if [ "$RC" -ne 0 ]; then restore_mtp; fi; mtp_trap_exit "$RC" || true; exit $RC' EXIT

  mtp_init_samples
  log ""; log "Model: $MODEL | ctx: $CTX | mode: THOROUGH"

  # ── placement baseline (same rule as cmd_mtp_discover). ──
  # On a CPU-compute MTP model, `CPU` is the baseline at every batch, not a draft
  # spill, so the four gates below must not reject on placement. Resolve from the
  # same-day discover JSON mode; else from the first measured sample (the sweep set
  # is sorted, so the smallest n_max — a smaller n_max cannot spill where a larger
  # one does not). BASE_PLACEMENT empty until known →
  # treated as GPU (legacy behaviour) until a sample establishes it. placement_ok
  # is base-aware: a CPU baseline never rejects on placement.
  local BASE_PLACEMENT="${MTP_BASE:-}"
  local DISC_MODE="" DISC_DAY=""
  if [ -z "$BASE_PLACEMENT" ] && [ -f "/tmp/discover_${MODEL}.json" ]; then
    DISC_MODE=$(python3 -c "import json;print(json.load(open('/tmp/discover_${MODEL}.json')).get('mode',''))" 2>/dev/null || echo "")
    DISC_DAY=$(python3 -c "import json;print(json.load(open('/tmp/discover_${MODEL}.json')).get('written_at','')[:10])" 2>/dev/null || echo "")
    if [ "$DISC_DAY" = "$(date +%Y-%m-%d)" ] && { [ "$DISC_MODE" = "GPU" ] || [ "$DISC_MODE" = "CPU" ]; }; then
      BASE_PLACEMENT=$DISC_MODE
      export MTP_BASE="$BASE_PLACEMENT"
      log "  placement baseline: $BASE_PLACEMENT (discover JSON mode, same-day)"
    fi
  fi
  placement_ok() { [ "${BASE_PLACEMENT:-GPU}" = "CPU" ] || [ "$1" != "CPU" ]; }

  # ── Phase 1: n_max sweep {2,3,4,5} at p_min=0.7 (speed axis) ──
  local NMAX_VALUES="2 3 4 5"
  local SWEEP_PMIN=0.7
  local WIN_NMAX=0 WIN_SPEED=0
  declare -A NMAX_RESULTS
  log ""; log "=== PHASE 1: n_max SWEEP (p_min=$SWEEP_PMIN) ==="
  for N in $NMAX_VALUES; do
    set_key spec-draft-n-max "$N"
    set_key spec-draft-p-min "$SWEEP_PMIN"
    restart
    local RESULT SPEED ACC PLACEMENT AVGCPU QUALITY OOM TOKENS MEANLEN FINISH
    RESULT=$(run_decode_test "n_max=$N, p_min=$SWEEP_PMIN")
    local DEC_RC=$?
    if [ "$DEC_RC" -eq 2 ]; then
      log ""; log "  STALL during n_max=$N sweep — network/HF fetch, aborting tune"
      mtp_die_stall "STALL during n_max=$N sweep"
    fi
    IFS='|' read -r SPEED ACC PLACEMENT AVGCPU QUALITY OOM TOKENS MEANLEN FINISH <<< "$RESULT"
    mtp_add_sample "$N" "$SWEEP_PMIN" "$SPEED" "$TOKENS" "$PLACEMENT" "$ACC" "$QUALITY" "$OOM" "$MEANLEN"
    NMAX_RESULTS[$N]="$SPEED|$ACC|$PLACEMENT|$QUALITY|$OOM|$TOKENS|$MEANLEN"
    # if no discover-JSON baseline, the first measured sample establishes it.
    if [ -z "$BASE_PLACEMENT" ] && { [ "$PLACEMENT" = "GPU" ] || [ "$PLACEMENT" = "CPU" ]; }; then
      BASE_PLACEMENT=$PLACEMENT
      export MTP_BASE="$BASE_PLACEMENT"
      if [ "$BASE_PLACEMENT" = "CPU" ]; then
        log "  placement baseline: CPU (CPU-compute model; placement is not a gate)"
      else
        log "  placement baseline: GPU (from first measured sample n_max=$N)"
      fi
    fi
    # Quality gate: reject clearly degenerate (degeneracy > 0.15).
    local QUAL_OK=0
    python3 -c "exit(0 if float(${QUALITY:-1}) < 0.15 else 1)" 2>/dev/null && QUAL_OK=1
    if [ "$OOM" -eq 0 ] && placement_ok "$PLACEMENT" && [ "$QUAL_OK" -eq 1 ]; then
      if python3 -c "exit(0 if float($SPEED) > float($WIN_SPEED) else 1)" 2>/dev/null; then
        WIN_NMAX=$N; WIN_SPEED=$SPEED
      fi
    fi
  done
  if [ "$WIN_NMAX" -eq 0 ]; then
    log ""; log "  No n_max passed all filters (OOM/degenerate/placement) — failing model, no auto fallback"
    mtp_die "no n_max passed all filters (OOM/degenerate/placement)"
  fi
  log ""; log "  PHASE 1 WINNER: n_max=$WIN_NMAX"

  # ── Phase 1 confirm: strict re-check of n_max winner at sweep p_min ──
  # Converts the single-sample n_max pick to a two-sample-agree gate (same fail-hard philosophy as Phase 3).
  log ""; log "=== PHASE 1 CONFIRM (n_max=$WIN_NMAX, p_min=$SWEEP_PMIN) ==="
  set_key spec-draft-n-max "$WIN_NMAX"
  set_key spec-draft-p-min "$SWEEP_PMIN"
  restart
  local CONFIRM1_RESULT CONFIRM1_SPEED CONFIRM1_QUALITY CONFIRM1_OOM CONFIRM1_PLACEMENT
  CONFIRM1_RESULT=$(run_decode_test "n_max=$WIN_NMAX, p_min=$SWEEP_PMIN (phase-1 confirm)")
  local CONFIRM1_RC=$?
  if [ "$CONFIRM1_RC" -eq 2 ]; then
    log ""; log "  STALL during phase-1 confirm — aborting tune"
    mtp_die_stall "STALL during phase-1 confirm"
  fi
  IFS='|' read -r CONFIRM1_SPEED CONFIRM1_ACCEPT CONFIRM1_PLACEMENT _ CONFIRM1_QUALITY CONFIRM1_OOM CONFIRM1_TOKENS CONFIRM1_MEANLEN _ <<< "$CONFIRM1_RESULT"
  mtp_add_sample "$WIN_NMAX" "$SWEEP_PMIN" "$CONFIRM1_SPEED" "$CONFIRM1_TOKENS" "$CONFIRM1_PLACEMENT" "$CONFIRM1_ACCEPT" "$CONFIRM1_QUALITY" "$CONFIRM1_OOM" "$CONFIRM1_MEANLEN"
  log "  Phase-1 confirm: decode=${CONFIRM1_SPEED} t/s | degeneracy=${CONFIRM1_QUALITY} | OOM=$CONFIRM1_OOM"

  # Strict gate: same criteria as Phase 3 confirm.
  local CONFIRM1_CLEAN=0
  python3 -c "exit(0 if float(${CONFIRM1_QUALITY:-1}) < 0.05 else 1)" 2>/dev/null && CONFIRM1_CLEAN=1
  if [ "$CONFIRM1_OOM" -eq 0 ] && placement_ok "$CONFIRM1_PLACEMENT" && [ "$CONFIRM1_CLEAN" -eq 1 ]; then
    log "  Phase-1 confirm PASSED (degeneracy=${CONFIRM1_QUALITY} < 0.05)"
  else
    log "  Phase-1 confirm FAILED (degeneracy=${CONFIRM1_QUALITY:-?}) — failing model, no auto fallback"
    mtp_die "phase-1 confirm failed (degeneracy=${CONFIRM1_QUALITY:-?})"
  fi

  # ── Phase 2: p_min sweep {0.5,0.6,0.7,0.8,0.9} at winning n_max ──
  local PMIN_VALUES="0.5 0.6 0.7 0.8 0.9"
  local WIN_PMIN=0 WIN_PMIN_SPEED=0
  declare -A PMIN_RESULTS
  log ""; log "=== PHASE 2: p_min SWEEP (n_max=$WIN_NMAX) ==="
  for P in $PMIN_VALUES; do
    set_key spec-draft-n-max "$WIN_NMAX"
    set_key spec-draft-p-min "$P"
    restart
    local RESULT SPEED ACC PLACEMENT AVGCPU QUALITY OOM TOKENS MEANLEN FINISH
    RESULT=$(run_decode_test "n_max=$WIN_NMAX, p_min=$P")
    local DEC_RC=$?
    if [ "$DEC_RC" -eq 2 ]; then
      log ""; log "  STALL during p_min=$P sweep — network/HF fetch, aborting tune"
      mtp_die_stall "STALL during p_min=$P sweep"
    fi
    IFS='|' read -r SPEED ACC PLACEMENT AVGCPU QUALITY OOM TOKENS MEANLEN FINISH <<< "$RESULT"
    mtp_add_sample "$WIN_NMAX" "$P" "$SPEED" "$TOKENS" "$PLACEMENT" "$ACC" "$QUALITY" "$OOM" "$MEANLEN"
    PMIN_RESULTS[$P]="$SPEED|$ACC|$PLACEMENT|$QUALITY|$OOM|$TOKENS|$MEANLEN"
    # Quality gate: reject clearly degenerate (degeneracy > 0.15).
    local QUAL_OK=0
    python3 -c "exit(0 if float(${QUALITY:-1}) < 0.15 else 1)" 2>/dev/null && QUAL_OK=1
    if [ "$OOM" -eq 0 ] && placement_ok "$PLACEMENT" && [ "$QUAL_OK" -eq 1 ]; then
      if python3 -c "exit(0 if float($SPEED) > float($WIN_PMIN_SPEED) else 1)" 2>/dev/null; then
        WIN_PMIN=$P; WIN_PMIN_SPEED=$SPEED
      fi
    fi
  done
  if [ "$WIN_PMIN" -eq 0 ]; then
    log ""; log "  No p_min passed all filters (OOM/degenerate/CPU) — failing model, no auto fallback"
    mtp_die "no p_min passed all filters (OOM/degenerate/placement)"
  fi
  log ""; log "  PHASE 2 WINNER: p_min=$WIN_PMIN"

  # ── Phase 3: final confirm (strict degeneracy gate) ──
  local FINAL_NMAX=$WIN_NMAX FINAL_PMIN=$WIN_PMIN
  log ""; log "=== PHASE 3: FINAL CONFIRM (n_max=$FINAL_NMAX, p_min=$FINAL_PMIN) ==="
  set_key spec-draft-n-max "$FINAL_NMAX"
  set_key spec-draft-p-min "$FINAL_PMIN"
  restart
  local CONFIRM_RESULT CONFIRM_SPEED CONFIRM_QUALITY CONFIRM_OOM CONFIRM_PLACEMENT
  CONFIRM_RESULT=$(run_decode_test "n_max=$FINAL_NMAX, p_min=$FINAL_PMIN (final confirm)")
  local CONFIRM_RC=$?
  if [ "$CONFIRM_RC" -eq 2 ]; then
    log ""; log "  STALL during final confirm — aborting tune"
    mtp_die_stall "STALL during final confirm"
  fi
  IFS='|' read -r CONFIRM_SPEED CONFIRM_ACCEPT CONFIRM_PLACEMENT _ CONFIRM_QUALITY CONFIRM_OOM CONFIRM_TOKENS CONFIRM_MEANLEN _ <<< "$CONFIRM_RESULT"
  mtp_add_sample "$FINAL_NMAX" "$FINAL_PMIN" "$CONFIRM_SPEED" "$CONFIRM_TOKENS" "$CONFIRM_PLACEMENT" "$CONFIRM_ACCEPT" "$CONFIRM_QUALITY" "$CONFIRM_OOM" "$CONFIRM_MEANLEN"
  log "  Final confirm: decode=${CONFIRM_SPEED} t/s | degeneracy=${CONFIRM_QUALITY} | OOM=$CONFIRM_OOM"

  # Strict gate: < 0.05 = clean PASS; >= 0.05 = fail (no runner-up fallback).
  local CONFIRM_CLEAN=0
  python3 -c "exit(0 if float(${CONFIRM_QUALITY:-1}) < 0.05 else 1)" 2>/dev/null && CONFIRM_CLEAN=1
  if [ "$CONFIRM_OOM" -eq 0 ] && placement_ok "$CONFIRM_PLACEMENT" && [ "$CONFIRM_CLEAN" -eq 1 ]; then
    log "  Final confirm PASSED (degeneracy=${CONFIRM_QUALITY} < 0.05)"
  else
    log "  Final confirm FAILED (degeneracy=${CONFIRM_QUALITY:-?}) — failing model, no auto fallback"
    mtp_die "final confirm failed (degeneracy=${CONFIRM_QUALITY:-?})"
  fi

  # ── Apply winners (success path — trap will not restore) ──
  trap - EXIT
  log ""; log "=== APPLYING WINNERS ==="
  set_key spec-draft-n-max "$FINAL_NMAX"
  set_key spec-draft-p-min "$FINAL_PMIN"
  # Stamp ok (the EXIT trap was cleared above, so write explicitly).
  mtp_write_status ok "" "$FINAL_NMAX" "$FINAL_PMIN" || true

  log ""; log "=== SUMMARY: $MODEL ==="
  log "  n_max sweep (p_min=$SWEEP_PMIN):"
  for N in $NMAX_VALUES; do
    log "    n_max=$N: ${NMAX_RESULTS[$N]:-skipped}"
  done
  log "  p_min sweep (n_max=$WIN_NMAX):"
  for P in $PMIN_VALUES; do
    log "    p_min=$P: ${PMIN_RESULTS[$P]:-skipped}"
  done
  log "  WINNERS: spec-draft-n-max=$FINAL_NMAX spec-draft-p-min=$FINAL_PMIN"
  log "  (restart $SERVICE to apply)"
  log "=== DONE ==="
}

# ── MTP discover-mode ranking helpers (read the collected sample TSV) ──
# Valid phase-1 sample: p_min == 0.7, oom == 0, tokens >= MIN, and (when the
# model's baseline placement is GPU) placement != CPU. On a CPU-
# compute model (MTP_BASE=CPU) a CPU sample is the baseline, not a spill.
mtp_mean_for() {  # $1 nmax $2 pmin -> mean tps over valid samples of that config ('' if none)
  local NM=$1 PM=$2
  MTP_SAMP="$(mtp_sample_file)" MTP_MIN=$MIN_DECODE_TOKENS MTP_BASE="${MTP_BASE:-GPU}" python3 -c "
import os
rows = []
rej_cpu = os.environ['MTP_BASE'] != 'CPU'
for ln in open(os.environ['MTP_SAMP']):
    p = ln.rstrip('\n').split('|')
    if len(p) < 9: continue
    if p[0] != '$NM' or p[1] != '$PM': continue
    try: tps = float(p[2]); tok = int(p[3]); oom = int(p[7])
    except Exception: continue
    if oom or (rej_cpu and p[4] == 'CPU') or tok < int(os.environ['MTP_MIN']): continue
    rows.append(tps)
if not rows:
    print('')
else:
    print('%.4f' % (sum(rows) / len(rows)))
"
}

# Phase-1 winner with the tie rule: pick the smallest n_max
# whose mean is within MTP_TIE of the best mean. Unlike a best-vs-runner-up test,
# this considers every measured candidate, so a low n_max that is within tolerance
# (e.g. n_max=2 when 4 is best but 2 is within 5%) is preferred for draft-buffer
# headroom, independent of measurement order.
mtp_phase1_winner() {
  MTP_SAMP="$(mtp_sample_file)" MTP_MIN=$MIN_DECODE_TOKENS MTP_TIE="$MTP_TIE" MTP_BASE="${MTP_BASE:-GPU}" python3 -c '
import os, sys
rows = []
rej_cpu = os.environ["MTP_BASE"] != "CPU"
for ln in open(os.environ["MTP_SAMP"]):
    p = ln.rstrip("\n").split("|")
    if len(p) < 9: continue
    if p[1] != "0.7": continue
    try: tps = float(p[2]); tok = int(p[3]); oom = int(p[7])
    except Exception: continue
    if oom or (rej_cpu and p[4] == "CPU") or tok < int(os.environ["MTP_MIN"]): continue
    rows.append((int(p[0]), tps))
agg = {}
for nm, t in rows: agg.setdefault(nm, []).append(t)
rank = sorted(((nm, sum(l) / len(l)) for nm, l in agg.items()), key=lambda x: -x[1])
if not rank:
    sys.exit(1)
best_mean = rank[0][1]
threshold = best_mean * (1 - float(os.environ["MTP_TIE"]))
# smallest n_max whose mean >= threshold
winner = min((nm for nm, m in rank if m >= threshold), key=lambda x: (int(x), ))
print(winner)
'
}

# ── SUBCOMMAND: mtp DISCOVER variant ────────
# Adaptive, non-exhaustive n_max/p_min search. NO quality gate (MTP parameters
# cannot change the output distribution); placement / OOM / SHORT
# are the only rejections and degeneracy is only a WARN diagnostic. Always
# includes the ini's current n_max (it was validated by the batch ladder).
cmd_mtp_discover() {
  local CTX=$(read_ctx)
  SERVED_GRACE=$(served_grace "$CTX")

  # Snapshot/restore original n_max & p_min on any failure (EXIT trap).
  local ORIG_NMAX ORIG_PMIN
  ORIG_NMAX=$(read_ini_val spec-draft-n-max)
  ORIG_PMIN=$(read_ini_val spec-draft-p-min)
  local RESTORED=0
  restore_mtp() {
    [ "${RESTORED:-0}" -eq 1 ] && return
    RESTORED=1
    log "  Restoring original spec-draft-n-max=${ORIG_NMAX:-unset} spec-draft-p-min=${ORIG_PMIN:-unset} (run did not complete)"
    [ -n "${ORIG_NMAX:-}" ] && set_key spec-draft-n-max "$ORIG_NMAX" >/dev/null 2>&1
    [ -n "${ORIG_PMIN:-}" ] && set_key spec-draft-p-min "$ORIG_PMIN" >/dev/null 2>&1
  }
  trap 'RC=$?; if [ "$RC" -ne 0 ]; then restore_mtp; fi; mtp_trap_exit "$RC" || true; exit $RC' EXIT

  mtp_init_samples

  log ""; log "Model: $MODEL | ctx: $CTX | mode: DISCOVER"
  local P_REF=0.7
  local CUR=${ORIG_NMAX:-}
  [ -z "$CUR" ] && CUR=2
  log "  ini spec-draft-n-max=$CUR spec-draft-p-min=${ORIG_PMIN:-unset}"

  # ── placement gate relative to the model's baseline ──
  # On a GPU-resident model a `CPU` verdict means the draft buffer at this n_max
  # spilled off the GPU — a rejection. On a model that is CPU-compute at every
  # batch (MTP MoE with experts on CPU), `CPU` is the baseline, not a spill, so
  # placement must not gate. Establish BASE_PLACEMENT from the discover JSON's
  # `mode` (the batch ladder's GPU/CPU verdict) when that file exists and is from
  # this run (same day, per its written_at); otherwise resolve it from the first
  # measured candidate (the ladder set is sorted, so it is the smallest candidate
  # — harmless for the baseline rule, since a smaller n_max cannot spill where a
  # larger one does not). GPU → placement gates as today; CPU → reject on
  # OOM/SHORT only.
  local BASE_PLACEMENT=""
  local DISC_MODE="" DISC_DAY=""
  if [ -f "/tmp/discover_${MODEL}.json" ]; then
    DISC_MODE=$(python3 -c "import json;print(json.load(open('/tmp/discover_${MODEL}.json')).get('mode',''))" 2>/dev/null || echo "")
    DISC_DAY=$(python3 -c "import json;print(json.load(open('/tmp/discover_${MODEL}.json')).get('written_at','')[:10])" 2>/dev/null || echo "")
    if [ "$DISC_DAY" = "$(date +%Y-%m-%d)" ]; then
      if [ "$DISC_MODE" = "GPU" ] || [ "$DISC_MODE" = "CPU" ]; then
        BASE_PLACEMENT=$DISC_MODE
        export MTP_BASE="$BASE_PLACEMENT"
        log "  placement baseline: $BASE_PLACEMENT (discover JSON mode, same-day)"
      fi
    fi
  fi

  # ── Phase 1: n_max ladder at p_ref ──
  # S = sorted dedup{2, 4, cur}; n_max bounded to [2,6] for MTP (a single
  # in-model draft head), [2,16] for external drafters (DFlash recommends 15).
  local NMAX_HI=6 S="2 4"
  case "$(drafter_kind)" in
    dflash*|dspark) NMAX_HI=16; S="2 4 8 15" ;;
  esac
  case "$CUR" in 2|4) : ;; *) S="$S $CUR" ;; esac
  S=$(printf '%s\n' $S | sort -n -u | tr '\n' ' ')
  log ""; log "=== PHASE 1: n_max LADDER $S at p_min=$P_REF ==="

  # Measure one (n_max,p_min) config at p_ref, log its sample, echo
  # "tps|tokens|placement|oom" on success; returns 2 on STALL.
  discover_measure() {
    local N=$1 P=$2 LABEL=$3
    set_key spec-draft-n-max "$N" >/dev/null 2>&1
    set_key spec-draft-p-min "$P" >/dev/null 2>&1
    # restart and log write to stdout via log(); when this function is captured in
    # $(... ) (run_ph1) that would pollute the result line, so send them to stderr.
    restart >&2
    local RESULT DR
    RESULT=$(decode_sample "n_max=$N p_min=$P ($LABEL)")
    DR=$?
    if [ "$DR" -eq 2 ]; then
      log "  STALL during $LABEL (n_max=$N p_min=$P) — network/HF fetch" >&2
      return 2
    fi
    local SPEED ACCEPT PLACEMENT AVGCPU QUALITY OOM TOKENS MEANLEN FINISH
    IFS='|' read -r SPEED ACCEPT PLACEMENT AVGCPU QUALITY OOM TOKENS MEANLEN FINISH <<< "$RESULT"
    mtp_add_sample "$N" "$P" "$SPEED" "$TOKENS" "$PLACEMENT" "$ACCEPT" "$QUALITY" "$OOM" "$MEANLEN"
    # degeneracy is diagnostic only — WARN, never a gate.
    if [ -n "$QUALITY" ] && python3 -c "exit(0 if float('$QUALITY') > 0.15 else 1)" 2>/dev/null; then
      log "  WARN: n_max=$N p_min=$P degeneracy=${QUALITY} > 0.15 (diagnostic, not a gate)" >&2
    fi
    echo "$SPEED|$TOKENS|$PLACEMENT|$OOM"
    return 0
  }

  # run_ph1: measure n_max $1 at p_ref and remember its validity.
  run_ph1() {
    local NM=$1 R SP TK PL OO DR
    # discover_measure sends all progress to stderr, so stdout is exactly the
    # "SPEED|TOKENS|PLACEMENT|OOM" result line; capture it directly so $? still
    # reflects discover_measure's exit code (2 = STALL).
    R=$(discover_measure "$NM" "$P_REF" "phase-1 n_max=$NM")
    DR=$?
    if [ "$DR" -eq 2 ]; then mtp_die_stall "STALL measuring n_max=$NM at p_min=$P_REF"; fi
    IFS='|' read -r SP TK PL OO <<< "$R"
    SP=${SP:-0}; TK=${TK:-0}; OO=${OO:-1}; PL=${PL:-SHORT}
    # if no baseline yet (no same-day discover JSON), the first measured
    # candidate establishes it. The ladder set is sorted, so this is the smallest
    # candidate; its placement is the model's baseline, not a spill (a smaller
    # n_max cannot spill where a larger one does not).
    if [ -z "$BASE_PLACEMENT" ] && { [ "$PL" = "GPU" ] || [ "$PL" = "CPU" ]; }; then
      BASE_PLACEMENT=$PL
      export MTP_BASE="$BASE_PLACEMENT"
      if [ "$BASE_PLACEMENT" = "CPU" ]; then
        log "  placement baseline: CPU (CPU-compute model; placement is not a gate)"
      else
        log "  placement baseline: GPU (from first measured candidate n_max=$NM)"
      fi
    fi
    # Reject on OOM or SHORT always; reject on CPU only when the baseline is GPU
    # (a GPU model's CPU = draft spill; a CPU-compute model is CPU at every batch).
    local REJ=""
    [ "$OO" -eq 0 ] || REJ="oom"
    [ "$TK" -ge "$MIN_DECODE_TOKENS" ] || REJ="short-tokens"
    if [ "$OO" -eq 0 ] && [ "$TK" -ge "$MIN_DECODE_TOKENS" ]; then
      if [ "$BASE_PLACEMENT" != "CPU" ] && [ "$PL" = "CPU" ]; then REJ="cpu-spill"; fi
    fi
    if [ -z "$REJ" ]; then
      log "  n_max=$NM: PASS (${SP} t/s, ${TK} tokens, $PL)"
    else
      log "  n_max=$NM: rejected (${REJ}: placement=$PL oom=$OO tokens=$TK)"
    fi
  }

  local NM
  for NM in $S; do run_ph1 "$NM"; done

  # Every candidate rejected (placement/OOM) or all samples SHORT → fail.
  if ! mtp_phase1_winner >/dev/null 2>&1; then
    log "  No valid n_max candidate (all rejected by placement/OOM or all samples SHORT)"
    mtp_die "every n_max candidate rejected (placement/OOM) or every sample SHORT"
  fi

  # Extend to untested neighbours of the current best, within [2,6].
  local B
  B=$(mtp_phase1_winner 2>/dev/null) || mtp_die "no n_max winner"
  local MEAS="$S"
  measured_n() { printf '%s\n' $MEAS | grep -qx "$1"; }
  local NX
  NX=$((B + 1))
  if [ "$NX" -le "$NMAX_HI" ] && ! measured_n "$NX"; then run_ph1 "$NX"; MEAS="$MEAS $NX"; fi
  NX=$((B - 1))
  if [ "$NX" -ge 2 ] && ! measured_n "$NX"; then run_ph1 "$NX"; MEAS="$MEAS $NX"; fi

  # Re-measure the best and the runner-up once more (mean = two samples).
  local TOP1 TOP2 R1 R2
  R1=$(mtp_phase1_winner 2>/dev/null) || mtp_die "no n_max winner after neighbour extension"
  TOP1=$R1
  # runner-up = highest-mean n_max other than TOP1, via a dedicated python pass.
  TOP2=$(MTP_SAMP="$(mtp_sample_file)" MTP_MIN=$MIN_DECODE_TOKENS MTP_TIE="$MTP_TIE" MTP_BASE="${MTP_BASE:-GPU}" python3 -c "
import os, sys
rows=[]
rej_cpu = os.environ['MTP_BASE'] != 'CPU'
for ln in open(os.environ['MTP_SAMP']):
    p=ln.rstrip('\n').split('|')
    if len(p)<9: continue
    if p[1]!='0.7': continue
    try: tps=float(p[2]); tok=int(p[3]); oom=int(p[7])
    except Exception: continue
    if oom or (rej_cpu and p[4]=='CPU') or tok < int(os.environ['MTP_MIN']): continue
    rows.append((p[0],tps))
agg={}
for nm,t in rows: agg.setdefault(nm,[]).append(t)
ex='$TOP1'
rank=sorted((nm for nm,l in agg.items() if nm!=ex), key=lambda nm: -(sum(agg[nm])/len(agg[nm])))
print(rank[0] if rank else '')
")
  if [ -n "$TOP2" ] && [ "$TOP2" != "$TOP1" ]; then
    run_ph1 "$TOP2"
  fi
  # (re-)confirm the top candidate; fold the neighbour in if it is now the best.
  if [ -n "$TOP1" ]; then run_ph1 "$TOP1"; fi

  local WIN_NMAX
  WIN_NMAX=$(mtp_phase1_winner 2>/dev/null) || mtp_die "no n_max winner after re-measure"
  log ""; log "  PHASE 1 WINNER: n_max=$WIN_NMAX"

  # ── Phase 2: p_min at WIN_NMAX (reference = its 0.7 mean) ──
  local REF
  REF=$(mtp_mean_for "$WIN_NMAX" "$P_REF")
  [ -z "$REF" ] && { log "  No valid 0.7 reference at n_max=$WIN_NMAX — should not happen"; mtp_die "no valid 0.7 reference at n_max=$WIN_NMAX"; }
  local PP="0.5 0.9"
  case "$(drafter_kind)" in
    dflash*|dspark) PP="0.0 $PP" ;;
  esac
  case "${ORIG_PMIN:-0.7}" in 0.5|0.9|0.7|"") : ;; *) PP="$PP $ORIG_PMIN" ;; esac
  log ""; log "=== PHASE 2: p_min at n_max=$WIN_NMAX (ref p=0.7 = ${REF} t/s) ==="
  local WIN_PMIN="$P_REF" WIN_CAND="" WIN_CAND_TP=""
  for P in $PP; do
    log "  measuring p_min=$P ..."
    discover_measure "$WIN_NMAX" "$P" "phase-2 p_min=$P" >/dev/null   # result line not needed here (mean read from the sample file)
    local D2=$?
    if [ "$D2" -eq 2 ]; then mtp_die_stall "STALL measuring p_min=$P at n_max=$WIN_NMAX"; fi
    local m
    m=$(mtp_mean_for "$WIN_NMAX" "$P")
    if [ -z "$m" ]; then log "    p_min=$P: no valid sample — skipping"; continue; fi
    if python3 -c "exit(0 if float('$m') > float('$REF') * (1 + $MTP_TIE) else 1)" 2>/dev/null; then
      if [ -z "$WIN_CAND" ] || python3 -c "exit(0 if float('$m') > float('$WIN_CAND_TP') else 1)" 2>/dev/null; then
        WIN_CAND="$P"; WIN_CAND_TP="$m"
      fi
    fi
  done
  if [ -n "${WIN_CAND:-}" ]; then
    # confirm the win with a second sample before switching away from 0.7
    # (a single sample can beat the reference by >5% on noise). One extra run.
    log "  p_min=$WIN_CAND (${WIN_CAND_TP} t/s) beat 0.7 by > ${MTP_TIE} on one sample — confirming with a second"
    discover_measure "$WIN_NMAX" "$WIN_CAND" "phase-2 p_min=$WIN_CAND (confirm)" >/dev/null || mtp_die_stall "STALL confirming p_min=$WIN_CAND"
    local m2
    m2=$(mtp_mean_for "$WIN_NMAX" "$WIN_CAND")
    if [ -n "$m2" ] && python3 -c "exit(0 if float('$m2') > float('$REF') * (1 + $MTP_TIE) else 1)" 2>/dev/null; then
      log "  confirmed: p_min=$WIN_CAND (${m2} t/s, 2-sample mean) still beats 0.7 — chosen"
      WIN_PMIN="$WIN_CAND"; WIN_CAND_TP="$m2"
    else
      log "  p_min=$WIN_CAND did NOT hold on a second sample (mean ${m2:-n/a} t/s) — keeping 0.7"
    fi
  else
    log "  no p_min beats 0.7 (${REF} t/s) by more than ${MTP_TIE} — keeping 0.7"
  fi

  # ── Apply winners (trap writes ok on rc 0) ──
  log ""; log "=== APPLYING WINNERS ==="
  set_key spec-draft-n-max "$WIN_NMAX" >/dev/null
  set_key spec-draft-p-min "$WIN_PMIN" >/dev/null
  MTP_TUNED_NMAX=$WIN_NMAX
  MTP_TUNED_PMIN=$WIN_PMIN
  log ""; log "  WINNERS: spec-draft-n-max=$WIN_NMAX spec-draft-p-min=$WIN_PMIN"
  log "  (restart $SERVICE to apply)"
  log "=== DONE ==="
}

# ── MTP A/B: keep MTP only where it measures faster ──
# Supporting MTP is not the same as gaining from it. On a CPU-resident MoE the
# target's verify pass routes each drafted token to its own experts, so a step
# reads several times the expert weights over the RAM bus and costs more than
# the accepted drafts save (tiel-coder-35b-a3b-q4 @ 64K: 33.5 t/s MTP on vs 36.1
# off, acceptance 0.82). After the tuner has applied its winning n_max/p_min,
# compare decode with that config against MTP off on the SAME section — same
# weights, ctx and batch.
#   MTP-on side: the tuner's own valid samples at the winning config are reused
#     (it measured the winner at least twice, at this batch, with this prompt);
#     only when there are none (mtpab, or every sample invalid) is it measured.
#   Adaptive: one MTP-off sample first. A gap beyond MTP_AB_CLEAR (5%, above the
#     ~2–4% run-to-run spread of one sample) decides at once; a closer result, or
#     a side without a valid sample, takes a second round (up to MTP_AB_SAMPLES
#     valid samples per side) and decides on the means.
# MTP is kept only when its mean beats off by more than MTP_AB_TIE; a tie goes to
# off. No valid sample on a side, or a STALL, is inconclusive: MTP stays as tuned
# (status quo), never a failure. Leaves the ini in the decided state and sets
# MTP_AB_* for mtp_write_status. The batch needs no re-tune unless it was
# memory-bound (mtp_off_rebisect): MTP off only lowers memory.
MTP_AB_DECISION="" MTP_AB_ON="" MTP_AB_OFF="" MTP_AB_SPEEDUP="" MTP_AB_ROUNDS="" MTP_AB_ON_SOURCE=""
MTP_AB_SNAP=""
mtp_ab_tsv() { echo "/tmp/mtp_ab_${MODEL}.tsv"; }

# EXIT-trap guard: an interrupted A/B must not leave MTP half-removed.
mtp_ab_abort() {
  if [ -n "${MTP_AB_SNAP:-}" ] && [ -f "$MTP_AB_SNAP" ]; then
    log "  MTP A/B interrupted — restoring the MTP-on section"
    restore_section "$MTP_AB_SNAP" >/dev/null 2>&1 || true
    rm -f "$MTP_AB_SNAP"
  fi
  MTP_AB_SNAP=""
}

# Measure one A/B sample ($1 = on|off, $2 = label) and append it to the TSV as
# side|tps|tokens|placement|oom|accept|source. rc 2 = STALL.
mtp_ab_measure() {
  local SIDE=$1 LABEL=$2 R DR
  local SPEED ACCEPT PLACEMENT AVGCPU QUALITY OOM TOKENS MEANLEN FINISH
  restore_section "$MTP_AB_SNAP" >/dev/null
  if [ "$SIDE" = "off" ]; then
    del_key spec-type >/dev/null
    del_key spec-draft-n-max >/dev/null
    del_key spec-draft-p-min >/dev/null
  fi
  restart
  R=$(decode_sample "mtp-ab $LABEL") && DR=0 || DR=$?
  [ "$DR" -eq 2 ] && return 2
  IFS='|' read -r SPEED ACCEPT PLACEMENT AVGCPU QUALITY OOM TOKENS MEANLEN FINISH <<< "$R"
  printf '%s|%s|%s|%s|%s|%s|ab\n' "$SIDE" "${SPEED:-0}" "${TOKENS:-0}" "${PLACEMENT:-}" "${OOM:-0}" "${ACCEPT:-}" \
    >> "$(mtp_ab_tsv)"
  return 0
}

# Evaluate the TSV. $1 = final (1) or first-round (0) check. Prints
# "decision on off speedup n_on n_off"; decision is pending only on a non-final
# check that is not clear (gap ≤ MTP_AB_CLEAR) or lacks a valid sample on a side.
mtp_ab_eval() {
  AB_TSV="$(mtp_ab_tsv)" AB_FINAL=$1 AB_STALL=${2:-0} MTP_MIN=$MIN_DECODE_TOKENS \
  AB_TIE=$MTP_AB_TIE AB_CLEAR=$MTP_AB_CLEAR MTP_BASE="${MTP_BASE:-}" python3 -c '
import os
rows = [ln.rstrip("\n").split("|") for ln in open(os.environ["AB_TSV"]) if ln.count("|") >= 5]
# Placement baseline as the tuner uses it; without one (thorough tuner, mtpab)
# the first MTP-on sample sets it: on a CPU-compute model CPU is the baseline,
# not a spill, so it must not invalidate samples.
base = os.environ.get("MTP_BASE") or next((r[3] for r in rows if r[0] == "on" and r[3] in ("GPU", "CPU")), "GPU")
def valid(r):
    try: tps = float(r[1]); tok = int(r[2]); oom = int(r[4])
    except ValueError: return None
    if oom or tok < int(os.environ["MTP_MIN"]) or (base != "CPU" and r[3] == "CPU"): return None
    return tps
def vals(side): return [t for t in (valid(r) for r in rows if r[0] == side) if t is not None]
von, voff = vals("on"), vals("off")
on = sum(von) / len(von) if von else None
off = sum(voff) / len(voff) if voff else None
final = os.environ["AB_FINAL"] == "1"
if os.environ["AB_STALL"] == "1":
    dec = "inconclusive"
elif on is None or off is None:
    dec = "inconclusive" if final else "pending"
elif not final and abs(on / off - 1) <= float(os.environ["AB_CLEAR"]):
    dec = "pending"
elif on > off * (1 + float(os.environ["AB_TIE"])):
    dec = "on"
else:
    dec = "off"
f = lambda x: "%.2f" % x if x is not None else "-"
print(dec, f(on), f(off), ("%.4f" % (on / off)) if on and off else "-", len(von), len(voff))
'
}

mtp_ab_decide() {
  local NMAX PMIN
  NMAX=$(read_ini_val spec-draft-n-max)
  PMIN=$(read_ini_val spec-draft-p-min)
  MTP_AB_KIND=$(drafter_kind)
  MTP_AB_SNAP=/tmp/mtp_ab_on_${MODEL}.snap
  read_section > "$MTP_AB_SNAP"
  : > "$(mtp_ab_tsv)"
  MTP_AB_DECISION="" MTP_AB_ON="" MTP_AB_OFF="" MTP_AB_SPEEDUP="" MTP_AB_ROUNDS="" MTP_AB_ON_SOURCE=""
  MTP_DIE_REASON="interrupted during MTP A/B"
  trap 'RC=$?; mtp_ab_abort; mtp_trap_exit "$RC" || true; exit $RC' EXIT

  # Reuse the tuner's samples at the winning config as the MTP-on side.
  if [ -s "$(mtp_sample_file)" ]; then
    AB_NM="$NMAX" AB_PM="$PMIN" python3 -c '
import os, sys
for ln in open(sys.argv[1]):
    p = ln.rstrip("\n").split("|")
    if len(p) >= 9 and p[0] == os.environ["AB_NM"] and p[1] == os.environ["AB_PM"]:
        print("on|%s|%s|%s|%s|%s|tuner" % (p[2], p[3], p[4], p[7], p[5]))
' "$(mtp_sample_file)" >> "$(mtp_ab_tsv)" 2>/dev/null || true
  fi

  local DEC ON OFF SPD NON NOFF STALL=0 ROUNDS=1
  read -r DEC ON OFF SPD NON NOFF <<< "$(mtp_ab_eval 0)"
  if [ "${NON:-0}" -gt 0 ]; then
    MTP_AB_ON_SOURCE="tuner"
    log ""; log "=== MTP A/B: n_max=${NMAX:-?} p_min=${PMIN:-?} (${NON} tuner sample(s), mean ${ON} t/s) vs MTP off ==="
  else
    MTP_AB_ON_SOURCE="measured"
    log ""; log "=== MTP A/B: n_max=${NMAX:-?} p_min=${PMIN:-?} vs MTP off (no tuner samples — measuring both) ==="
    mtp_ab_measure on "on #1" || STALL=1
  fi
  if [ "$STALL" -eq 0 ]; then mtp_ab_measure off "off #1" || STALL=1; fi
  read -r DEC ON OFF SPD NON NOFF <<< "$(mtp_ab_eval 0 "$STALL")"
  if [ "$DEC" = "pending" ] && [ "$MTP_AB_SAMPLES" -ge 2 ]; then
    ROUNDS=2
    log "  MTP A/B round 1: on=${ON} off=${OFF} — within ±$(python3 -c "print(round($MTP_AB_CLEAR*100))")% or incomplete, taking a second round"
    if [ "${NON:-0}" -lt "$MTP_AB_SAMPLES" ]; then
      mtp_ab_measure on "on #2" || STALL=1
      [ "$MTP_AB_ON_SOURCE" = "tuner" ] && MTP_AB_ON_SOURCE="tuner+measured"
    fi
    if [ "$STALL" -eq 0 ] && [ "${NOFF:-0}" -lt "$MTP_AB_SAMPLES" ]; then mtp_ab_measure off "off #2" || STALL=1; fi
  fi
  [ "$STALL" -eq 1 ] && log "  STALL during MTP A/B — decision inconclusive"
  read -r DEC ON OFF SPD NON NOFF <<< "$(mtp_ab_eval 1 "$STALL")"
  [ "$ON" = "-" ] && ON=""
  [ "$OFF" = "-" ] && OFF=""
  [ "$SPD" = "-" ] && SPD=""
  MTP_AB_DECISION=${DEC:-inconclusive} MTP_AB_ON=$ON MTP_AB_OFF=$OFF MTP_AB_SPEEDUP=$SPD MTP_AB_ROUNDS=$ROUNDS

  # Leave the ini in the decided state. Restoring the snapshot first keeps the
  # batch and every other key byte-identical; off then drops only the spec-* keys.
  restore_section "$MTP_AB_SNAP" >/dev/null
  if [ "$MTP_AB_DECISION" = "off" ]; then
    del_key spec-type >/dev/null
    del_key spec-draft-n-max >/dev/null
    del_key spec-draft-p-min >/dev/null
  fi
  rm -f "$MTP_AB_SNAP"
  MTP_AB_SNAP=""

  local WORD
  case "$MTP_AB_DECISION" in
    on)  WORD="MTP ON" ;;
    off) WORD="MTP OFF" ;;
    *)   WORD="MTP kept (inconclusive)" ;;
  esac
  log "  MTP A/B: on=${ON:-n/a} t/s (${NON:-0}, ${MTP_AB_ON_SOURCE}) off=${OFF:-n/a} t/s (${NOFF:-0}) ×${SPD:-n/a}, ${ROUNDS} round(s) → $WORD"
  if [ "$MTP_AB_DECISION" = "off" ]; then
    log "  removed spec-type/spec-draft-n-max/spec-draft-p-min (MTP slower on this config)"
  elif [ "$MTP_AB_DECISION" = "inconclusive" ]; then
    log "  WARN: MTP A/B inconclusive — keeping the tuned MTP config"
  fi

  # Status: ok with the tuned values (what MTP was compared at, even when off).
  # Written here for the thorough tuner (its ok was stamped before the A/B) and
  # again by the EXIT trap for the discover tuner — same content.
  MTP_TUNED_NMAX=${NMAX:-null}
  MTP_TUNED_PMIN=${PMIN:-null}
  MTP_DIE_REASON=""
  trap 'RC=$?; mtp_trap_exit "$RC" || true; exit $RC' EXIT
  mtp_write_status ok "${MTP_STATUS_NOTE:-}" "$MTP_TUNED_NMAX" "$MTP_TUNED_PMIN"
}

# ── Early MTP A/B (before the bisect) ──
# Tuning n_max/p_min costs ~6-8 decode samples (15-25 min on a CPU-resident
# MoE) and is wasted when MTP loses anyway. Right after mtpcheck, decode once
# with MTP at the section's mtpcheck defaults (n_max 2, p_min 0.7) and once with
# MTP off. Only a clear loss (on < off by more than MTP_AB_CLEAR, 5%: mtp_ab_eval's
# first-round "off") drops MTP now; a close result or an MTP win goes on to the
# tuner and its final A/B as before. An untuned n_max=2 is the cheapest draft, so
# tuning is unlikely to turn a clear loss into a win (reasoning, unmeasured).
# Dropping MTP here also lets the bisect run in the model's real state.
# Batch: the section's own, else 256 for the A/B only (decode does not depend on
# batch unless something spills). Run in a subshell; rc 0 = MTP dropped
# (spec-* removed, status written), 1 = keep MTP and tune.
mtp_early_ab() {
  [ "$EARLY_AB" -eq 1 ] || return 1
  grep -q "spec-type.*draft-" <(read_section) || return 1
  MTP_AB_KIND=$(drafter_kind)
  local ORIG=/tmp/mtp_early_orig_${MODEL}.snap
  read_section > "$ORIG"
  [ -n "$(read_batch)" ] || set_batch 256 >/dev/null
  MTP_AB_SNAP=/tmp/mtp_ab_on_${MODEL}.snap
  read_section > "$MTP_AB_SNAP"
  : > "$(mtp_ab_tsv)"
  : > "$(mtp_sample_file)"
  trap 'RC=$?; restore_section "'"$ORIG"'" >/dev/null 2>&1 || true; rm -f "'"$ORIG"'" "$MTP_AB_SNAP"; exit $RC' EXIT
  log ""; log "=== EARLY MTP A/B: n_max=$(read_ini_val spec-draft-n-max) p_min=$(read_ini_val spec-draft-p-min) (untuned) vs MTP off, batch $(read_batch) ==="
  local STALL=0 DEC ON OFF SPD NON NOFF
  mtp_ab_measure on "early on" || STALL=1
  [ "$STALL" -eq 0 ] && { mtp_ab_measure off "early off" || STALL=1; }
  read -r DEC ON OFF SPD NON NOFF <<< "$(mtp_ab_eval 0 "$STALL")"
  restore_section "$ORIG" >/dev/null
  if [ "$DEC" != "off" ]; then
    log "  early A/B: on=${ON} off=${OFF} ×${SPD} → not a clear loss — tuning MTP"
    rm -f "$ORIG" "$MTP_AB_SNAP"; MTP_AB_SNAP=""; trap - EXIT
    return 1
  fi
  del_key spec-type >/dev/null
  del_key spec-draft-n-max >/dev/null
  del_key spec-draft-p-min >/dev/null
  MTP_AB_DECISION=off MTP_AB_ON=$ON MTP_AB_OFF=$OFF MTP_AB_SPEEDUP=$SPD MTP_AB_ROUNDS=1 MTP_AB_ON_SOURCE=early
  mtp_write_status skipped "early A/B: MTP off clearly faster (on ${ON} vs off ${OFF} t/s) — tuning skipped" null null
  log "  early A/B: on=${ON} off=${OFF} t/s ×${SPD} → MTP OFF (spec-* removed, tuning skipped)"
  rm -f "$ORIG" "$MTP_AB_SNAP"; MTP_AB_SNAP=""; trap - EXIT
  return 0
}

# ── MTP A/B follow-ups: verdict text, re-bisect check ──
# The A/B decision recorded for a model this run ('' if none).
mtp_ab_decision_of() {
  python3 -c "
import json
try: print(((json.load(open('/tmp/mtp_status_$1.json')).get('ab')) or {}).get('decision') or '')
except Exception: print('')
"
}
mtp_ab_verdict() {
  case "$(mtp_ab_decision_of "$1")" in
    on)  echo "OK (MTP on)" ;;
    off) echo "OK (MTP off)" ;;
    inconclusive) echo "OK (A/B inconclusive)" ;;
    *)   echo "OK" ;;
  esac
}

# 0 = the current batch pick was memory-bound, so MTP off (no draft buffer) may
# fit a larger, faster batch and the bisect should be re-run without MTP. Bound
# means the ladder hit an OOM/SPILL rung and the pick sits at or above the
# highest PASS rung below it (prefill was still climbing when memory ran out).
# A pick below that — the prefill peak — is unaffected by the freed memory.
# Reads this run's /tmp/discover_<model>.json, else the bench JSON's discover.
mtp_off_rebisect_needed() {
  python3 -c "
import json, os, sys
d = None
for p in ('/tmp/discover_$MODEL.json', '$MODELS_DIR/$MODEL.json'):
    try:
        j = json.load(open(p))
    except Exception:
        continue
    d = j if 'ladder' in j else (j.get('discover') or None)
    if d: break
if not d or not d.get('pick'): sys.exit(1)
ladder = [r for r in d.get('ladder', []) if r.get('status') in ('PASS', 'OOM', 'SPILL')]
fails = sorted(r['batch'] for r in ladder if r['status'] in ('OOM', 'SPILL'))
if not fails: sys.exit(1)
below = [r['batch'] for r in ladder if r['status'] == 'PASS' and r['batch'] < fails[0]]
sys.exit(0 if below and int(d['pick']) >= max(below) else 1)
"
}

# After an A/B of off: re-run the bisect without MTP when the pick was memory-
# bound. A failed re-bisect restores the ini batch (the MTP-on pick, still valid
# with MTP off), so it is a WARN, never a reason to skip the bench.
mtp_off_rebisect() {
  [ "$(mtp_ab_decision_of "$MODEL")" = "off" ] || return 1
  mtp_off_rebisect_needed || return 1
  lshow "  $(date +%H:%M:%S) MTP off and the batch pick was memory-bound — re-running bisect without MTP"
  if ( cmd_bisect ); then
    lshow "  $(date +%H:%M:%S) re-bisect OK for $MODEL (batch $(read_batch))"
  else
    lshow "  WARN: re-bisect without MTP failed — keeping the MTP-on batch $(read_batch)"
  fi
  return 0
}

# ── SUBCOMMAND: mtp (dispatcher) ────────────────────────────
# Decides which tuner runs. This step keeps the DEFAULT on the OLD path
# Dispatcher. Default is DISCOVER; --thorough / THOROUGH=1 selects the old
# exhaustive tuner (cmd_mtp_thorough). BENCH_DISCOVER=1 is a deprecated alias for
# discover (kept for backward compatibility with the Step-C/D env).
cmd_mtp() {
  if ! grep -q "spec-type.*draft-" <(read_section); then
    echo "  ERROR: $MODEL has no spec-type=draft-* — run 'bench.sh mtpcheck $MODEL' first"
    exit 1
  fi
  local RC=0
  if [ "${THOROUGH:-0}" -eq 1 ]; then
    cmd_mtp_thorough || RC=$?
  else
    cmd_mtp_discover || RC=$?
  fi
  [ "$RC" -eq 0 ] || return "$RC"
  # A model that supports MTP is not necessarily faster with it: measure.
  mtp_ab_decide
}

# ── SUBCOMMAND: mtpab (A/B only, on an already-tuned entry) ──
# For entries benched before the A/B existed: no mtpcheck, bisect or n_max/p_min
# re-tune — the ini's tuned values are the MTP side. Run in a subshell.
cmd_mtpab() {
  if ! grep -q "spec-type.*draft-" <(read_section); then
    echo "  ERROR: $MODEL has no spec-type=draft-* (no drafter, or drafter already off)"
    exit 1
  fi
  SERVED_GRACE=$(served_grace "$(read_ctx)")
  mtp_init_samples
  MTP_STATUS_NOTE="A/B only: n_max/p_min from the existing tune"
  # Placement baseline from the existing record (CPU-compute models are CPU at
  # every batch; that is not a spill and must not invalidate A/B samples).
  if [ -z "${MTP_BASE:-}" ] && [ -f "$MODELS_DIR/$MODEL.json" ]; then
    MTP_BASE=$(python3 -c "
import json
d = json.load(open('$MODELS_DIR/$MODEL.json'))
b = (d.get('mtp') or {}).get('placement_baseline') or d.get('placement') or ''
print(b if b in ('GPU', 'CPU') else '')
" 2>/dev/null || echo "")
    export MTP_BASE
  fi
  trap 'RC=$?; mtp_trap_exit "$RC" || true; exit $RC' EXIT
  mtp_ab_decide
}

# ── cmd_moecache: tune `moe-cache-mib` (VRAM cache for the experts kept in RAM) ──
# Stage for an already-tuned CPU-placed entry (also step 5 of the full suite). Sweep: the cache
# size upward (0 = off, then START, START+STEP, ...), 2 decode samples per size, stopping at a failure,
# a cliff (below the off baseline) or two consecutive non-improvements. Refine: off and the best
# sizes re-measured in interleaved rounds (run-to-run spread is ~5%, so 2 samples cannot rank
# neighbours). Decision on all samples: a size must beat off by more than MOECACHE_TIE and by more
# than 2 standard errors; sizes tied with the best go to the smaller one. Then validate the pick with saturation + long-decode; a failed
# pick steps down to the next candidate, else the cache stays off. `moe-cache-cpu-share`
# is not tuned: a manual sweep (0 to 1, at one cache size, one model) showed no gain over its default.
MOECACHE_TIE=0.02        # moecache: a size is kept only if its mean beats off by more than this fraction
MOECACHE_START=1024      # first cache size tried (MiB); unmeasured starting point
MOECACHE_STEP=512        # step between sizes (MiB)
MOECACHE_MAX=6144        # never try above this (MiB)
MOECACHE_SAMPLES=2       # decode samples per size
MOECACHE_FINALISTS=2     # sizes re-measured in the refine rounds (the best two of the sweep)
MOECACHE_ROUNDS=2        # refine rounds: every finalist once per round, interleaved to cancel drift
MOECACHE_CLEAR=0.05      # refine is skipped when the best size beats the runner-up by more than this
MOECACHE_OFF_MARGIN=0.10 # off is re-measured in the refine only when the best size beats it by less than this
MOECACHE_TOKENS=600      # decode length per sample (decode_sample's minimum valid is MIN_DECODE_TOKENS)
BENCH_MOECACHE=${BENCH_MOECACHE:-1}   # 0 = the full suite skips the moe-cache stage
# Copy a head's moe-cache-mib (or its absence) to its siblings. $2 = the family's members,
# captured BEFORE cmd_moecache ran: moe-cache-mib is not in FAMILY_FREE, so once the head's
# value differs from a sibling's, family_members no longer lists that sibling.
moecache_sync_family() {
  local HEAD=$1 MEMBERS=$2 SAVE=$MODEL VAL SIB
  MODEL=$HEAD; VAL=$(read_ini_val moe-cache-mib)
  while read -r SIB; do
    [ -z "$SIB" ] || [ "$SIB" = "$HEAD" ] && continue
    MODEL=$SIB
    if [ -n "$VAL" ]; then set_key moe-cache-mib "$VAL" >/dev/null; else del_key moe-cache-mib >/dev/null; fi
    log "  $SIB: moe-cache-mib ${VAL:-unset} (copied from $HEAD)"
  done <<< "$MEMBERS"
  MODEL=$SAVE
}
moecache_tsv() { echo "/tmp/moecache_${MODEL}.tsv"; }

# Mean decode t/s of one size from the TSV (size|tps|oom|placement); '' if no valid sample.
moecache_mean() {
  MC_TSV="$(moecache_tsv)" MC_SIZE=$1 python3 -c '
import os
v = []
for l in open(os.environ["MC_TSV"]):
    p = l.rstrip("\n").split("|")
    if len(p) >= 3 and p[0] == os.environ["MC_SIZE"] and float(p[1] or 0) > 0 and int(p[2] or 0) == 0:
        v.append(float(p[1]))
print(round(sum(v) / len(v), 2) if v else "")
'
}

# Decide from the TSV. Prints "pick|base|pick_mean|candidates" (candidates: sizes that beat off,
# the pick first, then by mean descending; pick 0 = stay off). A size beats off only if its mean
# is above off by more than MOECACHE_TIE AND by more than 2 standard errors of the difference;
# sizes tied with the best (gap below max(MOECACHE_TIE, 2 standard errors)) go to the smallest.
moecache_decide() {
  MC_TSV="$(moecache_tsv)" MC_TIE=$MOECACHE_TIE python3 -c '
import os, math
tie = float(os.environ["MC_TIE"]); by = {}
for l in open(os.environ["MC_TSV"]):
    p = l.rstrip("\n").split("|")
    if len(p) >= 3 and float(p[1] or 0) > 0 and int(p[2] or 0) == 0:
        by.setdefault(int(p[0]), []).append(float(p[1]))
def st(v):
    m = sum(v) / len(v)
    se = math.sqrt(sum((x - m) ** 2 for x in v) / (len(v) - 1) / len(v)) if len(v) > 1 else 0.0
    return m, se
S = {k: st(v) for k, v in by.items()}
if 0 not in S:
    print("0||"); raise SystemExit
b, bse = S[0]
cand = sorted((k for k, (m, se) in S.items() if k > 0 and m > b * (1 + tie) and m - b > 2 * math.hypot(se, bse)),
              key=lambda k: -S[k][0])
if not cand:
    print("0|%.2f|%.2f|" % (b, b)); raise SystemExit
tm, tse = S[cand[0]]
pick = min(k for k in cand if tm - S[k][0] < max(tie * tm, 2 * math.hypot(tse, S[k][1])))
order = [pick] + [k for k in cand if k != pick]
print("%d|%.2f|%.2f|%s" % (pick, b, S[pick][0], ",".join(map(str, order))))
'
}

# Sizes for the refine rounds, "" when no refine is needed: no size beats off by more than
# MOECACHE_TIE, or the best size is clearly ahead of the runner-up (MOECACHE_CLEAR) and of off
# (MOECACHE_OFF_MARGIN) - the sweep's samples decide then. Otherwise the best MOECACHE_FINALISTS
# sizes, with "0," in front only when the best beats off by less than MOECACHE_OFF_MARGIN.
moecache_finalists() {
  MC_TSV="$(moecache_tsv)" MC_TIE=$MOECACHE_TIE MC_K=$MOECACHE_FINALISTS MC_CLEAR=$MOECACHE_CLEAR \
  MC_MARGIN=$MOECACHE_OFF_MARGIN python3 -c '
import os
e = os.environ; by = {}
for l in open(e["MC_TSV"]):
    p = l.rstrip("\n").split("|")
    if len(p) >= 3 and float(p[1] or 0) > 0 and int(p[2] or 0) == 0:
        by.setdefault(int(p[0]), []).append(float(p[1]))
M = {k: sum(v) / len(v) for k, v in by.items()}
if 0 not in M: raise SystemExit
c = sorted((k for k in M if k > 0 and M[k] > M[0] * (1 + float(e["MC_TIE"]))), key=lambda k: -M[k])[:int(e["MC_K"])]
if not c: raise SystemExit
far = M[c[0]] > M[0] * (1 + float(e["MC_MARGIN"]))
if far and (len(c) == 1 or M[c[0]] > M[c[1]] * (1 + float(e["MC_CLEAR"]))): raise SystemExit
print(",".join(([] if far else ["0"]) + [str(k) for k in sorted(c)]))
'
}

# One sample at size $1 ($2 = label): set the key (0 = unset), restart, decode, append to the TSV. rc 2 = STALL.
moecache_take() {
  local N=$1 R DR SPEED PLACEMENT OOM
  if [ "$N" -eq 0 ]; then del_key moe-cache-mib >/dev/null; else set_key moe-cache-mib "$N" >/dev/null; fi
  restart
  R=$(DECODE_SAMPLE_MAX=$MOECACHE_TOKENS decode_sample "moecache $2") && DR=0 || DR=$?
  [ "$DR" -eq 2 ] && return 2
  IFS='|' read -r SPEED _ PLACEMENT _ _ OOM _ _ _ <<< "$R"
  printf '%s|%s|%s|%s\n' "$N" "${SPEED:-0}" "${OOM:-0}" "${PLACEMENT:-}" >> "$(moecache_tsv)"
  return 0
}

moecache_abort() {
  if [ -n "${MOECACHE_SNAP:-}" ] && [ -f "$MOECACHE_SNAP" ]; then
    log "  moe-cache tuning interrupted — restoring the entry"
    restore_section "$MOECACHE_SNAP" >/dev/null 2>&1 || true
    rm -f "$MOECACHE_SNAP"
  fi
  MOECACHE_SNAP=""
}

cmd_moecache() {
  local REC="$MODELS_DIR/$MODEL.json" CTX PLC
  [ -f "$REC" ] || { log "  ERROR: $MODEL has no record: tune it first (bench.sh all)"; exit 1; }
  PLC=$(python3 -c "import json; d=json.load(open('$REC')); print(d.get('placement') or (d.get('discover') or {}).get('mode',''))")
  if [ "$PLC" != "CPU" ]; then
    log "  $MODEL: placement is '${PLC:-unknown}', not CPU: no experts in RAM to cache. Skipping."
    return 0
  fi
  CTX=$(read_ctx)
  SERVED_GRACE=$(served_grace "$CTX")
  MOECACHE_SNAP=/tmp/moecache_${MODEL}.snap
  read_section > "$MOECACHE_SNAP"
  trap 'RC=$?; moecache_abort; exit $RC' EXIT
  : > "$(moecache_tsv)"
  log ""; log "=== MOE-CACHE SWEEP: $MODEL (decode $MOECACHE_TOKENS tokens x $MOECACHE_SAMPLES per size) ==="
  local N R DR i BASE="" BEST="" DROPS=0 M IMPROVED=0
  for N in 0 $(seq "$MOECACHE_START" "$MOECACHE_STEP" "$MOECACHE_MAX"); do
    if [ "$N" -eq 0 ]; then del_key moe-cache-mib >/dev/null; else set_key moe-cache-mib "$N" >/dev/null; fi
    restart
    for i in $(seq 1 "$MOECACHE_SAMPLES"); do
      R=$(DECODE_SAMPLE_MAX=$MOECACHE_TOKENS decode_sample "moecache $N #$i") && DR=0 || DR=$?
      if [ "$DR" -eq 2 ]; then log "  STALL at moe-cache-mib=$N — aborting (entry restored)"; exit 1; fi
      IFS='|' read -r SPEED _ PLACEMENT _ _ OOM _ _ _ <<< "$R"
      printf '%s|%s|%s|%s\n' "$N" "${SPEED:-0}" "${OOM:-0}" "${PLACEMENT:-}" >> "$(moecache_tsv)"
    done
    M=$(moecache_mean "$N")
    log "  moe-cache-mib=$N: ${M:-FAILED} t/s"
    if [ "$N" -eq 0 ]; then
      BASE=$M; BEST=$M
      [ -n "$BASE" ] || { log "  no valid off baseline — aborting (entry restored)"; exit 1; }
      continue
    fi
    [ -n "$M" ] || { log "  size $N failed (OOM or no valid sample): stopping the sweep"; break; }
    # A size below off is a cliff only once an earlier size has beaten off (we are past the peak).
    # Before that the curve has not started rising (small caches can be slower than off), so keep going.
    if [ "$IMPROVED" -eq 1 ] && python3 -c "import sys; sys.exit(0 if $M < $BASE * (1 - $MOECACHE_TIE) else 1)"; then
      log "  below the off baseline ($BASE) after an improvement: cliff, stopping the sweep"; break
    fi
    python3 -c "import sys; sys.exit(0 if $M > $BASE * (1 + $MOECACHE_TIE) else 1)" && IMPROVED=1
    if python3 -c "import sys; sys.exit(0 if $M > $BEST else 1)"; then BEST=$M; DROPS=0; else DROPS=$((DROPS + 1)); fi
    # two non-improvements stop the sweep once a size has beaten off; three if none has yet
    if [ "$DROPS" -ge $((IMPROVED == 1 ? 2 : 3)) ]; then log "  $DROPS sizes without improvement: stopping the sweep"; break; fi
  done

  # Refine: a size chosen from 2 samples is within noise of its neighbours (run-to-run spread is ~5%),
  # so re-measure off and the best sizes in interleaved rounds and decide on all samples pooled.
  local FIN FN r
  FIN=$(moecache_finalists)
  [ -z "$FIN" ] && log "  refine skipped: the sweep already separates the best size"
  if [ -n "$FIN" ]; then
    log ""; log "=== REFINE: ${FIN}, $MOECACHE_ROUNDS interleaved rounds (0 = off) ==="
    for r in $(seq 1 "$MOECACHE_ROUNDS"); do
      for FN in ${FIN//,/ }; do
        moecache_take "$FN" "refine $FN r$r" || { log "  STALL at moe-cache-mib=$FN — aborting (entry restored)"; exit 1; }
      done
    done
    for FN in ${FIN//,/ }; do log "  moe-cache-mib=$FN: $(moecache_mean "$FN") t/s (all samples)"; done
  fi

  local DEC PICK PBASE PMEAN CANDS C VALID=0 S_RC LD_RC
  DEC=$(moecache_decide); IFS='|' read -r PICK PBASE PMEAN CANDS <<< "$DEC"
  if [ "${PICK:-0}" -eq 0 ]; then
    log "  no size beat off by more than $(python3 -c "print(int($MOECACHE_TIE*100))")%: leaving moe-cache-mib unset"
    restore_section "$MOECACHE_SNAP" >/dev/null; del_key moe-cache-mib >/dev/null   # off means unset, even if the entry had a value
    restart   # reload with the final entry, not the last tested size
    moecache_write "off" 0 "$PBASE" "$PBASE"
    MOECACHE_SNAP=""; return 0
  fi
  log ""; log "=== VALIDATE the pick (saturation + long decode) ==="
  for C in ${CANDS//,/ }; do
    set_key moe-cache-mib "$C" >/dev/null; restart
    S_RC=0; saturation_test "$CTX" || S_RC=$?
    if [ "$S_RC" -eq 2 ]; then log "  STALL — aborting (entry restored)"; exit 1; fi
    if [ "$S_RC" -ne 0 ]; then log "  $C: saturation FAILED, trying the next candidate"; continue; fi
    LD_RC=0; long_decode_check || LD_RC=$?
    if [ "$LD_RC" -eq 2 ]; then log "  STALL — aborting (entry restored)"; exit 1; fi
    if [ "$LD_RC" -ne 0 ]; then log "  $C: long decode FAILED, trying the next candidate"; continue; fi
    VALID=$C; break
  done
  if [ "$VALID" -eq 0 ]; then
    log "  no candidate passed validation: leaving moe-cache-mib unset"
    restore_section "$MOECACHE_SNAP" >/dev/null; del_key moe-cache-mib >/dev/null   # off means unset, even if the entry had a value
    restart   # reload with the final entry, not the failed size
    moecache_write "off (validation failed)" 0 "$PBASE" "$PBASE"
    MOECACHE_SNAP=""; return 0
  fi
  set_key moe-cache-mib "$VALID" >/dev/null
  M=$(moecache_mean "$VALID"); log "  PICK: moe-cache-mib=$VALID (off ${PBASE} -> ${M:-$PMEAN} t/s)"
  moecache_write "on" "$VALID" "$PBASE" "${M:-$PMEAN}"
  rm -f "$MOECACHE_SNAP"; MOECACHE_SNAP=""
}

# Record the result in the entry's JSON (moe_cache block); the ini line is the setting itself.
moecache_write() {
  MC_REC="$MODELS_DIR/$MODEL.json" MC_TSV="$(moecache_tsv)" MC_DECISION=$1 MC_PICK=$2 MC_BASE=$3 MC_MEAN=$4 \
  MC_TIE=$MOECACHE_TIE MC_TOK=$MOECACHE_TOKENS python3 -c '
import json, os, datetime
d = json.load(open(os.environ["MC_REC"]))
s = []
for l in open(os.environ["MC_TSV"]):
    p = l.rstrip("\n").split("|")
    if len(p) >= 3: s.append({"mib": int(p[0]), "tps": float(p[1] or 0), "oom": int(p[2] or 0)})
f = lambda x: float(x) if x not in ("", None) else None
d["moe_cache"] = {"decision": os.environ["MC_DECISION"], "mib": int(os.environ["MC_PICK"]),
    "off_tps": f(os.environ["MC_BASE"]), "pick_tps": f(os.environ["MC_MEAN"]), "tie": float(os.environ["MC_TIE"]),
    "decode_tokens": int(os.environ["MC_TOK"]), "samples": s,
    "written_at": datetime.datetime.now().isoformat()}
json.dump(d, open(os.environ["MC_REC"], "w"), indent=2)
json.dump(d["moe_cache"], open("/tmp/moecache_%s.block.json" % d["model"], "w"))
'
}
# cmd_bench writes a fresh record: put the moe_cache block back after it.
moecache_restore_block() {
  MC_REC="$MODELS_DIR/$1.json" MC_BLK="/tmp/moecache_$1.block.json" python3 -c '
import json, os
if os.path.exists(os.environ["MC_BLK"]) and os.path.exists(os.environ["MC_REC"]):
    d = json.load(open(os.environ["MC_REC"])); d["moe_cache"] = json.load(open(os.environ["MC_BLK"]))
    json.dump(d, open(os.environ["MC_REC"], "w"), indent=2)
'
}

# ── discover decode-ceiling clamp ──
# The discover pick ranks batch sizes by prefill only, and the prefill curve is flat past a few
# thousand, so the "best" batch can be a noise-level win (+1%) that costs decode: a larger batch needs
# larger compute buffers, `-fit` budgets them, and a layer or experts move from the GPU to the CPU
# (measured here: batch 7808 -> 8192 took one entry from 43.9 to 34.2 t/s at +0.2% prefill). For CPU- and
# GPU-placed entries the pick is therefore constrained by a decode ceiling: decode is measured at a reference batch
# (DECODE_REF_BATCH, small enough to be unconstrained by buffers); the pick must decode within
# DECODE_CEIL_TOL of that. Otherwise the largest batch that does is found by bisection between the
# reference (good by construction) and the pick, to DECODE_CEIL_GRAN. Smaller batches use less memory,
# so no OOM check is needed below a PASSed pick; the confirm stage re-validates the final pick.
DECODE_CLAMP=${DECODE_CLAMP:-1}   # 0 = no decode-ceiling clamp
DECODE_REF_BATCH=2048     # decode-ceiling reference batch (unmeasured starting point)
DECODE_CEIL_TOL=0.05      # a pick must decode >= ceiling x (1 - this); run-to-run spread is ~5%, a cliff is 20%+
DECODE_CEIL_GRAN=128      # bisection granularity (batch tokens); points are multiples of 64
DECODE_CEIL_SAMPLES=2     # decode samples per probed batch (one restart each)
DECODE_CEIL_TOKENS=600    # decode length per sample (>= MIN_DECODE_TOKENS to count)
DC_PROBES=""

dc_ge() { python3 -c "import sys; sys.exit(0 if float('${1:-0}') >= float('${2:-0}') else 1)"; }

# Mean decode t/s at batch $1 ($2 = label) into DCM_MEAN. rc 0 ok, 1 no valid sample, 2 STALL.
discover_decode_mean() {
  local B=$1 L=$2 i R DR SPEED OOM VALS=""
  set_batch "$B" >/dev/null; restart
  for i in $(seq 1 "$DECODE_CEIL_SAMPLES"); do
    R=$(DECODE_SAMPLE_MAX=$DECODE_CEIL_TOKENS decode_sample "decode-ceiling $L b=$B #$i") && DR=0 || DR=$?
    [ "$DR" -eq 2 ] && return 2
    IFS='|' read -r SPEED _ _ _ _ OOM _ _ _ <<< "$R"
    if [ "${OOM:-0}" = "0" ] && dc_ge "${SPEED:-0}" 0.01; then VALS="$VALS $SPEED"; fi
  done
  DCM_MEAN=$(python3 -c "v=[float(x) for x in '$VALS'.split()]; print(round(sum(v)/len(v),2) if v else '')")
  DC_PROBES="$DC_PROBES $B:${DCM_MEAN:-none}"
  log "    decode @ batch $B ($L): ${DCM_MEAN:-no valid sample} t/s"
  [ -n "$DCM_MEAN" ]
}

# Clamp PICK / PICK_PF (the caller's locals) to the decode ceiling. See the block comment above.
discover_decode_clamp() {
  local REF=$DECODE_REF_BATCH CEIL THR lo hi mid RC ORIG=$PICK
  DC_PROBES=""; rm -f "/tmp/discover_clamp_${MODEL}.json"
  log ""; log "=== DECODE CEILING (pick=$PICK, reference batch $REF) ==="
  if [ "$PICK" -le "$REF" ]; then log "  pick is not above the reference batch: nothing to clamp"; return 0; fi
  discover_decode_mean "$REF" ceiling; RC=$?
  if [ "$RC" -eq 2 ]; then log "  STALL measuring the decode ceiling — aborting"; exit 1; fi
  if [ "$RC" -ne 0 ]; then log "  WARN: decode unmeasurable at batch $REF — pick kept without a decode check"; return 0; fi
  CEIL=$DCM_MEAN
  THR=$(python3 -c "print(round($CEIL * (1 - $DECODE_CEIL_TOL), 2))")
  log "  decode ceiling ${CEIL} t/s; a pick must decode >= ${THR} t/s"
  discover_decode_mean "$PICK" pick; RC=$?
  if [ "$RC" -eq 2 ]; then log "  STALL — aborting"; exit 1; fi
  if [ "$RC" -eq 0 ] && dc_ge "$DCM_MEAN" "$THR"; then
    log "  pick $PICK holds the ceiling (${DCM_MEAN} t/s): kept"
  else
    log "  pick $PICK decodes ${DCM_MEAN:-nothing valid} t/s < ${THR}: finding the largest batch that holds the ceiling"
    lo=$REF; hi=$PICK
    while [ $((hi - lo)) -gt "$DECODE_CEIL_GRAN" ]; do
      mid=$(( (lo + hi) / 2 / 64 * 64 ))
      [ "$mid" -le "$lo" ] && break
      discover_decode_mean "$mid" bisect; RC=$?
      if [ "$RC" -eq 2 ]; then log "  STALL — aborting"; exit 1; fi
      if [ "$RC" -eq 0 ] && dc_ge "$DCM_MEAN" "$THR"; then lo=$mid; else hi=$mid; fi
    done
    log "  decode clamp: pick $ORIG -> $lo (prefill at the new pick is not re-measured)"
    PICK=$lo; PICK_PF=0
  fi
  MODEL_NAME=$MODEL DC_CEIL=$CEIL DC_THR=$THR DC_REF=$REF DC_ORIG=$ORIG DC_FINAL=$PICK DC_TOL=$DECODE_CEIL_TOL DC_PROBES_ENV="$DC_PROBES" \
  python3 -c '
import json, os
e = os.environ
probes = [{"batch": int(p.split(":")[0]), "decode": (None if p.split(":")[1] == "none" else float(p.split(":")[1]))} for p in e["DC_PROBES_ENV"].split()]
json.dump({"reference_batch": int(e["DC_REF"]), "ceiling_tps": float(e["DC_CEIL"]), "tolerance": float(e["DC_TOL"]),
           "threshold_tps": float(e["DC_THR"]), "pick_before": int(e["DC_ORIG"]), "pick_after": int(e["DC_FINAL"]),
           "probes": probes}, open("/tmp/discover_clamp_%s.json" % os.environ["MODEL_NAME"], "w"), indent=2)
' 2>/dev/null || true
}

# Step 5 for paths outside run_full_suite (reset_parent_full): moe-cache stage for a head after its bench.
moecache_after_bench() {
  local NAME=$1 MC_BEFORE MC_FAM
  [ "$BENCH_MOECACHE" -eq 1 ] || return 0
  [ "$NAME" = "$(family_of "$NAME")" ] || return 0
  MODEL=$NAME
  MC_BEFORE=$(read_ini_val moe-cache-mib); MC_FAM=$(family_members "$NAME")
  log "  $(date +%H:%M:%S) starting moe-cache for $NAME"
  if ( cmd_moecache ); then
    if [ "$(read_ini_val moe-cache-mib)" != "$MC_BEFORE" ]; then
      moecache_sync_family "$NAME" "$MC_FAM"
      if ( cmd_bench ); then moecache_restore_block "$NAME"; log "  re-bench OK after moe-cache for $NAME"
      else log "  re-bench FAILED after moe-cache for $NAME"; fi
    fi
  else
    log "  $NAME: moe-cache tuning FAILED (entry restored)"
  fi
}

# A child inherits its parent's tuning (batch, placement, MTP, moe cache) but not its decode speed: on a
# model with experts in RAM, decode speed depends on the text generated (a reasoning entry measured
# 16-20% above its non-reasoning parent at equal or smaller cache). When the child's `reasoning`
# differs from the parent's, measure its own decode (one decode_sample, as the bench's Phase B: no
# tuning, no prefill) and patch the copied record. INHERIT_REMEASURE=0 keeps the parent's number.
INHERIT_REMEASURE=${INHERIT_REMEASURE:-1}
inherit_remeasure() {
  local PARENT=$1 CHILD=$2 SAVE=$MODEL PR CR R DR SPEED OOM TOKENS FINISH
  [ "$INHERIT_REMEASURE" -eq 1 ] || return 0
  MODEL=$PARENT; PR=$(read_ini_val reasoning); MODEL=$CHILD; CR=$(read_ini_val reasoning)
  if [ "${PR:-off}" = "${CR:-off}" ]; then MODEL=$SAVE; return 0; fi
  SERVED_GRACE=$(served_grace "$(read_ctx)")
  log "  $CHILD: reasoning ${CR:-off} differs from $PARENT's ${PR:-off}: measuring its own decode (no tuning)"
  restart
  R=$(decode_sample "child-decode $CHILD") && DR=0 || DR=$?
  IFS='|' read -r SPEED _ _ _ _ OOM TOKENS _ FINISH <<< "$R"
  if [ "$DR" -ne 0 ] || [ "${OOM:-0}" != "0" ] || ! dc_ge "${SPEED:-0}" 0.01; then
    log "  WARN: could not measure $CHILD's decode (rc=$DR, oom=${OOM:-?}): keeping $PARENT's number"
    MODEL=$SAVE; return 0
  fi
  IC_REC="$MODELS_DIR/$CHILD.json" IC_SPEED=$SPEED IC_TOK=${TOKENS:-0} IC_FIN=${FINISH:-} IC_R=${CR:-off} IC_P=$PARENT python3 -c '
import json, os, datetime
e = os.environ; d = json.load(open(e["IC_REC"])); v = float(e["IC_SPEED"]); n = int(float(e["IC_TOK"] or 0))
d["speed"]["decode_t_s"] = v
d["speed"]["decode_ms_per_tok"] = round(1000 / v, 4)
if n > 0:
    d["speed"]["decode_ms"] = round(n * 1000 / v, 1)
    d["request"]["completion_tokens"] = n; d["request"]["predicted_n"] = n
if e["IC_FIN"]: d["request"]["finish_reason"] = e["IC_FIN"]
d["decode_measured_separately"] = {"reasoning": e["IC_R"], "parent": e["IC_P"], "at": datetime.datetime.now().isoformat(),
    "note": "decode_t_s, decode_ms, decode_ms_per_tok and the decode request fields were measured on this entry; everything else comes from the parent"}
json.dump(d, open(e["IC_REC"], "w"), indent=2)
'
  log "  $CHILD: decode ${SPEED} t/s (parent $PARENT's figure replaced)"
  MODEL=$SAVE
}

# ── cmd_bisect_thorough: legacy exhaustive batch search (kept verbatim) ──
# The pre-refactor cmd_bisect body (batch ceiling + 64-granularity bisect +
# shortlist decode gate), preserved byte-for-byte so `--thorough` reproduces the
# old search. The [test-batch] single-batch block near the top is duplicated into
# the shared cmd_bisect_test_batch helper; it is kept inline here too so a direct
# call to this function still behaves exactly like the original cmd_bisect.
# Args: MODEL, then optional TEST_BATCH.
cmd_bisect_thorough() {
  local TEST_BATCH=0
  if [ $# -ge 2 ] && [[ "$2" =~ ^[0-9]+$ ]]; then
    TEST_BATCH=$2
  fi

  local CTX=$(read_ctx)
  SERVED_GRACE=$(served_grace "$CTX")
  [ -z "$CTX" ] && { log "ERROR: ctx-size not found for [$MODEL]"; exit 1; }

  # Snapshot the model's original batch so a failed run can restore it
  # (a mid-sweep crash must not leave a partial candidate in models.ini).
  local ORIG_BATCH=$(read_batch)
  local RESTORED=0
  restore_batch() {
    [ "${RESTORED:-0}" -eq 1 ] && return
    if [ -n "${ORIG_BATCH:-}" ]; then
      log "  Restoring original batch=$ORIG_BATCH (run did not complete)"
      set_batch "$ORIG_BATCH" >/dev/null 2>&1
    fi
    RESTORED=1
  }
  # Restore on failure only; the success path sets the winner before exiting 0.
  trap 'RC=$?; if [ "$RC" -ne 0 ]; then restore_batch; fi; exit $RC' EXIT

  log "Model: $MODEL | ctx: $CTX | test-batch: $TEST_BATCH"

  if [ "$TEST_BATCH" -gt 0 ] 2>/dev/null; then
    log ""; log "=== TESTING BATCH $TEST_BATCH ==="
    set_batch "$TEST_BATCH"; restart
    log ""; log "=== PHASE 1: TINY PROBE ==="
    local T_RC=0
    tiny_probe || T_RC=$?
    if [ "$T_RC" -eq 2 ]; then log "  STALL — aborting"; exit 1; fi
    if [ "$T_RC" -ne 0 ]; then log "  FAIL"; exit 1; fi
    log "  PASS"
    log ""; log "=== PHASE 2: SATURATION ==="
    local S_RC=0
    saturation_test "$CTX" || S_RC=$?
    if [ "$S_RC" -eq 2 ]; then log "  STALL — aborting"; exit 1; fi
    if [ "$S_RC" -ne 0 ]; then log "  FAILED"; exit 1; fi
    log ""; log "=== PHASE 3: LONG-DECODE ==="
    local LD_RC=0
    long_decode_check || LD_RC=$?
    if [ "$LD_RC" -eq 2 ]; then log "  STALL — aborting"; exit 1; fi
    log ""; log "=== RESULT: batch=$TEST_BATCH ubatch=$TEST_BATCH ==="
    log "=== DONE ==="
    exit 0
  fi

  # ── EARLY RESIDENCY GATE (batch=256): route CPU-compute straight to prefill sweep ──
  log ""; log "=== EARLY RESIDENCY GATE (batch=256) ==="
  set_batch 256; restart
  local R_FIT
  R_FIT=$(residency_probe)
  if [ "$R_FIT" = "STALL" ]; then
    log "  Early gate: STALL — model can't cold-load (network/HF fetch)"
    exit 1
  fi
  if [ "$R_FIT" = "CPU" ]; then
    log "  CPU-compute at batch 256 — skipping ceiling search, running saturation sweep"
    local SWEEP_OUT
    SWEEP_OUT=$(cpu_saturation_sweep "$CTX")
    local WIN WIN_TPS WIN_PREFILL
    WIN=$(echo "$SWEEP_OUT" | cut -d'|' -f1)
    WIN_TPS=$(echo "$SWEEP_OUT" | cut -d'|' -f2)
    WIN_PREFILL=$(echo "$SWEEP_OUT" | cut -d'|' -f3)
    [ -z "$WIN" ] && WIN="$SWEEP_OUT"  # fallback if no pipe present
    set_batch "$WIN"
    local VALIDATED=$WIN PASS=1 CANDIDATES=0
    log ""; log "  *** CPU-compute batch=$WIN chosen: fastest by short-probe prefill (${WIN_TPS} t/s), saturation-safe at 99% ctx ***"
    log ""; log "=== RESULT ==="
    log "  batch=$WIN ubatch=$WIN ctx=$CTX"
    log "  candidates=$CANDIDATES saturation-confirm=$PASS/1"
    log "  CPU-compute early-detected. Batch ranked by short-probe prefill (${WIN_TPS} t/s);"
    [ -n "$WIN_PREFILL" ] && log "  saturation_prefill=${WIN_PREFILL} t/s (real full-context; from last confirm attempt on fallback path)"
    log "  saturation_test confirmed no-OOM at 99% ctx."
    log ""; log "  Next: run bench.sh bench $MODEL"
    log "=== DONE ==="
    exit 0
  fi
  log "  GPU/AMBIGUOUS at batch 256 — proceeding with ceiling search"

  # ── PHASE 1: CEILING SEARCH ──
  # Shared ceiling_probe definition (tiny probe + saturation gate).
  ceiling_probe() {
    local B=$1
    set_batch "$B"; restart
    log "  Tiny probe @ batch=$B..."
    local T_RC=0
    tiny_probe || T_RC=$?
    if [ "$T_RC" -eq 2 ]; then
      log "  STALL at $B (network/HF fetch — not an OOM ceiling)"
      log "  Aborting bisect: model can't cold-load. Re-run when huggingface.co is reachable."
      exit 1
    fi
    local S_RC=0
    if [ "$T_RC" -eq 0 ]; then
      # Residency gate: reject CPU-spilled batches immediately (avoid minutes of saturation).
      # A GPU model that CPU-spills at high batch is above the usable ceiling.
      log "  Probe PASS at $B — checking residency..."
      local R_V
      R_V=$(residency_probe)
      if [ "$R_V" = "CPU" ]; then
        log "  CPU-spillover at $B — not GPU-resident, descending"
        return 1
      fi
      log "  GPU-resident at $B — saturation-validating..."
      saturation_test "$CTX" || S_RC=$?
      if [ "$S_RC" -eq 2 ]; then
        log "  STALL during saturation at $B (network/HF fetch)"
        exit 1
      fi
      if [ "$S_RC" -eq 0 ]; then
        log "  PASS at $B (probe + saturation)"
        return 0
      fi
    fi
    if [ "$S_RC" -eq 3 ]; then
      log "  FORMAT ERROR at $B (500 / peg-native format failure)"
    elif [ "$S_RC" -eq 4 ]; then
      log "  SIZING FAILURE at $B (could not reach compaction)"
    else
      log "  OOM at $B"
    fi
    return 1
  }

  local LO HI VALIDATED PASS CANDIDATES

  # ── PHASE 1: CEILING SEARCH ──
  # Cap search at min(ctx, MAX_BATCH); never probe batches above the cap.
  local CEIL
  CEIL=$(( CTX < MAX_BATCH ? CTX : MAX_BATCH ))
  log ""; log "=== PHASE 1: CEILING SEARCH (ceiling=$CEIL, ctx=$CTX, ladder 2048→up) ==="
  LO=0; HI=0; VALIDATED=0

  # Probe 1: search top (= ctx for small-ctx, capped for large-ctx)
  if ceiling_probe "$CEIL"; then
    LO=$CEIL; HI=$((CEIL + 64)); VALIDATED=$CEIL
    log "  Bracket: lo=$LO (PASS), hi=$HI (assumed OOM above)"
  else
    HI=$CEIL
    if [ "$CEIL" -gt 2048 ]; then
      # Jump to the realistic region and ladder UP by doubling
      if ceiling_probe 2048; then
        LO=2048
        RUNG=2048
        while [ $((RUNG * 2)) -lt "$HI" ]; do
          RUNG=$((RUNG * 2))
          if ceiling_probe "$RUNG"; then
            LO=$RUNG
          else
            HI=$RUNG
            break
          fi
        done
      else
        # 2048 OOMs — halve DOWN from 2048
        HI=2048
        B=1024
        while [ "$B" -ge 64 ]; do
          if ceiling_probe "$B"; then LO=$B; break
          else HI=$B; B=$((B / 2 / 64 * 64)); fi
        done
      fi
    else
      # CEIL <= 2048 and failed — halve down from CEIL
      B=$((CEIL / 2 / 64 * 64))
      while [ "$B" -ge 64 ]; do
        if ceiling_probe "$B"; then LO=$B; break
        else HI=$B; B=$((B / 2 / 64 * 64)); fi
      done
    fi
    if [ "$LO" -eq 0 ]; then
      log "  ERROR: no PASS found at any batch down to 64. Lower ctx or free VRAM (override-tensor=exps=CPU)."
      exit 1
    fi
    log "  Bracket: lo=$LO (PASS), hi=$HI (OOM bound)"
  fi

  # ── PHASE 2: REFINE BISECT (PASS = tiny probe AND saturation, until gap <= 64) ──
  log ""; log "=== PHASE 2: BISECT (lo=$LO, hi=$HI) — saturation-gated ==="
  CANDIDATES=0
  while [ $((HI - LO)) -gt 64 ]; do
    MID=$(((LO + HI) / 2)); REM=$((MID % 64))
    [ "$REM" -lt 32 ] && MID=$((MID - REM)) || MID=$((MID + 64 - REM))
    [ "$MID" -le "$LO" ] && MID=$((LO + 64))
    [ "$MID" -ge "$HI" ] && MID=$((HI - 64))
    [ "$MID" -le "$LO" ] && break; [ "$MID" -ge "$HI" ] && break
    CANDIDATES=$((CANDIDATES + 1))
    log ""; log "  Testing batch=$MID (lo=$LO, hi=$HI, gap=$((HI-LO)))..."
    set_batch "$MID"; restart; log "  Tiny probe..."
    local T_RC=0
    tiny_probe || T_RC=$?
    if [ "$T_RC" -eq 2 ]; then
      log "  STALL at $MID (network/HF fetch) — aborting bisect"
      exit 1
    fi
    if [ "$T_RC" -eq 0 ]; then
      # Residency gate: reject CPU-spilled batches immediately.
      log "  Probe PASS — checking residency..."
      local R_V
      R_V=$(residency_probe)
      if [ "$R_V" = "CPU" ]; then
        log "  CPU-spillover at $MID — not GPU-resident, descending"
        HI=$MID
      else
        log "  GPU-resident at $MID — running saturation..."
        local S_RC=0
        saturation_test "$CTX" || S_RC=$?
        if [ "$S_RC" -eq 2 ]; then
          log "  STALL during saturation at $MID — aborting bisect"
          exit 1
        fi
        if [ "$S_RC" -eq 0 ]; then
          log "  PASS (probe + saturation)"; LO=$MID
        elif [ "$S_RC" -eq 3 ]; then
          log "  FORMAT ERROR (500 / peg-native format failure)"; HI=$MID
        elif [ "$S_RC" -eq 4 ]; then
          log "  SIZING FAILURE (could not reach compaction)"; HI=$MID
        else
          log "  OOM"; HI=$MID
        fi
      fi
    else
      log "  OOM (probe)"; HI=$MID
    fi
  done
  VALIDATED=$LO
  log "  Refined lo=$LO — max batch passing tiny probe AND saturation"

  # ── FINAL CONFIRM (winner already passed saturation in the gated bisect;
  #    this fresh-restart run is the authoritative full-context saturation test) ──
  log ""; log "=== FINAL CONFIRM (batch=$VALIDATED) ==="
  set_batch "$VALIDATED"; restart
  PASS=0
  local S_RC=0
  saturation_test "$CTX" || S_RC=$?
  if [ "$S_RC" -eq 2 ]; then
    log "  STALL during final-confirm saturation — aborting"
    exit 1
  fi
  if [ "$S_RC" -eq 0 ]; then
    PASS=1
    log "  *** VALIDATED batch=$VALIDATED ***"
  else
    log "  Final confirm FAIL — chosen batch $VALIDATED failed full-context saturation"
    log "  Failing model (no auto step-down). Inspect logs; re-run to retry."
    exit 1
  fi

  # ── RESIDENCY GATE + SELECTION ──
  # GPU-resident models: sweep 256→ceiling via gpu_saturation_sweep, which measures
  # decode per rung and picks fastest prefill among decode-healthy candidates.
  # CPU-spilled models: descend to largest GPU-resident ceiling, then sweep.
  log ""; log "=== RESIDENCY CHECK (batch=$VALIDATED) ==="
  local R_VERDICT DESC
  R_VERDICT=$(residency_probe)
  if [ "$R_VERDICT" = "STALL" ]; then
    log "  residency: STALL — model can't cold-load (network/HF fetch)"
    exit 1
  fi
  if [ "$R_VERDICT" = "GPU" ]; then
    log "  ceiling is GPU-resident — running decode-guarded prefill sweep (256→$VALIDATED)"
  else
    # Early gate confirmed GPU-capable at 256; ceiling spilled — descend to largest GPU-resident.
    log "  ceiling spilled — descending to largest GPU-resident batch"
    DESC=$(residency_descend "$VALIDATED")
    local DESC_RC=$?
    if [ "$DESC_RC" -eq 2 ]; then
      log "  residency descend: STALL — model can't cold-load (network/HF fetch)"
      exit 1
    fi
    VALIDATED=$DESC
    log "  Largest GPU-resident batch: $VALIDATED — running decode-guarded prefill sweep (256→$VALIDATED)"
  fi

  # ── GPU SATURATION SWEEP: decode-guarded fastest prefill ──
  local SWEEP_OUT
  SWEEP_OUT=$(gpu_saturation_sweep "$CTX" "$VALIDATED")
  local WIN WIN_TPS WIN_PREFILL
  WIN=$(echo "$SWEEP_OUT" | cut -d'|' -f1)
  WIN_TPS=$(echo "$SWEEP_OUT" | cut -d'|' -f2)
  WIN_PREFILL=$(echo "$SWEEP_OUT" | cut -d'|' -f3)
  [ -z "$WIN" ] && WIN="$SWEEP_OUT"  # fallback
  set_batch "$WIN"

  # ── LONG-DECODE CHECK (on the final chosen batch, not the ceiling) ──
  log ""; log "=== LONG-DECODE CHECK (batch=$WIN) ==="
  set_batch "$WIN"; restart
  local LD_RC=0
  long_decode_check || LD_RC=$?
  if [ "$LD_RC" -ne 0 ]; then
    log "  LONG-DECODE failed (rc=$LD_RC) on chosen batch $WIN — failing model"
    exit 1
  fi

  log ""; log "  *** PERFORMANCE-OPTIMIZED batch=$WIN (${WIN_TPS} t/s, decode-guarded prefill) ***"

  log ""; log "=== RESULT ==="
  log "  batch=$WIN ubatch=$WIN ctx=$CTX"
  log "  candidates=$CANDIDATES saturation-confirm=$PASS/1"
  log "  decode-guarded prefill sweep: fastest prefill among decode-healthy batches (decode ≥ 90% best)"
  [ -n "$WIN_PREFILL" ] && log "  saturation_prefill=${WIN_PREFILL} t/s (real full-context; from last confirm attempt on fallback path)"
  log ""; log "  Next: run bench.sh bench $MODEL"
  log "=== DONE ==="
}

# ── SUBCOMMAND: bisect — thin dispatcher ────────────────────
# Reads the 2nd arg as an optional single-batch test. A positive integer routes to
# the shared cmd_bisect_test_batch (used by BOTH bisect routes). Otherwise dispatch
# between the discover-mode ladder (cmd_bisect_discover) and the legacy
# exhaustive search (cmd_bisect_thorough).
# Default is DISCOVER; --thorough / THOROUGH=1 selects the old exhaustive path.
# BENCH_DISCOVER=1 is a deprecated alias for discover.
cmd_bisect() {
  if [ "$BATCH_ONLY" -eq 1 ] && [ "${THOROUGH:-0}" -eq 1 ]; then
    log "ERROR: --no-confirm/batch is discover-only; drop --thorough"
    exit 1
  fi
  if [ $# -ge 2 ] && [[ "$2" =~ ^[0-9]+$ ]]; then
    if [ "$BATCH_ONLY" -eq 1 ]; then
      log "ERROR: batch-only cannot use a numeric test-batch; that form runs the gates by definition"
      exit 1
    fi
    cmd_bisect_test_batch "$2"
    return
  fi
  if [ "${THOROUGH:-0}" -eq 1 ]; then
    cmd_bisect_thorough "$@"
  else
    cmd_bisect_discover "$@"
  fi
}

# ── Shared single-batch test (both bisect routes) ───────────
# A numeric test-batch runs: tiny probe → saturation → long-decode on that one
# batch. On any failure restores the original batch and exits nonzero (EXIT trap).
# Global MODEL must be set. $1 = batch value.
cmd_bisect_test_batch() {
  local BATCH=$1
  local CTX=$(read_ctx)
  [ -z "$CTX" ] && { log "ERROR: ctx-size not found for [$MODEL]"; exit 1; }
  SERVED_GRACE=$(served_grace "$CTX")
  local ORIG_BATCH=$(read_batch)
  local RESTORED=0
  restore_batch() {
    [ "${RESTORED:-0}" -eq 1 ] && return
    if [ -n "${ORIG_BATCH:-}" ]; then
      log "  Restoring original batch=$ORIG_BATCH (run did not complete)"
      set_batch "$ORIG_BATCH" >/dev/null 2>&1
    fi
    RESTORED=1
  }
  # Restore on failure only; the success path leaves the batch at $BATCH before exiting 0.
  trap 'RC=$?; if [ "$RC" -ne 0 ]; then restore_batch; fi; exit $RC' EXIT

  log "Model: $MODEL | ctx: $CTX | test-batch: $BATCH"
  log ""; log "=== TESTING BATCH $BATCH ==="
  set_batch "$BATCH"; restart
  log ""; log "=== PHASE 1: TINY PROBE ==="
  local T_RC=0
  tiny_probe || T_RC=$?
  if [ "$T_RC" -eq 2 ]; then log "  STALL — aborting"; exit 1; fi
  if [ "$T_RC" -ne 0 ]; then log "  FAIL"; exit 1; fi
  log "  PASS"
  log ""; log "=== PHASE 2: SATURATION ==="
  local S_RC=0
  saturation_test "$CTX" || S_RC=$?
  if [ "$S_RC" -eq 2 ]; then log "  STALL — aborting"; exit 1; fi
  if [ "$S_RC" -ne 0 ]; then log "  FAILED"; exit 1; fi
  log ""; log "=== PHASE 3: LONG-DECODE ==="
  local LD_RC=0
  long_decode_check || LD_RC=$?
  if [ "$LD_RC" -eq 2 ]; then log "  STALL — aborting"; exit 1; fi
  log ""; log "=== RESULT: batch=$BATCH ubatch=$BATCH ==="
  log "=== DONE ==="
  exit 0
}

# ── Sized prefill t/s probe ──────────────────────────
# Same prompt length for EVERY rung of one model so rungs are ranked on identical
# work (prefill t/s falls with prompt length, so a batch-proportional prompt would
# bias large batches down). Length = min(floor(0.75×ctx), 16384) tokens; chars =
# tokens × chars/tok (measure_ratio once at rung 256; fallback 4.0 chars/tok).
# No separate warm-up: the caller's tiny_probe already loaded and warmed the
# instance. Reuses prefill_probe's body approach — log-parsed 'prompt eval time',
# overflow-shrink retry, OOM check.
# Echoes prefill_t_s to stdout; "0" on OOM/crash/parse-fail, "STALL" on a genuine
# network/cold-load stall (fire_request rc 2). Callers keep
# STALL fatal and treat 0 as a rung failure. Progress → stderr.
# the SAME measurement rule applies to every point in the JSON
# — a ladder rung and a refinement candidate are measured identically. So the
# "first probe under 5 s → median of three" policy lives HERE (in the one function
# both the ladder and discover_measure_candidate call), not only in the refinement
# path. Every sized-prefill value recorded for a batch is therefore a median when
# the probe is fast, never a single high-noise sample that could out-rank a median.
# the FIRST prefill at a new ubatch shape pays a one-time setup cost (CUDA
# graph capture for that shape), which weighs more on larger ubatches (a fixed-
# length probe holds fewer of them). So run ONE untimed warm-up probe first, then
# take the timed sample(s): a slow probe (>5 s, every 64K/256K and CPU-compute
# model) is one timed sample after warm-up; a fast probe is the median of three.
prefill_probe_sized() {
  local CTX=${1:-65536} WARM T0 RAW0 RAW1 RAW2
  WARM=$(prefill_probe_sized_raw "$CTX")
  if [ "$WARM" = "STALL" ]; then echo "STALL"; return 0; fi
  if [ "$WARM" = "0" ] || [ -z "$WARM" ]; then echo "0"; return 0; fi
  log "  prefill-sized: warm-up done (~${WARM} t/s)" >&2
  T0=$(date +%s)
  RAW0=$(prefill_probe_sized_raw "$CTX")
  if [ "$RAW0" = "STALL" ]; then echo "STALL"; return 0; fi
  if [ "$RAW0" = "0" ] || [ -z "$RAW0" ] || [ $(( $(date +%s) - T0 )) -ge 5 ]; then
    echo "${RAW0:-0}"
    return 0
  fi
  RAW1=$(prefill_probe_sized_raw "$CTX")
  RAW2=$(prefill_probe_sized_raw "$CTX")
  local MED
  MED=$(python3 -c "
vals=[]
for v in ['$RAW0','$RAW1','$RAW2']:
    try:
        f=float(v)
        if f>0: vals.append(f)
    except Exception: pass
print('%.1f' % sorted(vals)[len(vals)//2])
" 2>/dev/null || echo "$RAW0")
  log "  prefill-sized: median-of-3 (probe <5s) → ${MED} t/s" >&2
  echo "$MED"
}
prefill_probe_sized_raw() {
  local CTX=${1:-65536}
  local PROBE_TOKENS
  PROBE_TOKENS=$(python3 -c "print(int(min(int($CTX * 0.75), 16384)))")
  local CPT=4.0
  if python3 -c "exit(0 if float(${CHARS_PER_TOK:-0}) > 0 else 1)" 2>/dev/null; then
    CPT=$CHARS_PER_TOK
  fi
  local PROBE_CHARS
  PROBE_CHARS=$(python3 -c "print(int($PROBE_TOKENS * $CPT))")
  [ "$PROBE_CHARS" -lt 16 ] && PROBE_CHARS=16
  local MAX_ATTEMPTS=15 ATTEMPT=0

  while [ "$ATTEMPT" -lt "$MAX_ATTEMPTS" ]; do
    ATTEMPT=$((ATTEMPT + 1))
    python3 -c "
import json
filler = 'The history of computing is long and complex. '
n = $PROBE_CHARS
prompt = (filler * ((n // len(filler)) + 1))[:n]
# cache_prompt:false so no prefix of the prompt is served from the slot's prompt
# cache (measure_ratio runs a filler prefix just before rung 256); otherwise the
# log-parsed throughput is a few-token figure, not the full probe.
payload = {'model':'$MODEL','messages':[{'role':'user','content':prompt}],'max_tokens':1,'ignore_eos':True,'cache_prompt':False}
with open('/tmp/pp_sized.json','w') as f: json.dump(payload, f)
"
    fire_request /tmp/pp_sized.json /tmp/pp_sized_out.json "prefill-sized" "$(adaptive_timeout 1)"
    local RC=$?
    # a genuine network/cold-load stall (fire_request rc 2) is
    # signalled as STALL so the caller can keep it fatal; every other failure
    # (OOM, crash, unparseable response) returns 0 and becomes a rung failure.
    if [ "$RC" -eq 2 ]; then echo "STALL"; return 0; fi

    local WATCH=0
    while kill -0 $FIRE_PID 2>/dev/null; do
      if [ "$(oom_count_since_mark)" -gt 0 ]; then kill $FIRE_PID 2>/dev/null; break; fi
      WATCH=$((WATCH + 1))
      [ $((WATCH % 10)) -eq 0 ] && log "    prefill-sized: still running (${WATCH}x2s)" >&2
      sleep 2
    done
    wait $FIRE_PID 2>/dev/null || true

    # Overflow → shrink and retry (mirrors saturation_test / prefill_probe).
    if grep -q "exceeds the available context" /tmp/pp_sized_out.json 2>/dev/null; then
      PROBE_CHARS=$((PROBE_CHARS * 9 / 10))
      [ "$PROBE_CHARS" -lt 16 ] && PROBE_CHARS=16
      log "    prefill-sized: overflow rejected (attempt $ATTEMPT) — shrinking to ${PROBE_CHARS} chars" >&2
      continue
    fi

    local OOM=$(oom_count_since_mark)
    if [ "$OOM" -gt 0 ]; then echo "0"; return 0; fi

    # Parse the "prompt eval time" summary line from LOG_MARK forward.
    local PPMATCH
    PPMATCH=$(docker logs $DOCKER_LOG 2>&1 | tail -n +$((LOG_MARK + 1)) \
      | grep "prompt eval time" | tail -1 \
      | grep -oE '[0-9]+\.?[0-9]* tokens per second' | awk '{print $1}')
    if [ -n "$PPMATCH" ] && [ "$PPMATCH" != "0" ]; then
      log "  prefill-sized: ${PPMATCH} t/s (~${PROBE_TOKENS} tokens, ${PROBE_CHARS} chars)" >&2
      echo "$PPMATCH"
      return 0
    fi
    # Parse failed — no useful data, don't retry (model served but output unreadable).
    echo "0"
    return 0
  done
  echo "0"
}

# ── SUBCOMMAND: bisect discover mode (the default) ──
# One coarse ladder (powers of two from 256 up to min(ctx, MAX_BATCH)), three cheap
# measurements per rung (tiny → residency → sized prefill), then a smallest-within-
# 3%-of-best pick (optional ceiling-edge midpoint refinement), then one-restart
# confirm at pick (saturation + long-decode + decode-cliff check). Safety gates are
# unchanged (OOM grep source-of-truth, residency verdict, ini restore on failure).
# Sets the winning batch in models.ini; writes /tmp/discover_points.txt and
# /tmp/discover_${MODEL}.json. Same restore-on-nonzero EXIT trap as the thorough path.
# Args: MODEL, then optional TEST_BATCH (numeric → shared cmd_bisect_test_batch).
cmd_bisect_discover() {
  # Shared single-batch test path (defensive: the dispatcher also routes numeric
  # batches here before ever reaching this function).
  if [ $# -ge 2 ] && [[ "$2" =~ ^[0-9]+$ ]]; then
    cmd_bisect_test_batch "$2"
    return
  fi

  local CTX=$(read_ctx)
  [ -z "$CTX" ] && { log "ERROR: ctx-size not found for [$MODEL]"; exit 1; }
  SERVED_GRACE=$(served_grace "$CTX")

  local ORIG_BATCH=$(read_batch)
  local RESTORED=0
  restore_batch() {
    [ "${RESTORED:-0}" -eq 1 ] && return
    if [ -n "${ORIG_BATCH:-}" ]; then
      log "  Restoring original batch=$ORIG_BATCH (run did not complete)"
      set_batch "$ORIG_BATCH" >/dev/null 2>&1
    fi
    RESTORED=1
  }
  # Restore on failure only; the success path sets the winner before exiting 0.
  trap 'RC=$?; if [ "$RC" -ne 0 ]; then restore_batch; fi; exit $RC' EXIT

  log "Model: $MODEL | ctx: $CTX | mode: discover"
  local CAP=$(( CTX < MAX_BATCH ? CTX : MAX_BATCH ))
  # Fixed prompt length per model, for the prefill probe and the single-ubatch label.
  local PROBE_TOKENS
  PROBE_TOKENS=$(python3 -c "print(int(min(int($CTX * 0.75), 16384)))")

  # a "simple" non-MTP model has no draft to spill and no override-tensor (CPU
  # expert offload), so neither DEC_BASE nor the pick decode sample / cliff check
  # can change the batch answer: skip them. Residency is NOT skipped: -fit budgets
  # the compute buffer, which grows with batch, and moves layers to CPU with no
  # OOM. Saturation, long-decode and the OOM gates are unchanged.
  local SIMPLE_NONMTP=0
  if ! grep -q "spec-type.*draft-" <(read_section) \
     && ! grep -q "override-tensor" <(read_section); then
    SIMPLE_NONMTP=1
  fi

  # ── Phase A: one ladder, three measurements per rung ──
  log ""; log "=== DISCOVER LADDER (cap=$CAP, prefill probe ~${PROBE_TOKENS} tokens) ==="
  local POINTS=/tmp/discover_points.txt
  : > "$POINTS"
  # B0: the first rung. 256, halved down to 64 when 256 already fails at load
  # (an entry whose fixed weights leave little VRAM, e.g. Inkling's loop-GPU).
  local B0=256 B=256
  local MODE=""                 # "", GPU, or CPU (CPU skips residency + decode-cliff)
  local BEST_PREFILL=0
  local PREV_BELOW=0
  local CEIL_FAIL_B="" CEIL_FAIL_R="" CEIL_BREAK=""   # ceiling info (informational)
  local DEC_BASE="" DEC_BASE_RC=0
  local PASS_B=() PASS_P=()     # parallel arrays of PASS rungs (ascending B)
  local PICK=0 PICK_PF=0
  local STEPS_DN=0

  while [ "$B" -le "$CAP" ]; do
    log ""; log "--- rung batch=$B ---"
    set_batch "$B"; restart
    log "  Tiny probe @ batch=$B..."
    local T_RC=0
    tiny_probe || T_RC=$?
    if [ "$T_RC" -eq 2 ]; then
      log "  STALL at $B (network/HF fetch — not an OOM ceiling)"
      log "  Aborting bisect: model can't cold-load. Re-run when huggingface.co is reachable."
      exit 1
    fi
    if [ "$T_RC" -ne 0 ]; then
      log "  OOM at $B (tiny probe / load)"
      echo "$B OOM" >> "$POINTS"
      CEIL_FAIL_B=$B; CEIL_FAIL_R="OOM"; CEIL_BREAK=1
      if [ "$B" -eq "$B0" ] && [ "${#PASS_B[@]}" -eq 0 ] && [ "$B0" -gt 64 ]; then
        B0=$((B0 / 2)); B=$B0; CEIL_BREAK=""
        log "  first rung failed — starting the ladder lower, at $B0"
        continue
      fi
      break
    fi
    log "  Tiny PASS @ $B"

    # Residency on every rung (skipped entirely once MODE=CPU).
    if [ "$MODE" != "CPU" ]; then
      local R_V
      R_V=$(residency_probe)
      if [ "$R_V" = "STALL" ]; then
        log "  STALL during residency at $B — aborting discover"
        exit 1
      fi
      if [ "$R_V" = "CPU" ]; then
        if [ "$B" -eq "$B0" ]; then
          log "  CPU-compute detected at batch $B0 → MODE=CPU (no residency probes after this rung)"
          MODE="CPU"
        else
          log "  CPU-spillover at $B — not GPU-resident, stopping ladder"
          echo "$B SPILL" >> "$POINTS"
          CEIL_FAIL_B=$B; CEIL_FAIL_R="SPILL"; CEIL_BREAK=1
          break
        fi
      else
        MODE="GPU"
        if [ "$R_V" = "AMBIGUOUS" ]; then
          log "  AMBIGUOUS at $B (treated as GPU — not-proven-CPU counts as GPU)"
        else
          log "  GPU-resident at $B"
        fi
      fi
    fi

    # Measure chars-per-token once (before the first sized prefill, at rung 256).
    if ! python3 -c "exit(0 if float(${CHARS_PER_TOK:-0}) > 0 else 1)" 2>/dev/null; then
      measure_ratio >&2 || true
    fi

    # Sized prefill probe (identical prompt length on every rung).
    # STALL (genuine network/cold-load) stays fatal; any 0 —
    # OOM, crash (recognised by OMG_GREP or not), or unparseable — is a rung
    # failure that sets the ceiling. The tiny probe already proved the model loads,
    # so a probe that returns nothing means the batch is bad, not the network.
    local PF=0
    PF=$(prefill_probe_sized "$CTX")
    if [ "$PF" = "STALL" ]; then
      log "  prefill probe STALL at $B — aborting discover"
      exit 1
    fi
    if [ "$PF" = "0" ]; then
      log "  OOM at $B (prefill probe)"
      echo "$B OOM" >> "$POINTS"
      CEIL_FAIL_B=$B; CEIL_FAIL_R="OOM"; CEIL_BREAK=1
      break
    fi
    local SINGLE=""
    [ "$B" -ge "$PROBE_TOKENS" ] && SINGLE=" (single-ubatch)"
    log "  batch=$B prefill=${PF} t/s$SINGLE — PASS"
    PASS_B+=("$B"); PASS_P+=("$PF")
    echo "$B PASS $PF" >> "$POINTS"

    # Decode baseline at the first GPU rung (256), after the prefill measurement.
    # skipped for simple non-MTP models (decode is batch-independent).
    # Batch-only: skipped too — its only consumer is the confirm-phase cliff check.
    if [ "$B" -eq "$B0" ] && [ "$MODE" = "GPU" ] && [ "$SIMPLE_NONMTP" -eq 0 ] \
       && [ "$BATCH_ONLY" -eq 0 ]; then
      if ! DEC_BASE=$(decode_sample "256-baseline"); then
        log "  STALL during 256 decode baseline — aborting discover"
        exit 1
      fi
      DEC_BASE_RC=0
      local DB_SPEED DB_TOK
      DB_SPEED=$(echo "$DEC_BASE" | cut -d'|' -f1)
      DB_TOK=$(echo "$DEC_BASE" | cut -d'|' -f7)
      log "  DEC_BASE (batch 256): ${DB_SPEED:-?} t/s, ${DB_TOK:-0} tokens"
    fi

    # Two consecutive PASS rungs below best×(1−PREFILL_TOL) → past the peak, stop.
    if python3 -c "exit(0 if float($PF) > float($BEST_PREFILL) else 1)" 2>/dev/null; then
      BEST_PREFILL=$PF
    fi
    local THIS_BELOW=0
    if python3 -c "exit(0 if float($PF) < float($BEST_PREFILL) * (1 - $PREFILL_TOL) else 1)" 2>/dev/null; then
      THIS_BELOW=1
    fi
    if [ "$THIS_BELOW" -eq 1 ] && [ "$PREV_BELOW" -eq 1 ]; then
      log "  Two consecutive PASS rungs below best (${BEST_PREFILL}) — stopping ladder (peak passed)"
      CEIL_BREAK=2
      break
    fi
    PREV_BELOW=$THIS_BELOW
    B=$((B * 2))
  done

  # Summary of the coarse ladder (informational ceiling; nothing downstream consumes it).
  local LADDER_TXT
  LADDER_TXT=$(python3 -c "
lines = [l.split() for l in open('$POINTS') if l.strip()]
out = []
for toks in lines:
    b = toks[0]
    if toks[1] == 'PASS': out.append(b + '=' + toks[2])
    else: out.append(b + '=' + toks[1])
print(' '.join(out))
")
  log ""; log "  ladder: $LADDER_TXT"
  local HIGHPASS=0
  [ "${#PASS_B[@]}" -gt 0 ] && HIGHPASS=${PASS_B[${#PASS_B[@]}-1]}
  local MODE_TXT=${MODE:-unknown}
  if [ -n "$CEIL_FAIL_B" ]; then
    log "  mode=$MODE_TXT  ceiling(coarse)=${HIGHPASS} PASS / ${CEIL_FAIL_B} ${CEIL_FAIL_R}"
  else
    log "  mode=$MODE_TXT  ceiling(coarse) ≥ ${HIGHPASS} PASS (not probed higher)"
  fi
  if [ "${#PASS_B[@]}" -eq 0 ]; then
    log "  ERROR: no batch passed at any rung down to $B0. Lower ctx or free VRAM (fewer weights on the GPU)."
    exit 1
  fi

  # ── Phase B: pick = best PASS point; golden-section refinement ──
  # PREFILL_TOL default 0 → best-measured rung; a user-set value keeps the
  # smallest-within-tolerance rule. Refinement tracks extra points in
  # REFINE_B[]/REFINE_P[] (for step-down + JSON), never in the ladder arrays.
  local THRESH
  THRESH=$(python3 -c "print(float($BEST_PREFILL) * (1 - $PREFILL_TOL))")
  PICK=0
  for idx in "${!PASS_B[@]}"; do
    if python3 -c "exit(0 if float('${PASS_P[$idx]}') >= float($THRESH) else 1)" 2>/dev/null; then
      PICK=${PASS_B[$idx]}; PICK_PF=${PASS_P[$idx]}; break
    fi
  done
  [ "$PICK" -eq 0 ] && { PICK=${PASS_B[0]}; PICK_PF=${PASS_P[0]}; }
  log "  best prefill=${BEST_PREFILL} t/s; pick=$PICK (TOL=$PREFILL_TOL)"

  local REFINE_B=() REFINE_P=()

  # Measure one candidate batch. Echoes its prefill t/s, or "0" if it is not a
  # PASS (OOM / CPU-spill / probe failure). rc 2 = STALL (abort).
  # All progress (set_batch/restart/tiny_probe/residency/log) goes to stderr so
  # stdout carries ONLY the numeric prefill when captured via $(...) — otherwise
  # the points append and the caller's parse are polluted by progress lines.
  # Optional $2 (SKIP_RES=1) forces residency to be skipped even for a
  # GPU model — used for interior points of a PASS/PASS bracket:
  # memory is monotonic in batch, so nothing between two passing rungs can spill.
  discover_measure_candidate() {
    local CB=$1 SKIP_RES=${2:-0}
    set_batch "$CB" >&2; restart >&2
    local TR=0
    tiny_probe >&2 || TR=$?
    if [ "$TR" -eq 2 ]; then log "  STALL measuring candidate $CB — aborting" >&2; return 2; fi
    if [ "$TR" -ne 0 ]; then echo "0"; return 0; fi
    if [ "$SKIP_RES" -ne 1 ] && [ "$MODE" != "CPU" ]; then
      local RV
      RV=$(residency_probe)
      if [ "$RV" = "CPU" ]; then echo "0"; return 0; fi
      if [ "$RV" = "STALL" ]; then log "  STALL at $CB (residency) — aborting" >&2; return 2; fi
    fi
    # prefill_probe_sized now does the <5s median-of-3 itself (the SAME
    # rule the ladder uses), so every batch is measured identically.
    # a genuine stall aborts (rc 2); any 0 is a failed candidate
    # (the caller makes it the new upper bound).
    local CPF
    CPF=$(prefill_probe_sized "$CTX")
    if [ "$CPF" = "STALL" ]; then log "  STALL at $CB (prefill) — aborting" >&2; return 2; fi
    if [ "$CPF" = "0" ] || [ -z "$CPF" ]; then echo "0"; return 0; fi
    echo "$CPF"
    return 0
  }

  # ── Phase B refinement — golden-section; depth is a setting
  # (--refine=64|coarse|off) ──
  # 64 (default): always refine the bracket around the pick down to
  # 64-token granularity. coarse: the SAME loop with the coarse
  # stop rules (noise gate + coarse resolution). off: no refinement. Refinement runs for
  # ALL modes when on: the prefill curve is not flat where it matters on simple
  # non-MTP models (lfm 8K/16K/32K rose to 2112/2176/3008) or CPU-compute
  # (gpt-oss rises to 2048, falls at 4096). The simple non-MTP shortcut only skips
  # decode samples, not prefill refinement.

  # find_measured $batch: echo the stored prefill of an already-measured PASS
  # point (ladder rung or refinement), or nothing if it was never measured.
  find_measured() {
    local q=$1 i
    for i in "${!REFINE_B[@]}"; do
      if [ "${REFINE_B[$i]}" -eq "$q" ]; then echo "${REFINE_P[$i]}"; return 0; fi
    done
    for i in "${!PASS_B[@]}"; do
      if [ "${PASS_B[$i]}" -eq "$q" ]; then echo "${PASS_P[$i]}"; return 0; fi
    done
    return 0
  }

  # Measure one golden candidate in the MAIN shell. It returns its result through
  # the global GOLD_RES (not stdout) so the REFINE_B[]/REFINE_P[]/POINTS/PICK
  # bookkeeping survives — a $( )-wrapped function would run in a subshell and lose
  # those mutations. GOLD_RES = "0" when the candidate failed (OOM/CPU-spill/probe
  # failure → caller makes it the new upper bound). Exits on STALL.
  GOLD_RES=""
  golden_probe() {
    local CB=$1 SK=$2 MF
    GOLD_RES=""
    MF=$(discover_measure_candidate "$CB" "$SK") || { log "  STALL at $CB — aborting"; exit 1; }
    if [ "$MF" = "0" ] || [ -z "$MF" ]; then
      log "  golden $CB failed (OOM/CPU-spill/probe) — becomes new upper bound" >&2
      echo "$CB FAIL" >> "$POINTS"
      GOLD_RES="0"; return 0
    fi
    # CPU-compute probes are single timed samples (over 5s → no median)
    # and noisier than GPU probes (e.g. 3392 at 1564 between neighbours 1825/1786,
    # a 13% outlier). Cheap guard: when a CPU-compute candidate measures >5% below
    # BOTH of its measured neighbours (nearest measured batch above and below), it
    # is a likely outlier — re-probe once and keep the higher value. One extra
    # probe only when triggered.
    if [ "$MODE" = "CPU" ]; then
      # Nearest already-recorded measured batch strictly below and above CB, across
      # both the ladder rungs and prior refinement points.
      local LO=0 HI=0 LO_PF="" HI_PF="" PB j
      for j in "${!PASS_B[@]}"; do
        PB=${PASS_B[$j]}
        [ "$PB" -lt "$CB" ] && [ "$PB" -gt "$LO" ] && { LO=$PB; LO_PF=${PASS_P[$j]}; }
        [ "$PB" -gt "$CB" ] && { [ "$HI" -eq 0 ] || [ "$PB" -lt "$HI" ]; } && { HI=$PB; HI_PF=${PASS_P[$j]}; }
      done
      for j in "${!REFINE_B[@]}"; do
        PB=${REFINE_B[$j]}
        [ "$PB" -lt "$CB" ] && [ "$PB" -gt "$LO" ] && { LO=$PB; LO_PF=${REFINE_P[$j]}; }
        [ "$PB" -gt "$CB" ] && { [ "$HI" -eq 0 ] || [ "$PB" -lt "$HI" ]; } && { HI=$PB; HI_PF=${REFINE_P[$j]}; }
      done
      if [ -n "$LO_PF" ] && [ -n "$HI_PF" ]; then
        if python3 -c "exit(0 if float('$MF') < float('$LO_PF') * 0.95 and float('$MF') < float('$HI_PF') * 0.95 else 1)" 2>/dev/null; then
          log "  golden $CB (${MF} t/s) >5% below both neighbours ($LO=${LO_PF}, $HI=${HI_PF}) on CPU — re-probing once" >&2
          local MF2
          MF2=$(discover_measure_candidate "$CB" "$SK") || { log "  STALL re-probing $CB — aborting"; exit 1; }
          if [ -n "$MF2" ] && [ "$MF2" != "0" ]; then
            python3 -c "exit(0 if float('$MF2') > float('$MF') else 1)" 2>/dev/null && MF=$MF2
            log "  golden $CB re-probe → ${MF2} t/s; keeping ${MF} t/s" >&2
          fi
        fi
      fi
    fi
    REFINE_B+=("$CB"); REFINE_P+=("$MF")
    echo "$CB PASS $MF" >> "$POINTS"
    if python3 -c "exit(0 if float('$MF') > float('$PICK_PF') else 1)" 2>/dev/null; then
      log "  golden $CB (${MF} t/s) > best pick $PICK (${PICK_PF} t/s) — adopt as pick" >&2
      PICK=$CB; PICK_PF=$MF
    fi
    GOLD_RES=$MF
    return 0
  }

  # refinement depth is a setting (one of 64|coarse|off, validated
  # at startup). off → no refinement at all: pick stays the best ladder rung and
  # no bracket is computed.
  if [ "$REFINE_MODE" = "off" ]; then
    log "  refinement off (mode=off) — pick stays the best ladder rung $PICK (${PICK_PF} t/s)"
  else
  # ── Bracket determination ──
  # BLO = nearest measured PASS strictly below PICK (the first rung B0 if none); BHI = nearest
  # measured PASS strictly above PICK if one exists; else, at a ceiling edge
  # (PICK==HIGHPASS with an OOM/SPILL rung above), BHI = that failed rung; else
  # PICK is the top measured rung with nothing above (ladder ended at/below cap
  # with the best at the top) — refine DOWN in [BLO, PICK], because the
  # true prefill peak can sit between the lower rung and the cap at a non-rung
  # (lfm 4K: pick 4096 = cap, peak actually ~3K, bracket [2048, 4096] must be
  # searched). Exception: if BLO >= PROBE_TOKENS the whole bracket is a single
  # ubatch of the same prompt and measures identically — skip and log why.
  local BLO=0 BHI=0 PB B_IDX CEIL_EDGE=0
  for B_IDX in "${!PASS_B[@]}"; do
    PB=${PASS_B[$B_IDX]}
    if [ "$PB" -lt "$PICK" ] && [ "$PB" -gt "$BLO" ]; then BLO=$PB; fi
    if [ "$PB" -gt "$PICK" ] && { [ "$BHI" -eq 0 ] || [ "$PB" -lt "$BHI" ]; }; then BHI=$PB; fi
  done
  [ "$BLO" -eq 0 ] && BLO=$B0
  if [ "$BHI" -eq 0 ]; then
    if [ "$PICK" -eq "$HIGHPASS" ] && [ -n "$CEIL_FAIL_B" ] \
       && { [ "$CEIL_FAIL_R" = "OOM" ] || [ "$CEIL_FAIL_R" = "SPILL" ]; } \
       && [ "$CEIL_FAIL_B" -gt "$PICK" ]; then
      BHI=$CEIL_FAIL_B          # ceiling edge: upper bound is the failed rung
      CEIL_EDGE=1
    elif [ "$BLO" -ge "$PROBE_TOKENS" ]; then
      log "  top-rung pick=$PICK, whole bracket [${BLO}, ${PICK}] is single-ubatch (BLO ${BLO} >= probe ${PROBE_TOKENS}) — skip refinement"
      BHI=$BLO
    else
      BHI=$PICK                 # top rung, nothing above: refine [BLO, PICK]
    fi
  fi

  if [ "$BHI" -le "$BLO" ]; then
    log "  no bracket above/below — skip refinement (lo=$BLO hi=$BHI)"
  else
    # Resolution / width stop and the noise gate depend on REFINE_MODE.
    #   mode 64:   golden-section to a 64-token bracket.
    #   mode coarse: the SAME loop, but stop when a step's better interior point
    #     does not beat the pre-step best by PREFILL_NOISE, and stop the bracket at
    #     the coarse resolution — max(64, 6% of lower) at a ceiling edge, else
    #     max(256, 6% of best). Typically one to three probes.
    # Warm-up + median-of-3 stay on in every mode (they are a measurement rule,
    # not a resolution choice).
    local WSTOP=64 NOISE_GATE=0
    if [ "$REFINE_MODE" = "coarse" ]; then
      NOISE_GATE=1
      if [ "$CEIL_EDGE" -eq 1 ]; then
        WSTOP=$(python3 -c "print(max(64, round(0.06*$BLO)))")
      else
        WSTOP=$(python3 -c "print(max(256, round(0.06*$PICK)))")
      fi
    fi
    log ""; log "  refinement (mode=$REFINE_MODE): bracket [$BLO, $BHI] → ${WSTOP}-token granularity"
    # Golden-section maximisation of prefill over [GS_LO, GS_HI], candidates
    # rounded to 64 and any point already measured is reused (never re-probed).
    # Endpoints are measured PASS rungs except when BHI is the failed ceiling rung
    # — its value is never compared, only used to bound the search (memory is
    # monotonic in batch, so a point above a spill/fail also fails). Residency is
    # skipped on an interior probe whenever the current upper bound is itself a
    # measured PASS (nothing in a PASS/PASS bracket can spill); it runs only while
    # the active upper bound is a failed (unmeasured) rung and not MODE=CPU.
    local GS_LO=$BLO GS_HI=$BHI GS_STEPS=0 GSW GA GB FGA FGB UPPER_MEAS SKRES STEP_BEST STEP_BETTER
    while [ $((GS_HI - GS_LO)) -gt "$WSTOP" ] && [ "$GS_STEPS" -lt 14 ]; do
      STEP_BEST=$PICK_PF       # best entering this step (coarse noise gate)
      GS_STEPS=$((GS_STEPS + 1))
      GSW=$((GS_HI - GS_LO))
      GA=$(( GS_LO + GSW * 382 / 1000 )); GA=$(( GA / 64 * 64 ))   # interior, ~0.382
      GB=$(( GS_HI - GSW * 382 / 1000 )); GB=$(( GB / 64 * 64 ))   # interior, ~0.618
      [ "$GA" -le "$GS_LO" ] && GA=$(( GS_LO + 64 ))
      [ "$GB" -ge "$GS_HI" ] && GB=$(( GS_HI - 64 ))
      if [ "$GB" -le "$GA" ]; then
        # Too narrow for a pair, but it may still hold one 64-grid point (e.g.
        # [128, 256] holds only 192, when the ladder started below 256): probe
        # it once, so a passing, faster point is not left untested.
        local GM=$(( (GS_LO + GS_HI) / 2 / 64 * 64 ))
        [ "$GM" -le "$GS_LO" ] && GM=$(( GS_LO + 64 ))
        if [ "$GM" -lt "$GS_HI" ] && [ -z "$(find_measured "$GM")" ]; then
          UPPER_MEAS=$(find_measured "$GS_HI")
          SKRES=1
          if [ "$MODE" != "CPU" ] && [ -z "$UPPER_MEAS" ]; then
            SKRES=0
          fi
          log ""; log "  golden: bracket [$GS_LO, $GS_HI] holds one interior point — probing $GM (residency=${SKRES})"
          golden_probe "$GM" "$SKRES"
          if [ "$GOLD_RES" = "0" ] || [ -z "$GOLD_RES" ]; then
            log "  golden $GM failed — pick stays $PICK"
          fi
        else
          log "  golden: bracket [$GS_LO, $GS_HI] can't admit a new interior point — stop"
        fi
        break
      fi
      # Residency policy for interior probes this step.
      UPPER_MEAS=$(find_measured "$GS_HI")
      SKRES=1
      if [ "$MODE" != "CPU" ] && [ -z "$UPPER_MEAS" ]; then
        SKRES=0
      fi
      log ""; log "  golden step $GS_STEPS: bracket [$GS_LO, $GS_HI] (a=$GA b=$GB, residency=${SKRES})"
      FGA=$(find_measured "$GA")
      if [ -z "$FGA" ]; then
        golden_probe "$GA" "$SKRES"
        FGA=$GOLD_RES
        if [ "$FGA" = "0" ] || [ -z "$FGA" ]; then
          log "  golden GA=$GA failed — upper bound → $GA"
          GS_HI=$GA; continue
        fi
      else
        log "  golden: reuse GA=$GA (${FGA} t/s)" >&2
      fi
      FGB=$(find_measured "$GB")
      if [ -z "$FGB" ]; then
        golden_probe "$GB" "$SKRES"
        FGB=$GOLD_RES
        if [ "$FGB" = "0" ] || [ -z "$FGB" ]; then
          log "  golden GB=$GB failed — upper bound → $GB"
          GS_HI=$GB; continue
        fi
      else
        log "  golden: reuse GB=$GB (${FGB} t/s)" >&2
      fi
      # Keep the sub-bracket that CONTAINS the better interior point (max search):
      # better at GA (left) → the max is in [GS_LO, GB], so hi=GB; else lo=GA.
      if python3 -c "exit(0 if float('$FGA') >= float('$FGB') else 1)" 2>/dev/null; then
        GS_HI=$GB
        STEP_BETTER=$FGA
      else
        GS_LO=$GA
        STEP_BETTER=$FGB
      fi
      log "  golden: GA=$GA=${FGA} t/s GB=$GB=${FGB} t/s → bracket [$GS_LO, $GS_HI]" >&2
      # Coarse noise gate: keep refining only while the better
      # interior point this step beats the pre-step best by PREFILL_NOISE.
      if [ "$NOISE_GATE" -eq 1 ]; then
        if ! python3 -c "exit(0 if float('$STEP_BETTER') > float('$STEP_BEST') * (1 + $PREFILL_NOISE) else 1)" 2>/dev/null; then
          log "  coarse: $STEP_BETTER t/s within noise of pre-step best ${STEP_BEST} (noise ${PREFILL_NOISE}) — stop"
          break
        fi
      fi
    done
  fi
  fi

  log "  after refinement: pick=$PICK (${PICK_PF} t/s)"

  # The pick must hold the decode ceiling (see discover_decode_clamp): CPU-placed entries are never
  # decode-checked otherwise, and for GPU-placed ones the later checks only catch a spill past
  # DECODE_CLIFF (30%) or a CPU residency verdict.
  if [ "$DECODE_CLAMP" -eq 1 ] && { [ "$MODE" = "CPU" ] || [ "$MODE" = "GPU" ]; }; then discover_decode_clamp; fi

  local CONFIRM_STATUS=passed

  # On a confirm failure, step down through the measured points
  # (refinement points first, largest below PICK, then ladder rungs). Echoes the
  # largest measured PASS point strictly below $1, or empty if none.
  discover_stepdown_candidate() {
    local CUR=$1 BESTDN=0
    local i
    for i in "${!REFINE_B[@]}"; do
      if [ "${REFINE_B[$i]}" -lt "$CUR" ] && [ "${REFINE_B[$i]}" -gt "$BESTDN" ]; then BESTDN=${REFINE_B[$i]}; fi
    done
    for i in "${!PASS_B[@]}"; do
      if [ "${PASS_B[$i]}" -lt "$CUR" ] && [ "${PASS_B[$i]}" -gt "$BESTDN" ]; then BESTDN=${PASS_B[$i]}; fi
    done
    echo "$BESTDN"
  }

  # ── Phase C: confirm at PICK (one restart per attempt; ≤2 step-downs, unlimited for CPU spill) ──
  set_batch "$PICK"
  log ""; log "=== DISCOVER CONFIRM (pick=$PICK, mode=$MODE) ==="
  while :; do
    log "  Confirm restart @ pick=$PICK..."
    set_batch "$PICK"; restart

    # Residency at the pick (simple non-MTP, GPU mode): refinement points between
    # two PASS rungs were not probed, and a borderline fit can differ between
    # loads. These step-downs have no limit: each goes strictly lower, and a
    # spill says nothing bad about the lower points. MTP models get the same
    # check from the pick decode sample below.
    if [ "$MODE" = "GPU" ] && [ "$SIMPLE_NONMTP" -eq 1 ]; then
      local PICK_RES
      PICK_RES=$(residency_probe)
      if [ "$PICK_RES" = "STALL" ]; then log "  STALL during pick residency — aborting"; exit 1; fi
      if [ "$PICK_RES" != "GPU" ]; then
        log "  pick=$PICK is $PICK_RES-resident (-fit moved layers off the GPU) — stepping down"
        local NEWPICK0
        NEWPICK0=$(discover_stepdown_candidate "$PICK")
        if [ -z "$NEWPICK0" ] || [ "$NEWPICK0" -eq 0 ]; then
          log "  No lower measured PASS point below $PICK — failing model"
          log "  Inspect logs; re-run to retry."
          exit 1
        fi
        log "  Stepping down: pick $PICK → $NEWPICK0"
        PICK=$NEWPICK0; PICK_PF=0
        continue
      fi
      log "  residency GPU at pick=$PICK"
    fi

    if [ "$BATCH_ONLY" -eq 1 ]; then
      log "  batch-only: skipping saturation, long-decode and pick decode sample"
      log "  WARNING: batch=$PICK is a prefill pick, not full-context validated"
      CONFIRM_STATUS=skipped
      break
    fi

    log ""; log "  === SATURATION at $PICK ==="
    local SC_RC=0
    saturation_test "$CTX" || SC_RC=$?
    if [ "$SC_RC" -eq 2 ]; then log "  STALL during saturation — aborting"; exit 1; fi
    if [ "$SC_RC" -ne 0 ]; then
      if [ "$SC_RC" -eq 3 ]; then
        log "  saturation FORMAT ERROR at pick=$PICK (HTTP 500 / peg-native format) — not a batch failure; stepping down"
      elif [ "$SC_RC" -eq 4 ]; then
        log "  saturation SIZING FAILURE at pick=$PICK (could not reach compaction); stepping down"
      else
        log "  saturation OOM at pick=$PICK; stepping down"
      fi
      # step down (below): largest measured point (refine then ladder rung)
      local NEWPICK
      NEWPICK=$(discover_stepdown_candidate "$PICK")
      if [ -z "$NEWPICK" ] || [ "$NEWPICK" -eq 0 ] || [ "$STEPS_DN" -ge 2 ]; then
        log "  No lower measured PASS point below $PICK (or step-down limit reached) — failing model"
        log "  Inspect logs; re-run to retry."
        exit 1
      fi
      STEPS_DN=$((STEPS_DN + 1))
      log "  Stepping down: pick $PICK → $NEWPICK"
      PICK=$NEWPICK; PICK_PF=0
      continue
    fi
    log "  saturation PASS at pick=$PICK"

    log ""; log "  === LONG-DECODE at $PICK ==="
    local LC_RC=0
    long_decode_check || LC_RC=$?
    if [ "$LC_RC" -eq 2 ]; then log "  STALL during long-decode — aborting"; exit 1; fi
    if [ "$LC_RC" -ne 0 ]; then
      log "  long-decode FAIL at pick=$PICK — stepping down"
      local NEWPICK2
      NEWPICK2=$(discover_stepdown_candidate "$PICK")
      if [ -z "$NEWPICK2" ] || [ "$NEWPICK2" -eq 0 ] || [ "$STEPS_DN" -ge 2 ]; then
        log "  No lower measured PASS point below $PICK (or step-down limit reached) — failing model"
        log "  Inspect logs; re-run to retry."
        exit 1
      fi
      STEPS_DN=$((STEPS_DN + 1))
      log "  Stepping down: pick $PICK → $NEWPICK2"
      PICK=$NEWPICK2; PICK_PF=0
      continue
    fi
    log "  long-decode PASS at pick=$PICK"

    # Decode-cliff check (GPU mode only). CPU placement → step down (definitive);
    # SHORT either side → keep; <0.70 → re-sample once then decide; <0.90 → WARN.
    # skipped for simple non-MTP models (decode is batch-independent;
    # the cliff check only guards MTP draft / KV spill, which these cannot have).
    local CONFIRM_OK=1
    if [ "$MODE" = "GPU" ] && [ "$SIMPLE_NONMTP" -eq 0 ]; then
      local DEC_PICK
      if ! DEC_PICK=$(decode_sample "pick-confirm"); then
        log "  STALL during pick decode sample — aborting"; exit 1
      fi
      local DP_SPEED DP_PLAC DP_TOK DP_OOM
      DP_SPEED=$(echo "$DEC_PICK" | cut -d'|' -f1)
      DP_PLAC=$(echo "$DEC_PICK" | cut -d'|' -f3)
      DP_TOK=$(echo "$DEC_PICK" | cut -d'|' -f7)
      DP_OOM=$(echo "$DEC_PICK" | cut -d'|' -f6)
      log "  DEC_PICK: ${DP_SPEED:-?} t/s | placement=$DP_PLAC | tokens=${DP_TOK:-0} | oom=$DP_OOM"
      if [ "$DP_OOM" = "1" ]; then
        log "  OOM in pick decode sample — stepping down"
        CONFIRM_OK=0
      elif [ "$DP_PLAC" = "CPU" ]; then
        log "  draft/KV spill at pick (CPU placement) — stepping down"
        CONFIRM_OK=0
      else
        local BASE_SPEED BASE_TOK
        BASE_SPEED=$(echo "$DEC_BASE" | cut -d'|' -f1)
        BASE_TOK=$(echo "$DEC_BASE" | cut -d'|' -f7)
        if [ -z "$BASE_SPEED" ] || [ -z "$DP_SPEED" ] \
           || python3 -c "exit(0 if int('${BASE_TOK:-0}') < $MIN_DECODE_TOKENS or int('${DP_TOK:-0}') < $MIN_DECODE_TOKENS else 1)" 2>/dev/null; then
          log "  cliff speed check skipped (SHORT sample); placement GPU at pick — keeping pick"
        elif python3 -c "exit(0 if float('$DP_SPEED') < float('$BASE_SPEED') * $DECODE_CLIFF else 1)" 2>/dev/null; then
          log "  decode at pick ${DP_SPEED} t/s < ${DECODE_CLIFF}× baseline ${BASE_SPEED} — re-sampling once"
          local DEC_PICK2
          if ! DEC_PICK2=$(decode_sample "pick-resample"); then
            log "  STALL during pick re-sample — aborting"; exit 1
          fi
          local DP2_SPEED
          DP2_SPEED=$(echo "$DEC_PICK2" | cut -d'|' -f1)
          local MEAN
          MEAN=$(python3 -c "print((float('$DP_SPEED') + float('$DP2_SPEED')) / 2)")
          if python3 -c "exit(0 if float('$MEAN') < float('$BASE_SPEED') * $DECODE_CLIFF else 1)" 2>/dev/null; then
            log "  re-sample mean ${MEAN} t/s still < ${DECODE_CLIFF}× baseline — stepping down"
            CONFIRM_OK=0
          else
            log "  WARN: first sample slow, re-sample recovered (mean ${MEAN} t/s) — keeping pick"
          fi
        elif python3 -c "exit(0 if float('$DP_SPEED') < float('$BASE_SPEED') * $DECODE_WARN else 1)" 2>/dev/null; then
          log "  WARN: decode ${DP_SPEED} t/s in ${DECODE_WARN}–${DECODE_CLIFF} noise band — keeping pick"
        fi
      fi
    fi

    if [ "$CONFIRM_OK" -eq 0 ]; then
      local NEWPICK3
      NEWPICK3=$(discover_stepdown_candidate "$PICK")
      if [ -z "$NEWPICK3" ] || [ "$NEWPICK3" -eq 0 ] || [ "$STEPS_DN" -ge 2 ]; then
        log "  No lower measured PASS point below $PICK (or step-down limit reached) — failing model"
        log "  Inspect logs; re-run to retry."
        exit 1
      fi
      STEPS_DN=$((STEPS_DN + 1))
      log "  Stepping down: pick $PICK → $NEWPICK3"
      PICK=$NEWPICK3; PICK_PF=0
      continue
    fi
    break   # pick confirmed
  done

  # ── Result block ──
  set_batch "$PICK"
  log ""; log "=== RESULT ==="
  log "  batch=$PICK ubatch=$PICK ctx=$CTX"
  log "  refine_mode=$REFINE_MODE"
  if python3 -c "exit(0 if float('$PREFILL_TOL') > 0 else 1)" 2>/dev/null; then
    log "  mode=$MODE_TXT  pick=$PICK (smallest within ${PREFILL_TOL} of best ${BEST_PREFILL} t/s)"
  else
    log "  mode=$MODE_TXT  pick=$PICK (best measured, ${PICK_PF} t/s)"
  fi
  if [ -n "$CEIL_FAIL_B" ]; then
    log "  ceiling(coarse)=${HIGHPASS} PASS / ${CEIL_FAIL_B} ${CEIL_FAIL_R}"
  else
    log "  ceiling(coarse) ≥ ${HIGHPASS} PASS (not probed higher)"
  fi
  if [ "$CONFIRM_STATUS" = "skipped" ]; then
    log "  confirm: SKIPPED (batch-only pick; not full-context validated)"
  else
    log "  confirm: saturation PASS, long-decode PASS"
  fi
  if [ "$MODE" = "GPU" ] && [ -n "$DEC_BASE" ]; then
    log "  decode $(echo "$DEC_PICK" | cut -d'|' -f1) t/s @pick vs $(echo "$DEC_BASE" | cut -d'|' -f1) t/s @256 (GPU)"
  fi
  if [ "$CONFIRM_STATUS" = "skipped" ]; then
    log ""; log "  Next: validate with bench.sh bisect $MODEL, then bench.sh bench $MODEL"
  else
    log ""; log "  Next: run bench.sh bench $MODEL"
  fi
  log "=== DONE ==="

  # Write the discover JSON for cmd_bench to merge. The refine
  # batch list is passed through an env var, NOT embedded as "${REFINE_B[@]}"
  # inside this double-quoted python -c string — once there are two or more
  # points, [@] expands to separate shell words, splitting the program across
  # several python3 -c arguments so Python sees a truncated first chunk and the
  # writer silently fails (which the old "2>/dev/null || true" hid). A stale or
  # missing discover block must never be merged into a bench record, so this
  # writer FAILS the bisect (exit 1) if the JSON is not written.
  local DISC_JSON="/tmp/discover_${MODEL}.json"
  export DISC_REFINE="${REFINE_B[*]:-}"
  if ! python3 -c "
import json, datetime, os
model='$MODEL'
refine_batches=set(int(x) for x in os.environ.get('DISC_REFINE','').split() if x)
points=[l.split() for l in open('$POINTS') if l.strip()]
ladder=[]
for t in points:
    b=int(t[0]); st=t[1]; pf=(float(t[2]) if len(t)>2 and t[2] not in ('OOM','SPILL','PASS') else None)
    if st=='PASS' and b in refine_batches:
        st='REFINE'
    ladder.append({'batch':b,'status':st,'prefill':pf})
discover={
  'mode':'$MODE_TXT',
  'refine_mode':'$REFINE_MODE',
  'confirm':'$CONFIRM_STATUS',
  'ladder':ladder,
  'best_prefill':float('$BEST_PREFILL'),
  'pick':int('$PICK'),
  'pick_rule':f'best measured PASS point (incl. ${PREFILL_NOISE}-aware refinement); TOL=${PREFILL_TOL}; clamped to the decode ceiling in CPU and GPU mode (decode_clamp)',
  'refine_points':sorted(refine_batches),
  'ceiling_coarse':('${HIGHPASS}' + (' PASS / ${CEIL_FAIL_B} ${CEIL_FAIL_R}' if '${CEIL_FAIL_B}' else ' PASS (not probed higher)')),
  'ladder_break':'${CEIL_BREAK:-0}',
  'decode_clamp':(json.load(open('/tmp/discover_clamp_${MODEL}.json')) if os.path.exists('/tmp/discover_clamp_${MODEL}.json') else None),
  'written_at':datetime.datetime.now().isoformat(),
}
with open('$DISC_JSON','w') as f:
    json.dump(discover,f,indent=2)
"; then
    log "  ERROR: failed to write discover JSON $DISC_JSON"
    exit 1
  fi
  exit 0
}

# ── SUBCOMMAND: bench (full benchmark record) ───────────────
cmd_bench() {
  local JSON_FILE="${MODELS_DIR}/${MODEL}.json"

  # ── Environment fingerprint (host-level, captured once) ─────
  local ENV_JSON
  ENV_JSON=$(python3 - << PYEOF
import json, subprocess, platform

env = {}

# GPU
try:
    out = subprocess.run(
        ["nvidia-smi", "--query-gpu=name,driver_version,memory.total,power.limit,clocks.max.sm,clocks.max.mem,compute_cap,count",
         "--format=csv,noheader,nounits"],
        capture_output=True, text=True, timeout=15).stdout.strip()
    parts = [p.strip() for p in out.split(",")] if out else []
    env["gpu"] = {
        "name": parts[0] if len(parts) > 0 else None,
        "driver_version": parts[1] if len(parts) > 1 else None,
        "memory_total_mib": int(float(parts[2])) if len(parts) > 2 and parts[2] else None,
        "power_limit_w": float(parts[3]) if len(parts) > 3 and parts[3] else None,
        "clocks_max_sm_mhz": int(float(parts[4])) if len(parts) > 4 and parts[4] else None,
        "clocks_max_mem_mhz": int(float(parts[5])) if len(parts) > 5 and parts[5] else None,
        "compute_cap": parts[6] if len(parts) > 6 else None,
        "count": int(parts[7]) if len(parts) > 7 and parts[7] else None,
    }
except Exception:
    env["gpu"] = None

# CPU
cpu = {}
try:
    out = subprocess.run(["lscpu"], capture_output=True, text=True, timeout=15).stdout
    def g(key):
        for line in out.splitlines():
            if line.startswith(key):
                return line.split(":", 1)[1].strip()
        return None
    cpu = {
        "model": g("Model name"),
        "sockets": int(g("Socket(s)")) if g("Socket(s)") else None,
        "cores": int(g("Core(s) per socket")) if g("Core(s) per socket") else None,
        "threads": int(g("CPU(s)")) if g("CPU(s)") else None,
        "max_mhz": g("CPU max MHz"),
        "min_mhz": g("CPU min MHz"),
    }
except Exception:
    cpu = {}
env["cpu"] = cpu

# RAM total (MiB)
try:
    out = subprocess.run(["free", "-m"], capture_output=True, text=True, timeout=10).stdout
    env["ram_total_mib"] = int(out.splitlines()[1].split()[1])
except Exception:
    env["ram_total_mib"] = None

# Kernel + hostname
try:
    env["kernel"] = platform.release()
    env["hostname"] = platform.node()
    env["arch"] = platform.machine()
except Exception:
    pass

print(json.dumps(env))
PYEOF
)

  # llama.cpp build info of THIS backend's binary. Not GET :8080/props — that
  # reaches llama-cpp's router whichever backend is being benched.
  local BUILD_INFO
  BUILD_INFO=$(docker exec "$DOCKER_LOG" llama-server --version 2>&1 \
    | sed -n 's/^version: //p' | head -1 || echo "")
  BUILD_INFO="$BACKEND ${BUILD_INFO}"

  # Read ctx-size (scoped to the model's own section)
  local CTX=$(read_ctx)
  SERVED_GRACE=$(served_grace "$CTX")
  [ -z "$CTX" ] && { log "ERROR: ctx-size not found"; exit 1; }

  # Prompt size: 75% of ctx (CTX now guaranteed set)
  local PROMPT_TOKENS=$((CTX * 3 / 4))

  # Read batch-size (scoped to the model's own section)
  local BATCH=$(read_batch)
  [ -z "$BATCH" ] && { log "ERROR: batch-size not found — run 'bench.sh bisect $MODEL' first"; exit 1; }

  # Read full config: model section + [*] defaults
  local META
  META=$(python3 -c "
import re, json
with open('$INI') as f: content = f.read()
def get_section(name):
    m = re.search(r'\['+re.escape(name)+r'\](.*?)(?=\n\[|\Z)', content, re.DOTALL)
    return m.group(1) if m else ''
def kv(sec, key, default=None):
    m = re.search(r'^\s*'+re.escape(key)+r'\s*=\s*(\S+)', sec, re.MULTILINE)
    return m.group(1) if m else default

sec = get_section('$MODEL')
star = get_section('*')
spec_type = kv(sec, 'spec-type')
n_max = kv(sec, 'spec-draft-n-max')
p_min = kv(sec, 'spec-draft-p-min')
hf = kv(sec, 'hf')
_dk = re.search(r'draft-([a-z0-9]+)', spec_type or '')
_drafter = 'in-model' if spec_type and 'draft-mtp' in spec_type else (_dk.group(1) if _dk else 'none')
print(json.dumps({
    'config': {
        'temp': kv(sec, 'temp', kv(star, 'temp')),
        'top_k': kv(sec, 'top-k', kv(star, 'top-k')),
        'top_p': kv(sec, 'top-p', kv(star, 'top-p')),
        'min_p': kv(sec, 'min-p', kv(star, 'min-p')),
        'repeat_penalty': kv(sec, 'repeat-penalty', kv(star, 'repeat-penalty')),
        'threads': kv(sec, 'threads', kv(star, 'threads')),
        'threads_batch': kv(sec, 'threads-batch', kv(star, 'threads-batch')),
        'cache_type_k': kv(sec, 'cache-type-k', kv(star, 'cache-type-k')),
        'cache_type_v': kv(sec, 'cache-type-v', kv(star, 'cache-type-v')),
        'ngl': kv(sec, 'ngl', kv(star, 'ngl')),
        'hf': hf,
        'quant': hf.split(':')[-1] if hf and ':' in hf else None,
        'reasoning': kv(sec, 'reasoning', 'off'),
        'ctx': '$CTX',
        'batch': '$BATCH',
    },
    'mtp': {
        'is_mtp': bool(spec_type) and 'draft-mtp' in spec_type,
        'n_max': int(n_max) if n_max and n_max.isdigit() else None,
        'p_min': float(p_min) if p_min else None,
        'drafter': _drafter,
    },
}))
")

  # Model file size (resolve hf repo → hub cache gguf blob)
  local MODEL_FILE_SIZE
  MODEL_FILE_SIZE=$(python3 -c "
import os, glob
import re
with open('$INI') as f: c = f.read()
m = re.search(r'\['+re.escape('$MODEL')+r'\].*?hf\s*=\s*(\S+)', c, re.DOTALL)
if not m:
    print(''); exit()
spec = m.group(1)
repo = spec.split(':')[0]
quant = spec.split(':',1)[1].lower() if ':' in spec else ''
hub = os.path.join('$ROOT', '.local', 'llama-cpp_data', 'hub', 'models--' + repo.replace('/', '--'))
snaps = sorted(glob.glob(os.path.join(hub, 'snapshots', '*')))
def real(p):
    return os.path.getsize(p) if os.path.exists(p) else 0
paths = []
for snap in snaps[-1:]:
    for gguf in glob.glob(os.path.join(snap, '*.gguf')) + glob.glob(os.path.join(snap, '*', '*.gguf')):
        base = os.path.basename(gguf)
        if 'mmproj' in base or base.startswith('mtp-'):
            continue
        rel = os.path.relpath(gguf, snap)
        # a quant folder (Unsloth) holds one quant's shards: keep only the named one
        if os.sep in rel and quant and rel.split(os.sep)[0].lower() != quant:
            continue
        paths.append(gguf)
if not paths:
    print(''); exit()
# sharded model: every -0000N-of-0000M file counts
shards = [q for q in paths if re.search(r'-\d{5}-of-\d{5}\.gguf$', q)]
use = shards if shards else paths[:1]
size = sum(real(q) for q in use)
print(f'{size/1024/1024/1024:.2f}')
" 2>/dev/null || echo "")

  log "Model: $MODEL | ctx: $CTX | batch: $BATCH | prompt: ${PROMPT_TOKENS} tokens"

  # ── Prefill + decode bench ──
  log ""
  log "=== PREFILL + DECODE BENCH ==="
  restart

  # Measure chars/token ratio (also warms the model so polling captures clean prefill+decode)
  log "  Measuring tokenizer ratio..."
  python3 -c "
import json
payload = {'model':'$MODEL','messages':[{'role':'user','content':('The history of computing is long and complex. '*1000)[:2000]}],'max_tokens':1}
with open('/tmp/ratio_payload.json','w') as f: json.dump(payload, f)
"
  fire_request /tmp/ratio_payload.json /tmp/ratio_response.json "bench-ratio"
  local RC=$?
  if [ "$RC" -eq 2 ]; then
    log "  STALL on ratio probe — aborting bench"
    return 1
  fi
  wait "$FIRE_PID" 2>/dev/null || true
  local MEASURED_TOK
  MEASURED_TOK=$(python3 -c "
import json
try:
    d = json.load(open('/tmp/ratio_response.json'))
    print(d.get('usage',{}).get('prompt_tokens',0))
except: print(0)
" 2>/dev/null || echo 0)
  local CHARS_PER_TOK_RATIO PROMPT_CHARS
  if [ "$MEASURED_TOK" -gt 0 ] 2>/dev/null; then
    CHARS_PER_TOK_RATIO=$(python3 -c "print('%.1f' % (2000 / $MEASURED_TOK))" 2>/dev/null || echo 0)
    log "  Measured: 2000 chars = $MEASURED_TOK tokens → ${CHARS_PER_TOK_RATIO} chars/tok"
    PROMPT_CHARS=$(python3 -c "print(int($PROMPT_TOKENS * $CHARS_PER_TOK_RATIO))" 2>/dev/null || echo $((PROMPT_TOKENS * 4)))
  else
    log "  Measure probe failed — fallback to $((PROMPT_TOKENS * 4)) chars"
    PROMPT_CHARS=$((PROMPT_TOKENS * 4))
  fi

  # ── Phase A: PREFILL (75%-ctx prompt, max_tokens=1) ─────────
  # Phase B decode uses the natural-stop DECODE_PROMPT (see below); max_tokens is
  # only a safety cap so the decode window fits even on small-ctx models. Match
  # decode_sample's formula max(256, min(4000, ctx-256)).
  local DECODE_MAX_TOKENS
  DECODE_MAX_TOKENS=$(python3 -c "print(max(256, min(4000, $CTX - 256)))")

  python3 -c "
import json
filler = 'The history of computing is long and complex. '
target_chars = $PROMPT_CHARS
prompt = ''
while len(prompt) < target_chars: prompt += filler
prompt = prompt[:target_chars]
payload = {'model':'$MODEL','messages':[{'role':'user','content':prompt}],'max_tokens':1,'ignore_eos':True}
with open('/tmp/bench_prefill_payload.json','w') as f: json.dump(payload, f)
print(f'  Prefill payload: {len(prompt)} chars, ~{$PROMPT_TOKENS} tokens (max_tokens=1)')
"

  # Prefill-aware timeout: covers prefilling PROMPT_TOKENS tokens at ~60 t/s worst-case
  # with 4x margin; matches the SAT_TIMEOUT pattern used in saturation_test.
  local BENCH_PREFILL_TIMEOUT=$(python3 -c "print(max(1200, min(14400, int($PROMPT_TOKENS / 60 * 4))))")
  log "  Phase A: prefill request ($PROMPT_TOKENS tokens, timeout ${BENCH_PREFILL_TIMEOUT}s)..."
  fire_request /tmp/bench_prefill_payload.json /tmp/bench_prefill.json "bench-prefill" "$BENCH_PREFILL_TIMEOUT"
  local RC=$?
  if [ "$RC" -eq 2 ]; then log "  STALL on prefill — aborting bench"; return 1; fi
  wait "$FIRE_PID" 2>/dev/null || true

  # ── Phase B: DECODE (natural-stop prompt, placement polling) ───────
  # The bench decode must NOT force tokens (ignore_eos
  # would loop-inflate decode t/s and draft acceptance). Use DECODE_PROMPT
  # (natural stop) so the recorded decode_t_s is the real figure. cmd_bench's own
  # placement / hardware polling below is unchanged.
  export DECODE_PROMPT_VAL="$DECODE_PROMPT"
  python3 -c "
import json, os
payload = {'model':'$MODEL','messages':[{'role':'user','content':os.environ['DECODE_PROMPT_VAL']}],'max_tokens':$DECODE_MAX_TOKENS}
with open('/tmp/bench_payload.json','w') as f: json.dump(payload, f)
print(f'  Decode payload: DECODE_PROMPT (natural stop, max_tokens=$DECODE_MAX_TOKENS)')
"

  # Mark log position for MTP + OOM capture of the decode request
  LOG_MARK=$(docker logs $DOCKER_LOG 2>&1 | wc -l)
  local REQUEST_START=$(date +%s)

  log "  Phase B: firing decode request..."
  fire_request /tmp/bench_payload.json /tmp/bench_output.json "bench-decode" "$(adaptive_timeout 4000)"
  local RC=$?
  if [ "$RC" -eq 2 ]; then log "  STALL on decode — aborting bench"; return 1; fi
  local PID=$FIRE_PID

  # Poll CPU/GPU until the request completes (min 3 samples, capped at 160s)
  log "  Polling CPU/GPU until request completes (max $((POLL_MAX_SAMPLES * 2))s)..."
  local CPU_SAMPLES=() GPU_SAMPLES=() MEM_SAMPLES=() TEMP_SAMPLES=()
  local POWER_SAMPLES=() VRAM_SAMPLES=() CLOCK_SM_SAMPLES=() CLOCK_MEM_SAMPLES=()
  local POLL_T0=$(date +%s)
  local i
  for i in $(seq 1 $POLL_MAX_SAMPLES); do
    local TOP CPU GPUSTATS GPU MEM TEMP POWER VRAM CLOCK_SM CLOCK_MEM
    TOP=$(llama_top)
    CPU=$(echo "$TOP" | awk '{print $9}' 2>/dev/null || echo "0")
    GPUSTATS=$(nvidia-smi --query-gpu=utilization.gpu,utilization.memory,temperature.gpu,power.draw,memory.used,clocks.sm,clocks.mem --format=csv,noheader,nounits 2>/dev/null)
    GPU=$(echo "$GPUSTATS" | cut -d',' -f1 | tr -d ' ')
    MEM=$(echo "$GPUSTATS" | cut -d',' -f2 | tr -d ' ')
    TEMP=$(echo "$GPUSTATS" | cut -d',' -f3 | tr -d ' ')
    POWER=$(echo "$GPUSTATS" | cut -d',' -f4 | tr -d ' ')
    VRAM=$(echo "$GPUSTATS" | cut -d',' -f5 | tr -d ' ')
    CLOCK_SM=$(echo "$GPUSTATS" | cut -d',' -f6 | tr -d ' ')
    CLOCK_MEM=$(echo "$GPUSTATS" | cut -d',' -f7 | tr -d ' ')
    log "  $(date +%H:%M:%S) CPU: ${CPU:-0}% | GPU: ${GPU:-0}% | mem: ${MEM:-?}% | ${TEMP:-?}C | ${POWER:-?}W | VRAM: ${VRAM:-0}MiB | sm:${CLOCK_SM:-?}MHz"
    [ -n "$CPU" ] && [ "$CPU" != "0.0" ] && CPU_SAMPLES+=("$CPU")
    [ -n "$GPU" ] && GPU_SAMPLES+=("$GPU")
    [ -n "$MEM" ] && MEM_SAMPLES+=("$MEM")
    [ -n "$TEMP" ] && TEMP_SAMPLES+=("$TEMP")
    [ -n "$POWER" ] && POWER_SAMPLES+=("$POWER")
    [ -n "$VRAM" ] && VRAM_SAMPLES+=("$VRAM")
    [ -n "$CLOCK_SM" ] && CLOCK_SM_SAMPLES+=("$CLOCK_SM")
    [ -n "$CLOCK_MEM" ] && CLOCK_MEM_SAMPLES+=("$CLOCK_MEM")
    sleep 2
    if [ "$i" -ge "$POLL_MIN_SAMPLES" ] && ! kill -0 $PID 2>/dev/null; then
      log "  Request complete after ~$(( $(date +%s) - POLL_T0 ))s — stopping poll"
      break
    fi
  done
  wait $PID 2>/dev/null || true
  local REQUEST_END=$(date +%s)
  local WALL_TIME_S=$((REQUEST_END - REQUEST_START))

  # Log-window capture for THIS request (MTP acceptance)
  local REQ_LOGS
  REQ_LOGS=$(docker logs $DOCKER_LOG 2>&1 | tail -n +$((LOG_MARK + 1)))
  # Load-confirmation lines appear when the model first loads (during the ratio warm-up,
  # BEFORE LOG_MARK). Capture them from the whole log since the container started.
  docker logs $DOCKER_LOG > /tmp/load_logs.txt 2>&1 || true

  # Compute averages (bc-based)
  local CPU_SUM=0 CPU_CNT=0 GPU_SUM=0 GPU_CNT=0 MEM_SUM=0 MEM_CNT=0
  local c g m
  for c in "${CPU_SAMPLES[@]}"; do CPU_SUM=$(echo "$CPU_SUM + $c" | bc); CPU_CNT=$((CPU_CNT+1)); done
  for g in "${GPU_SAMPLES[@]}"; do GPU_SUM=$(echo "$GPU_SUM + $g" | bc); GPU_CNT=$((GPU_CNT+1)); done
  for m in "${MEM_SAMPLES[@]}"; do MEM_SUM=$(echo "$MEM_SUM + $m" | bc); MEM_CNT=$((MEM_CNT+1)); done
  local AVG_CPU=$(echo "scale=1; $CPU_SUM / $CPU_CNT" | bc 2>/dev/null || echo "0")
  local AVG_GPU=$(echo "scale=1; $GPU_SUM / $GPU_CNT" | bc 2>/dev/null || echo "0")
  local AVG_MEM=$(echo "scale=1; $MEM_SUM / $MEM_CNT" | bc 2>/dev/null || echo "0")

  # Peaks (shell max)
  local PEAK_VRAM=0 PEAK_POWER=0 PEAK_TEMP=0 PEAK_CLOCK_SM=0 PEAK_CLOCK_MEM=0
  local v p t cc
  for v in "${VRAM_SAMPLES[@]}"; do [ "${v:-0}" -gt "$PEAK_VRAM" ] 2>/dev/null && PEAK_VRAM=$v; done
  for p in "${POWER_SAMPLES[@]}"; do
    [ -n "$p" ] && [ "$(echo "$p > $PEAK_POWER" | bc)" = "1" ] 2>/dev/null && PEAK_POWER=$p
  done
  for t in "${TEMP_SAMPLES[@]}"; do [ "${t:-0}" -gt "$PEAK_TEMP" ] 2>/dev/null && PEAK_TEMP=$t; done
  for c in "${CLOCK_SM_SAMPLES[@]}"; do [ "${c:-0}" -gt "$PEAK_CLOCK_SM" ] 2>/dev/null && PEAK_CLOCK_SM=$c; done
  for c in "${CLOCK_MEM_SAMPLES[@]}"; do [ "${c:-0}" -gt "$PEAK_CLOCK_MEM" ] 2>/dev/null && PEAK_CLOCK_MEM=$c; done

  # CPU stddev (placement confidence)
  local CPU_STDDEV=0
  if [ "$CPU_CNT" -gt 1 ]; then
    local CPU_VALS_STR
    CPU_VALS_STR=$(printf '%s\n' "${CPU_SAMPLES[@]}")
    CPU_STDDEV=$(printf '%s\n' "$CPU_VALS_STR" | python3 -c "
import sys, statistics
vals = [float(x) for x in sys.stdin.read().split()]
print(f'{statistics.stdev(vals):.1f}')
" 2>/dev/null || echo "0")
  fi

  # Final hardware snapshot
  local HW GPU_TEMP GPU_POWER VRAM RAM RSS
  HW=$(nvidia-smi --query-gpu=temperature.gpu,power.draw,memory.used --format=csv,noheader,nounits 2>/dev/null)
  GPU_TEMP=$(echo "$HW" | cut -d',' -f1 | tr -d ' ')
  GPU_POWER=$(echo "$HW" | cut -d',' -f2 | tr -d ' ')
  VRAM=$(echo "$HW" | cut -d',' -f3 | tr -d ' ')
  RAM=$(free -m | awk '/Mem:/ {print $3}')
  RSS=$(ps aux 2>/dev/null | grep llama-server | grep -v grep | grep -v models-preset | awk '{print int($6/1024)}' | head -1)

  # Classify placement (shared binary classifier)
  local PLACEMENT
  PLACEMENT=$(classify_placement "$AVG_CPU" "$AVG_GPU")

  # A GPU-mode bisect whose bench decodes CPU-resident: the pick did not hold at
  # the bench's long context. Flag it for the verdict (cmd_bench runs in a
  # subshell, hence the marker file) instead of only recording placement.
  rm -f "/tmp/bench_placement_warn_${MODEL}"
  if [ "$PLACEMENT" = "CPU" ] && [ -f "/tmp/discover_${MODEL}.json" ]; then
    local DISC_MODE
    DISC_MODE=$(python3 -c "import json;print(json.load(open('/tmp/discover_${MODEL}.json')).get('mode',''))" 2>/dev/null || echo "")
    if [ "$DISC_MODE" = "GPU" ]; then
      log "  WARN: bisect mode was GPU but the bench decoded CPU-resident (cpu ${AVG_CPU}%, gpu ${AVG_GPU}%)"
      touch "/tmp/bench_placement_warn_${MODEL}"
    fi
  fi

  # Extract speed + request signals (prefill from phase A, decode from phase B)
  local SPEED
  SPEED=$(python3 -c "
import json

def load(path):
    try:
        d = json.load(open(path))
        if 'choices' in d: return d
    except Exception: pass
    return None

pd = load('/tmp/bench_prefill.json')   # Phase A prefill
dd = load('/tmp/bench_output.json')    # Phase B decode
out = {'speed': {}, 'request': {}}

if pd:
    t = pd.get('timings', {}); u = pd.get('usage', {})
    out['speed'].update({
        'prefill_t_s': round(t.get('prompt_per_second', 0), 2),
        'prefill_ms': round(t.get('prompt_ms', 0), 2),
        'prefill_ms_per_tok': round(t.get('prompt_per_token_ms', 0), 4),
    })
    out['request']['prefill_prompt_tokens'] = u.get('prompt_tokens', 0)

if dd:
    t = dd.get('timings', {}); u = dd.get('usage', {})
    out['speed'].update({
        'decode_t_s': round(t.get('predicted_per_second', 0), 2),
        'decode_ms': round(t.get('predicted_ms', 0), 2),
        'decode_ms_per_tok': round(t.get('predicted_per_token_ms', 0), 4),
    })
    out['request'].update({
        'decode_prompt_tokens': u.get('prompt_tokens', 0),
        'max_tokens': $DECODE_MAX_TOKENS,
        'completion_tokens': u.get('completion_tokens', 0),
        'total_tokens': u.get('total_tokens', 0),
        'cached_tokens': (u.get('prompt_tokens_details') or {}).get('cached_tokens', 0),
        'cache_n': t.get('cache_n', 0),
        'predicted_n': t.get('predicted_n', 0),
        'finish_reason': dd['choices'][0].get('finish_reason'),
        'truncated': bool(dd['choices'][0].get('finish_reason') == 'length'),
    })
    # 8-gram degeneracy on the natural-stop output, heading lines stripped.
    try:
        _text = dd['choices'][0]['message']['content']
        _lines = [ln for ln in _text.split('\n') if not ln.lstrip().startswith('#')]
        _w = (' '.join(_lines)).split()
        if len(_w) >= 8:
            from collections import Counter
            _ng = [' '.join(_w[i:i+8]) for i in range(len(_w)-7)]
            _c = Counter(_ng)
            out['request']['degeneracy'] = round(sum(v for v in _c.values() if v > 1) / len(_ng), 4)
        else:
            out['request']['degeneracy'] = 0
    except Exception:
        out['request']['degeneracy'] = None

print(json.dumps(out))
")

  # MTP runtime capture (only if model is MTP)
  local MTP
  MTP=$(python3 -c "
import json, re
meta = json.loads('''$META''')
if not meta['mtp'].get('drafter') or meta['mtp']['drafter'] == 'none':
    print(json.dumps({
        'acceptance': None, 'draft_accepted': None, 'draft_generated': None,
        'draft_mean_len': None, 'n_max_loaded': None, 'p_min_loaded': None,
    }))
    exit()
logs = '''$REQ_LOGS'''
# acceptance from the bench request's decode
acc = re.search(r'draft acceptance = ([0-9.]+)\s*\(\s*(\d+)\s+accepted\s*/\s*(\d+)\s+generated\), mean len =\s*([0-9.]+)', logs)
# confirmed params from load log — scoped to THIS model's load block via its --alias
load_logs = open('/tmp/load_logs.txt').read()
def load_val(flag):
    # find the LAST --alias <MODEL> load block (the bench's own fresh load), then
    # look backward for the flag/value pair. Using the last block avoids grabbing a
    # stale earlier load (e.g. from the bisect/mtp phase at a different n_max) that
    # a 2000-char backscan from the FIRST match would hit.
    matches = list(re.finditer(r'--alias\s*\n[^\n]*' + re.escape('$MODEL'), load_logs))
    if not matches:
        return None
    m = matches[-1]
    block = load_logs[max(0, m.start() - 2000):m.start()]
    m2 = re.search(re.escape(flag) + r'\s*\n[^\n]*load:\s*(\S+)', block)
    return m2.group(1) if m2 else None
def _num(x):
    # load_val returns the raw string; coerce to int/float so n_max_loaded and
    # p_min_loaded match the numeric configured_n_max/p_min types.
    if x is None: return None
    try: return int(x)
    except ValueError: pass
    try: return float(x)
    except ValueError: return x
print(json.dumps({
    'acceptance': float(acc.group(1)) if acc else None,
    'draft_accepted': int(acc.group(2)) if acc else None,
    'draft_generated': int(acc.group(3)) if acc else None,
    'draft_mean_len': float(acc.group(4)) if acc else None,
    'n_max_loaded': _num(load_val(r'--spec-draft-n-max')),
    'p_min_loaded': _num(load_val(r'--draft-p-min')),
}))
")

  log ""
  log "=== RESULTS ==="
  # Write the speed/request summary to BOTH the log file and stdout
  # (previously it went to stdout only, so a run's published figures were absent
  # from the log). Single python appends to $LOG_FILE and echoes to stdout.
  python3 -c "
import json
d=json.loads('''$SPEED''')
out=''
for k,v in d.items(): out += f'  {k}: {v}\n'
open('$LOG_FILE','a').write(out)
print(out, end='')
"
  log "  placement: $PLACEMENT (avg_cpu: ${AVG_CPU}%, avg_gpu: ${AVG_GPU}%)"

  local SAMPLE_COUNT=${#CPU_SAMPLES[@]}

  # Write JSON
  python3 - << PYEOF
import json, datetime, os, sys
speed = json.loads('''$SPEED''')
meta = json.loads('''$META''')
mtp = json.loads('''$MTP''')
env = json.loads('''$ENV_JSON''')

# Merge the MTP tuning status file (/tmp/mtp_status_<model>.json) if present
# (ok / failed / stall / not_mtp). tuning_status defaults to not_run when absent
# (mtp tuning never ran for this bench, e.g. a direct 'bench.sh bench' run).
status = {}
_status_path = '/tmp/mtp_status_${MODEL}.json'
if os.path.exists(_status_path):
    try:
        with open(_status_path) as _sf: status = json.load(_sf)
    except Exception:
        status = {}
_mtp_tuning = {
    'tuning_status': status.get('status') if status else 'not_run',
    'tuning_reason': status.get('reason') if status else None,
    'tuned_n_max': status.get('tuned_n_max') if status else None,
    'tuned_p_min': status.get('tuned_p_min') if status else None,
    'placement_baseline': status.get('placement_baseline') if status else None,
    'tuning_samples': status.get('samples') if status and status.get('samples') is not None else [],
    'tuning_written_at': status.get('written_at') if status else None,
    # MTP A/B: decode with the tuned MTP config vs
    # MTP off on this same entry; decision off means spec-* were removed.
    'ab': status.get('ab') if status else None,
}

# Stale-status guard: if the status file says "ok"
# but the tuned values do not match what the ini/config says (configured_n_max /
# p_min) OR what the server actually loaded for this bench (mtp.n_max_loaded /
# p_min_loaded), the tune is not in effect for this record. Relabel it "stale"
# but keep the tuned values for reference, and surface it via stderr and the log.
# An A/B decision of off removes spec-* from the ini on purpose: the tuned values
# no longer matching the (absent) configured ones is the expected outcome there.
if _mtp_tuning['tuning_status'] == 'ok' and (_mtp_tuning.get('ab') or {}).get('decision') != 'off':
    _cn = meta['mtp'].get('n_max'); _cp = meta['mtp'].get('p_min')
    _tn = _mtp_tuning['tuned_n_max']; _tp = _mtp_tuning['tuned_p_min']
    _ln = mtp.get('n_max_loaded'); _lp = mtp.get('p_min_loaded')
    _why = None
    if (_tn is not None and _tn != _cn) or (_tp is not None and _tp != _cp):
        _why = 'configured differs: tuned n_max/p_min (%s/%s) != configured (%s/%s)' % (_tn, _tp, _cn, _cp)
    elif (_ln is not None and _tn is not None and _ln != _tn) or (_lp is not None and _tp is not None and _lp != _tp):
        _why = 'loaded differs: tuned n_max/p_min (%s/%s) != loaded (%s/%s)' % (_tn, _tp, _ln, _lp)
    if _why:
        _mtp_tuning['tuning_status'] = 'stale'
        _mtp_tuning['tuning_reason'] = _why
        _warn = '[bench] WARNING: mtp tuning_status stale (%s)\n' % _why
        sys.stderr.write(_warn)
        try:
            open('$LOG_FILE', 'a').write(_warn)
        except Exception:
            pass

# Merge the discover-ladder result (/tmp/discover_<model>.json) if present.
# cmd_bisect_discover writes it; a thorough or bench-only run has none → discover={}.
discover = {}
_disc_path = '/tmp/discover_${MODEL}.json'
if os.path.exists(_disc_path):
    try:
        with open(_disc_path) as _df: discover = json.load(_df)
    except Exception:
        discover = {}
# No ladder this run (mtpab, bench-only): keep the previous record's ladder when
# its pick is still the batch, so a re-bench does not erase how it was chosen.
if not discover and os.path.exists('$JSON_FILE'):
    try:
        with open('$JSON_FILE') as _pf: _prev = (json.load(_pf).get('discover') or {})
        if _prev.get('pick') == $BATCH:
            discover = _prev
    except Exception:
        pass

data = {
    'model': '$MODEL',
    'ctx': $CTX,
    'batch': $BATCH,
    'ubatch': $BATCH,
    'placement': '$PLACEMENT',
    'bench_date': datetime.datetime.now().isoformat(),
    'bench_method': 'bench_model.sh v2',
    'backend': '${BACKEND}',
    'config': meta['config'],
    'bench': {
        'max_tokens': $DECODE_MAX_TOKENS,
        'prefill_prompt_tokens': $PROMPT_TOKENS,
        'decode_prompt_tokens': speed.get('request', {}).get('decode_prompt_tokens', 0),
        'model_file_size_gb': ${MODEL_FILE_SIZE:-None},
        'build_info': '${BUILD_INFO}',
        'wall_time_s': $WALL_TIME_S,
    },
    'speed': speed.get('speed', {}),
    'request': speed.get('request', {}),
    'mtp': {
        **mtp,
        **_mtp_tuning,
        'configured_n_max': meta['mtp']['n_max'],
        'configured_p_min': meta['mtp']['p_min'],
        'drafter': meta['mtp']['drafter'],
    },
    'discover': discover if discover else {},
    'hardware': {
        **env,
        'run': {
            'avg_cpu_pct': ${AVG_CPU:-0},
            'avg_gpu_util_pct': ${AVG_GPU:-0},
            'avg_gpu_mem_util_pct': ${AVG_MEM:-0},
            'cpu_stddev_pct': ${CPU_STDDEV:-0},
            'peak_vram_mib': ${PEAK_VRAM:-0},
            'peak_power_w': ${PEAK_POWER:-0},
            'peak_temp_c': ${PEAK_TEMP:-0},
            'peak_clocks_sm_mhz': ${PEAK_CLOCK_SM:-0},
            'peak_clocks_mem_mhz': ${PEAK_CLOCK_MEM:-0},
            'final_vram_mib': ${VRAM:-0},
            'final_temp_c': ${GPU_TEMP:-0},
            'final_power_w': ${GPU_POWER:-0},
            'ram_used_mib': ${RAM:-0},
            'rss_mib': ${RSS:-0},
            'sample_count': $SAMPLE_COUNT,
        },
    },
}

with open('$JSON_FILE', 'w') as f:
    json.dump(data, f, indent=2)
PYEOF

  # Verify the JSON was actually written and is newer than this run's start:
  # a failed/partial write must not reach '=== DONE ===' as a pass.
  if [ ! -f "$JSON_FILE" ] || [ ! -s "$JSON_FILE" ] \
     || [ "$(stat -c %Y "$JSON_FILE" 2>/dev/null || echo 0)" -lt "$REQUEST_START" ]; then
    log "  ERROR: JSON not written or stale at $JSON_FILE — failing bench"
    return 1
  fi
  log "  JSON written to $JSON_FILE"

  log "=== DONE: $MODEL ==="
}

# ── Reset one parent via the full 4-step flow (shared by both pre-passes) ──
# Runs each cmd in a subshell to contain its exit(); sets global RESET_DONE on bench success.
reset_parent_full() {
  local P=$1
  MODEL=$P
  log ""
  lshow "=============== RESET PARENT: $P ==============="

  # wait for weights to be cached before any timed work.
  ensure_model_cached "$MODEL" || {
    log "  $(date +%H:%M:%S) $P: download stall — skipping model"
    return 2
  }

  # step 1: mtpcheck (detect_mtp uses exit 1 → must be subshelled)
  log "  $(date +%H:%M:%S) starting mtpcheck for $P"
  local IS_MTP=0
  if ( cmd_mtpcheck ); then
    IS_MTP=1
    log "  $(date +%H:%M:%S) mtpcheck OK for $P (MTP-capable)"
    if ( mtp_early_ab ); then
      IS_MTP=0
      log "  $(date +%H:%M:%S) early MTP A/B: MTP off for $P — skipping MTP tuning"
    fi
  else
    # check if mtpcheck wrote a stall status.
    local MTP_SF; MTP_SF=$(mtp_status_file)   # MODEL=$P here
    if [ -f "$MTP_SF" ] && grep -q '"stall"' "$MTP_SF" 2>/dev/null; then
      log "  $(date +%H:%M:%S) mtpcheck STALL for $P — skipping model (weights never served)"
      return 2
    fi
    log "  $(date +%H:%M:%S) mtpcheck: NOT MTP for $P"
  fi

  # step 2: bisect (runs against true MTP state set by mtpcheck)
  log "  $(date +%H:%M:%S) starting bisect for $P"
  if ( cmd_bisect ); then
    log "  $(date +%H:%M:%S) bisect OK for $P"
  else
    log "  $(date +%H:%M:%S) bisect FAILED for $P — skipping mtp+bench"
    return 1
  fi

  # step 3: mtp tuning (only if MTP-capable and bisect succeeded)
  local MTP_OK=1
  if [ "$IS_MTP" -eq 1 ]; then
    log "  $(date +%H:%M:%S) starting mtp for $P"
    if ( cmd_mtp ); then
      log "  $(date +%H:%M:%S) mtp $(mtp_ab_verdict "$P") for $P"
      mtp_off_rebisect || true
    else
      MTP_OK=0
      log "  $(date +%H:%M:%S) mtp FAILED for $P"
    fi
  fi

  # step 4: bench. With --strict, a failed mtp tune skips bench;
  # the JSON would otherwise carry tuning_status:failed.
  if [ "$MTP_OK" -eq 0 ] && [ "$STRICT" -eq 1 ]; then
    log "  $(date +%H:%M:%S) bench: SKIPPED (mtp failed, --strict)"
    return 0
  fi
  log "  $(date +%H:%M:%S) starting bench for $P"
  if ( cmd_bench ); then
    log "  $(date +%H:%M:%S) bench OK for $P"
    RESET_DONE["$P"]=1
    moecache_after_bench "$P"
  else
    log "  $(date +%H:%M:%S) bench FAILED for $P"
  fi
}

# ── Full-suite orchestrator (mtpcheck → bisect → mtp → bench) ──
run_full_suite() {
  declare -A VERDICTS
  local i NAME s

  # ── Pre-pass: reset parents before siblings inherit ──
  if [ "$RESET_PARENT" -eq 1 ]; then
    log ""
    log "=== RESET-PARENT: benching parent models first ==="
    declare -A RESET_SEEN
    for i in $MODEL_IDXS; do
      NAME=$(model_name "$i")
      PARENT_NAME=$(family_of "$NAME")
      [ -z "$PARENT_NAME" ] && continue
      [ "${RESET_SEEN[$PARENT_NAME]:-0}" -eq 1 ] && continue
      RESET_SEEN["$PARENT_NAME"]=1
      reset_parent_full "$PARENT_NAME" || true
    done
  fi

  # ── Main per-model flow ──
  for i in $MODEL_IDXS; do
    NAME=$(model_name "$i")
    MODEL=$NAME
    lshow ""
    lshow "=============== MODEL: $NAME ==============="
    local IS_MTP=0 BISECT_FAILED=0 EARLY_OFF=0

    # ── Inheritance gate ──
    if maybe_inherit "$NAME"; then
      PARENT_NAME=$(family_of "$NAME")
      if [ "${RESET_DONE[$NAME]:-0}" -eq 1 ]; then
        lshow "  $NAME: already reset-benched in pre-pass"
        for s in mtpcheck bisect mtp bench; do
          VERDICTS["$NAME|$s"]="OK (reset)"
        done
      elif [ "$NAME" = "$PARENT_NAME" ]; then
        lshow "  $NAME: family head, already benched (skip)"
        for s in mtpcheck bisect mtp bench; do
          VERDICTS["$NAME|$s"]="SKIPPED (family head)"
        done
      elif [ "${INHERIT_PARENT_FAILED:-0}" -eq 1 ]; then
        lshow "  $NAME: skipped — parent $PARENT_NAME was not benched this run"
        for s in mtpcheck bisect mtp bench; do
          VERDICTS["$NAME|$s"]="SKIPPED (parent bench failed)"
        done
      else
        lshow "  $NAME: inheriting from $PARENT_NAME (JSON copied, no bench)"
        for s in mtpcheck bisect mtp bench; do
          VERDICTS["$NAME|$s"]="SKIPPED (inherited from $PARENT_NAME)"
        done
      fi
      continue
    fi

    # wait for weights to be cached before any timed work.
    ensure_model_cached "$NAME" || {
      lshow "  $(date +%H:%M:%S) $NAME: download stall — skipping model"
      for s in mtpcheck bisect mtp bench; do
        VERDICTS["$NAME|$s"]="SKIPPED (download stall)"
      done
      continue
    }

    # step 1: mtpcheck
    lshow "  $(date +%H:%M:%S) starting mtpcheck for $NAME"
    if ( cmd_mtpcheck ); then
      IS_MTP=1
      VERDICTS["$NAME|mtpcheck"]="OK"
      EARLY_OFF=0
      if ( mtp_early_ab ); then
        IS_MTP=0 EARLY_OFF=1
        lshow "  $(date +%H:%M:%S) early MTP A/B: MTP off for $NAME — skipping MTP tuning"
      fi
    else
      IS_MTP=0
      # detect_mtp writes a stall status file when it aborts
      # on STALL. Check it to report the true reason, and skip the model entirely
      # — a model whose weights will not load must not produce a record at all.
      local MTP_SF; MTP_SF=$(mtp_status_file)   # MODEL=$NAME here
      if [ -f "$MTP_SF" ] && grep -q '"stall"' "$MTP_SF" 2>/dev/null; then
        lshow "  $NAME: mtpcheck STALL — skipping model (weights never served)"
        for s in mtpcheck bisect mtp bench; do
          VERDICTS["$NAME|$s"]="SKIPPED (mtpcheck stall)"
        done
        continue
      fi
      VERDICTS["$NAME|mtpcheck"]="SKIPPED (not MTP)"
    fi
    lshow "  $(date +%H:%M:%S) finished mtpcheck for $NAME"

    # step 2: bisect (runs against the true MTP state set by mtpcheck)
    lshow "  $(date +%H:%M:%S) starting bisect for $NAME"
    if ( cmd_bisect ); then
      VERDICTS["$NAME|bisect"]="OK"
    else
      BISECT_FAILED=1
      VERDICTS["$NAME|bisect"]="FAIL"
      lshow "  bisect FAILED — will skip bench for this model (stale batch risk)"
    fi
    lshow "  $(date +%H:%M:%S) finished bisect for $NAME"

    # step 3: mtp tuning (only if MTP-capable and bisect succeeded)
    local MTP_FAILED=0
    if [ "$BISECT_FAILED" -eq 1 ]; then
      VERDICTS["$NAME|mtp"]="SKIPPED (bisect failed)"
    elif [ "${EARLY_OFF:-0}" -eq 1 ]; then
      VERDICTS["$NAME|mtp"]="OK (MTP off, early A/B)"
    elif [ "$IS_MTP" -eq 0 ]; then
      VERDICTS["$NAME|mtp"]="SKIPPED (not MTP)"
    else
      lshow "  $(date +%H:%M:%S) starting mtp for $NAME"
      if ( cmd_mtp ); then
        VERDICTS["$NAME|mtp"]="$(mtp_ab_verdict "$NAME")"
        if mtp_off_rebisect; then
          VERDICTS["$NAME|mtp"]="${VERDICTS["$NAME|mtp"]%)}, re-bisected)"
        fi
      else
        MTP_FAILED=1
        VERDICTS["$NAME|mtp"]="FAIL"
      fi
      lshow "  $(date +%H:%M:%S) finished mtp for $NAME"
    fi

    # step 4: bench. With --strict, a failed mtp tune skips bench;
    # otherwise bench still runs and its JSON records tuning_status:failed.
    if [ "$BISECT_FAILED" -eq 1 ]; then
      lshow "  bench: SKIPPED (bisect failed — models.ini batch unreliable)"
      VERDICTS["$NAME|bench"]="SKIPPED (bisect failed)"
    elif [ "$MTP_FAILED" -eq 1 ] && [ "$STRICT" -eq 1 ]; then
      lshow "  bench: SKIPPED (mtp failed, --strict)"
      VERDICTS["$NAME|bench"]="SKIPPED (mtp failed)"
    elif [ "$(read_batch)" = "" ]; then
      lshow "  bench: SKIPPED (no batch-size — run bisect first)"
      VERDICTS["$NAME|bench"]="SKIPPED"
    else
      lshow "  $(date +%H:%M:%S) starting bench for $NAME"
      if ( cmd_bench ); then
        VERDICTS["$NAME|bench"]="OK"
        if [ -f "/tmp/bench_placement_warn_${NAME}" ]; then
          VERDICTS["$NAME|bench"]="WARN (placement CPU at bench)"
          rm -f "/tmp/bench_placement_warn_${NAME}"
        fi
        # a head re-run here after a failed pre-pass is a valid fresh source
        # for its siblings, which are processed later in this same loop. Mark it
        # done so the reset-parent sibling guard (which requires RESET_DONE[$parent]) does
        # not wrongly skip them. Siblings always carry a higher index than their
        # head (family_of returns the first matching section), so this is always set
        # before any sibling reads it.
        [ "$NAME" = "$(family_of "$NAME")" ] && RESET_DONE["$NAME"]=1
      else
        VERDICTS["$NAME|bench"]="FAIL"
      fi
      lshow "  $(date +%H:%M:%S) finished bench for $NAME"
    fi

    # step 5: moe-cache (heads only, CPU-placed only; BENCH_MOECACHE=0 skips). A chosen
    # cache changes decode and prefill, so the bench is re-run and siblings get the setting.
    if [ "${VERDICTS["$NAME|bench"]:-}" = "OK" ] && [ "$BENCH_MOECACHE" -eq 1 ] \
       && [ "$NAME" = "$(family_of "$NAME")" ]; then
      local MC_BEFORE MC_FAM; MC_BEFORE=$(read_ini_val moe-cache-mib); MC_FAM=$(family_members "$NAME")
      lshow "  $(date +%H:%M:%S) starting moe-cache for $NAME"
      if ( cmd_moecache ); then
        if [ "$(read_ini_val moe-cache-mib)" != "$MC_BEFORE" ]; then
          moecache_sync_family "$NAME" "$MC_FAM"
          if ( cmd_bench ); then moecache_restore_block "$NAME"; VERDICTS["$NAME|bench"]="OK (moe-cache $(read_ini_val moe-cache-mib))"
          else VERDICTS["$NAME|bench"]="FAIL (re-bench after moe-cache)"; fi
        fi
      else
        lshow "  $NAME: moe-cache tuning FAILED (entry restored)"
      fi
      lshow "  $(date +%H:%M:%S) finished moe-cache for $NAME"
    fi
  done

  # ── Verdict summary ─────────────────────────────────────────
  lshow ""
  lshow "=== VERDICT SUMMARY ==="
  lshow "$(printf '%-45s %-8s %-8s %-8s %-8s' MODEL mtpcheck bisect mtp bench)"
  for i in $MODEL_IDXS; do
    NAME=$(model_name "$i")
    ROW=$(printf "%-45s" "$NAME")
    for s in mtpcheck bisect mtp bench; do
      ROW="$ROW  $(printf '%-8s' "${VERDICTS["$NAME|$s"]:-—}")"
    done
    lshow "$ROW"
  done
  lshow ""
  lshow "Full log: $LOG_FILE"
}

# ── MAIN ────────────────────────────────────────────────────
# ── Inheritance flags (global, apply to whole selection) ──
declare -A RESET_DONE
INHERIT_PARENT_FAILED=0     # set by maybe_inherit when a sibling was
                            # skipped because its parent was not benched this run
INHERIT_MODE=1
RESET_PARENT=0
MAIN_ARGS=()
BACKEND_ARG="${BENCH_BACKEND:-}"
for arg in "$@"; do
  case "$arg" in
    --backend=*)   BACKEND_ARG="${arg#--backend=}" ;;
    --no-inherit)  INHERIT_MODE=0 ;;
    --reset-parent) RESET_PARENT=1 ;;
    --thorough)    THOROUGH=1 ;;
    --strict)      STRICT=1 ;;
    --no-confirm|--batch-only) BATCH_ONLY=1 ;;
    --no-early-ab) EARLY_AB=0 ;;
    --refine=*)    REFINE_MODE="${arg#--refine=}" ;;
    *)             MAIN_ARGS+=("$arg") ;;
  esac
done
# Env fallbacks: BENCH_THOROUGH=1 (and BENCH_DISCOVER, deprecated, is the old
# discover selector and is now the default, so it is ignored); BENCH_REFINE sets
# the discover refinement depth unless --refine= was given.
if [ "${THOROUGH:-0}" -eq 0 ] && [ "${BENCH_THOROUGH:-0}" -eq 1 ]; then
  THOROUGH=1
fi
if [ "${REFINE_MODE:-64}" = "64" ] && [ -n "${BENCH_REFINE:-}" ]; then
  REFINE_MODE=$BENCH_REFINE
fi
case "$REFINE_MODE" in
  64|coarse|off) : ;;
  *) echo "ERROR: invalid --refine / BENCH_REFINE value '$REFINE_MODE' (expected 64|coarse|off)"; exit 1 ;;
esac
# Replace "$@" with filtered args for downstream parsing
set -- "${MAIN_ARGS[@]+"${MAIN_ARGS[@]}"}"

# ── Backend ──
# --backend / BENCH_BACKEND wins. Otherwise a subcommand takes the backend
# whose models.ini holds the models it names (all must share one backend), and
# the interactive menu asks.
if [ -n "$BACKEND_ARG" ]; then
  use_backend "$BACKEND_ARG"
elif [ "$#" -gt 1 ]; then
  DETECTED=""
  for m in "${@:2}"; do
    B=$(backend_of "$m")
    [ -z "$B" ] && continue
    if [ -n "$DETECTED" ] && [ "$B" != "$DETECTED" ]; then
      echo "ERROR: models span backends ($DETECTED and $B) — run one backend at a time"
      exit 1
    fi
    DETECTED=$B
  done
  use_backend "${DETECTED:-llama-cpp}"
elif [ "$#" -eq 0 ]; then
  echo ""
  echo "=== BACKEND ==="
  i=1; declare -a BACKEND_CHOICES=()
  for B in $BENCH_BACKENDS $STUB_BACKENDS; do
    case " $STUB_BACKENDS " in *" $B "*) NOTE=" (no benchmarks yet)" ;; *) NOTE="" ;; esac
    printf "  %d) %s%s\n" "$i" "$B" "$NOTE"
    BACKEND_CHOICES+=("$B"); i=$((i + 1))
  done
  read -r -p "Backend (default 1): " BACKEND_INPUT
  BACKEND_INPUT=${BACKEND_INPUT:-1}
  if [[ "$BACKEND_INPUT" =~ ^[0-9]+$ ]] && [ "$BACKEND_INPUT" -ge 1 ] \
     && [ "$BACKEND_INPUT" -le "${#BACKEND_CHOICES[@]}" ]; then
    use_backend "${BACKEND_CHOICES[$((BACKEND_INPUT - 1))]}"
  else
    use_backend "$BACKEND_INPUT"
  fi
fi
lshow "  Backend: $BACKEND ($INI)"
case " $NON_LLAMA_BACKENDS " in
  *" $BACKEND "*)
    case "${1:-}" in
      "") : ;;    # interactive: its own menu below
      fetch|bench|batch|all) [ "$#" -ge 2 ] || { echo "ERROR: name the model(s): tools/bench.sh ${1:-all} <names from $BACKEND/models.ini>"; exit 1; } ;;
      *)
        echo "ERROR: $BACKEND is not a llama.cpp router; bench.sh takes only these commands for it:"
        echo "       tools/bench.sh fetch <names>   download the weights"
        echo "       tools/bench.sh bench <names>   record the speeds as for a llama.cpp entry"
        echo "       tools/bench.sh all <names>     fetch, then find the best prompt-batch (also: batch)"
        echo "       (names are sections of $BACKEND/models.ini; method: docs/reference/polystrata.md)"
        exit 1 ;;
    esac ;;
esac

# ── One run at a time ──
# Two runs fight even on different routers: each restarts its router and edits
# its models.ini (fetch's temporary `offline = false`), and openresty unloads
# one run's model to load the other's on the one GPU. 2026-10-22: a background
# fetch and an interactive suite on the same router restarted it under
# each other and both downloads died. The lock is held on fd 9 until this
# process exits; the file records the holder for the refusal message.
BENCH_LOCK="/tmp/cortex-bench.lock"
exec 9>>"$BENCH_LOCK"
if ! flock -n 9; then
  echo "ERROR: another bench.sh run is using the GPU — $(cat "$BENCH_LOCK" 2>/dev/null)"
  echo "       wait for it to finish (or stop it) and run again"
  # The EXIT trap restarts the router when models.ini changed since this run
  # read it — here the other run changed it, and the restart would break it.
  rm -f "$INI_LOADED_MARK"
  exit 1
fi
echo "pid $$ ($BACKEND, started $(date '+%F %T')): $0 $*" > "$BENCH_LOCK"

load_models
N_MODELS=${#MODEL_NAMES[@]}
if [ "$N_MODELS" -eq 0 ]; then
  echo "ERROR: no models found in $INI"
  exit 1
fi

if [ "$#" -eq 0 ] && [[ " $NON_LLAMA_BACKENDS " == *" $BACKEND "* ]]; then
  # ── Interactive, not llama.cpp: pick models → what to run → confirm ──
  echo ""
  echo "=== MODELS ($N_MODELS) ==="
  for i in $(seq 0 $((N_MODELS - 1))); do
    NAME=$(model_name "$i")
    S=$([ -f "$MODELS_DIR/$NAME.json" ] && echo "S" || echo "-")
    D=$(awk -v s="[$NAME]" '$0 == s {p=1; next} /^\[/ {p=0} p && $1 == "drafter" {print $3}' "$INI")
    printf "  %3d) [%s] %-56s drafter: %s\n" "$i" "$S" "$NAME" "${D:-unset}"
  done
  echo ""
  echo "  S = stats JSON exists | - = not benched"
  echo "  Entries that differ only in sampling/reasoning are one family: the first is tuned, the rest copy it."
  echo ""
  read -r -p "Select models (numbers, ranges like 1,3,5-8, or 'all'): " MODEL_INPUT
  MODEL_IDXS=$(expand_selection "$MODEL_INPUT" "$N_MODELS")
  if [ -z "$MODEL_IDXS" ]; then
    echo "No models selected."; exit 1
  fi
  NAMES=()
  for i in $MODEL_IDXS; do NAMES+=("$(model_name "$i")"); done
  echo ""
  echo "Selected:"
  for i in $MODEL_IDXS; do echo "  $i) $(model_name "$i")"; done

  echo ""
  read -r -p "Run? [f]ull tune / [b]atch tune only / [s]peed record only / [d]ownload (default f): " RUN_INPUT
  case "${RUN_INPUT:-f}" in
    [fF]*) RUN=all;   PLAN="download → tune every knob (drafter, guessing, threads, prompt-batch); hours per family" ;;
    [bB]*) RUN=batch; PLAN="download → tune prompt-batch → check a full context" ;;
    [sS]*) RUN=bench; PLAN="download → record the speeds; changes no setting" ;;
    [dD]*) RUN=fetch; PLAN="download weights and drafter" ;;
    *)     echo "Unknown choice: $RUN_INPUT"; exit 1 ;;
  esac

  FLAGS=("--backend=$BACKEND")
  if [ "$RUN" != fetch ]; then
    read -r -p "Inherit values from family parent? [Y/n]: " INHERIT_INPUT
    case "${INHERIT_INPUT:-Y}" in
      [nN]|[nN][oO]) FLAGS+=("--no-inherit") ;;
    esac
  fi

  echo ""
  echo "=== PLAN ==="
  for m in "${NAMES[@]}"; do echo "  $m: $PLAN"; done
  echo ""
  confirm "Proceed with this plan?" || { echo "Aborted."; exit 1; }
  exec "$0" "${FLAGS[@]}" "$RUN" "${NAMES[@]}"
fi

if [ "$#" -eq 0 ]; then
  # ── Interactive: pick models → full suite → confirm ──
  echo ""
  echo "=== MODELS ($N_MODELS) ==="
  for i in $(seq 0 $((N_MODELS - 1))); do
    NAME=$(model_name "$i")
    B=$(model_batch "$i")
    M=$(model_mtp "$i")
    S=$([ -f "$MODELS_DIR/$NAME.json" ] && echo "S" || echo "-")
    BFLAG=$([ "$B" = "1" ] && echo "B" || echo "-")
    MFLAG=$([ "$M" = "1" ] && echo "M" || echo "-")
    printf "  %3d) [%s%s%s] %s\n" "$i" "$S" "$BFLAG" "$MFLAG" "$NAME"
  done
  echo ""
  echo "  S = stats JSON exists | - = not benched"
  echo "  B = batch-size set | - = needs bisect"
  echo "  M = drafter configured (MTP / DFlash) | - = none"
  echo ""
  read -r -p "Select models (numbers, ranges like 1,3,5-8, or 'all'): " MODEL_INPUT
  MODEL_IDXS=$(expand_selection "$MODEL_INPUT" "$N_MODELS")
  if [ -z "$MODEL_IDXS" ]; then
    echo "No models selected."; exit 1
  fi
  echo ""
  echo "Selected:"
  for i in $MODEL_IDXS; do echo "  $i) $(model_name "$i")"; done

  # ── Action: full suite, batch-only, or a quick check ──
  echo ""
  read -r -p "Run? [f]ull suite / [b]atch tune only / [r]esidency check / [c]tx max / MTP A/B [a] / [m]oe-cache / [v]ision / [d]ownload (default f): " RUN_INPUT
  case "${RUN_INPUT:-f}" in
    [dD]*)
      echo ""
      echo "=== DOWNLOAD PLAN ==="
      for i in $MODEL_IDXS; do echo "  $(model_name "$i"): load once online — downloads its weights, drafter and mmproj if missing or updated"; done
      echo ""
      confirm "Proceed with this plan?" || { echo "Aborted."; exit 1; }
      exec "$0" fetch $(for i in $MODEL_IDXS; do echo -n "$(model_name "$i") "; done)
      ;;
    [vV]*)
      echo ""
      echo "=== VISION PLAN ==="
      for i in $MODEL_IDXS; do echo "  $(model_name "$i"): repo ships an mmproj? → add [$(model_name "$i")-vision] → image test"; done
      echo ""
      confirm "Proceed with this plan?" || { echo "Aborted."; exit 1; }
      exec "$0" vision $(for i in $MODEL_IDXS; do echo -n "$(model_name "$i") "; done)
      ;;
    [mM]*)
      echo ""
      echo "=== MOE-CACHE PLAN ==="
      for i in $MODEL_IDXS; do echo "  $(model_name "$i"): moe-cache-mib sweep (CPU-placed heads only) → validate → re-bench → copy to family"; done
      echo ""
      confirm "Proceed with this plan?" || { echo "Aborted."; exit 1; }
      exec "$0" moecache $(for i in $MODEL_IDXS; do echo -n "$(model_name "$i") "; done)
      ;;
    [aA]*)
      echo ""
      echo "=== MTP A/B PLAN ==="
      for i in $MODEL_IDXS; do echo "  $(model_name "$i"): MTP on vs off (tuned values) → bench → re-inherit family"; done
      echo ""
      confirm "Proceed with this plan?" || { echo "Aborted."; exit 1; }
      exec "$0" mtpab $(for i in $MODEL_IDXS; do echo -n "$(model_name "$i") "; done)
      ;;
    [cC]*)
      echo ""
      echo "=== CTX-MAX PLAN ==="
      for i in $MODEL_IDXS; do echo "  $(model_name "$i"): copy entry, bisect ctx (1024 steps) up to the trained ctx while GPU-resident"; done
      echo ""
      confirm "Proceed with this plan?" || { echo "Aborted."; exit 1; }
      for i in $MODEL_IDXS; do
        MODEL=$(model_name "$i")
        lshow ""
        lshow "=== CTXMAX: $MODEL ==="
        ensure_model_cached "$MODEL" || { lshow "  $MODEL: STALL (download failed — skipping)"; continue; }
        ( cmd_ctxmax ) || lshow "  $MODEL: ctxmax did not complete (see log)"
      done
      exit 0
      ;;
    [rR]*)
      echo ""
      echo "=== RESIDENCY PLAN ==="
      for i in $MODEL_IDXS; do echo "  $(model_name "$i"): residency check (GPU/CPU)"; done
      echo ""
      confirm "Proceed with this plan?" || { echo "Aborted."; exit 1; }
      for i in $MODEL_IDXS; do
        MODEL=$(model_name "$i")
        lshow ""
        lshow "=== RESIDENCY: $MODEL ==="
        ensure_model_cached "$MODEL" || { lshow "  $MODEL: STALL (download failed — skipping)"; continue; }
        ( cmd_residency )
      done
      exit 0
      ;;
    [bB]*)
      echo ""
      echo "=== BATCH-ONLY PLAN ==="
      if [ "${THOROUGH:-0}" -eq 1 ]; then
        echo "ERROR: batch-only is discover-only; relaunch without --thorough (and unset BENCH_THOROUGH)"
        exit 1
      fi
      for i in $MODEL_IDXS; do echo "  $(model_name "$i"): discover ladder + refinement (refine=$REFINE_MODE); apply batch/ubatch; skip saturation/long-decode"; done
      echo ""
      confirm "Proceed with this plan?" || { echo "Aborted."; exit 1; }
      for i in $MODEL_IDXS; do
        MODEL=$(model_name "$i")
        lshow ""
        lshow "=== BATCH: $MODEL ==="
        ensure_model_cached "$MODEL" || { lshow "  $MODEL: STALL (download failed — skipping)"; continue; }
        ( BATCH_ONLY=1; cmd_bisect "$MODEL" ) || lshow "  $MODEL: batch tuning did not complete (see log)"
      done
      exit 0
      ;;
  esac

  # ── Interactive inheritance prompts ──
  echo ""
  read -r -p "Inherit values from family parent? [Y/n]: " INHERIT_INPUT
  case "${INHERIT_INPUT:-Y}" in
    [nN]|[nN][oO]) INHERIT_MODE=0; log "  Inherit mode: OFF (each model bench-marked independently)" ;;
    *)              INHERIT_MODE=1; log "  Inherit mode: ON (siblings inherit from parent's JSON)" ;;
  esac

  if [ "$INHERIT_MODE" -eq 1 ]; then
    read -r -p "Reset parent first? (re-bench parent to create fresh source) [y/N]: " RESET_INPUT
    case "${RESET_INPUT:-N}" in
      [yY]|[yY][eE][sS]) RESET_PARENT=1; log "  Reset parent: YES (parent will be re-benched first)" ;;
      *)                  RESET_PARENT=0 ;;
    esac
  fi

  # Search depth: discover (fast, default) vs thorough (exhaustive legacy search).
  read -r -p "Search depth? [D]iscover / [t]horough: " DEPTH_INPUT
  case "${DEPTH_INPUT:-D}" in
    [tT]|[tT][hH][oO][rR][oO][uU][gG][hH]) THOROUGH=1; log "  Search depth: THOROUGH (legacy exhaustive)" ;;
    *)                                      THOROUGH=0; log "  Search depth: discover (fast)" ;;
  esac

  # Discover refinement depth: [6]4 / [c]oarse / [o]ff.
  if [ "$THOROUGH" -eq 0 ]; then
    read -r -p "Discover refinement? [6]4-token / [c]oarse / [o]ff (default 64): " REFINE_INPUT
    case "${REFINE_INPUT:-64}" in
      [cC]|[cC][oO][aA][rR][sS][eE]) REFINE_MODE=coarse; log "  Discover refinement: coarse" ;;
      [oO]|[oO][fF][fF])              REFINE_MODE=off;    log "  Discover refinement: off (ladder only)" ;;
      *)                              REFINE_MODE=64;     log "  Discover refinement: 64-token" ;;
    esac
  fi

  lshow "=== MASTER PLAN ==="
  lshow "  models: $(for i in $MODEL_IDXS; do echo -n "$(model_name "$i") "; done)"
  lshow "  steps: mtpcheck bisect mtp bench (full suite)"
  if [ "$THOROUGH" -eq 1 ]; then lshow "  depth: thorough"; else lshow "  depth: discover, refine: $REFINE_MODE"; fi
  lshow "  log: $LOG_FILE"

  echo ""
  echo "=== PLAN ==="
  for i in $MODEL_IDXS; do
    echo "  $(model_name "$i"): mtpcheck → bisect → mtp → bench"
  done
  echo ""
  confirm "Proceed with this plan?" || { echo "Aborted."; exit 1; }
  run_full_suite
  exit 0
fi

# ── Subcommand dispatch ─────────────────────────────────────
CMD=$1; shift
if [ "$BATCH_ONLY" -eq 1 ] && [ "$CMD" != "bisect" ] && [ "$CMD" != "batch" ]; then
  echo "ERROR: --no-confirm/--batch-only applies only to bisect and batch"
  exit 1
fi
case " $NON_LLAMA_BACKENDS " in
  *" $BACKEND "*)
    case "$CMD" in
      batch|all|bench)
        FAILED=0
        for m in "$@"; do
          grep -qxF "[$m]" "$INI" || { echo "ERROR: [$m] is not in $INI"; FAILED=$((FAILED + 1)); continue; }
          lshow ""
          lshow "=== ${CMD^^}: $m ($BACKEND) ==="
          fetch_model "$m" || { FAILED=$((FAILED + 1)); continue; }
          BENCH_INI_MARK="$INI_LOADED_MARK" python3 "$ROOT/tools/strata_bench.py" $([ "$CMD" = all ] && echo --drafters) \
            $([ "$CMD" = bench ] && echo --standard) \
            $([ "$INHERIT_MODE" -eq 0 ] && echo --no-inherit) "$INI" "$ROOT/$BACKEND/models" "$m" \
            || FAILED=$((FAILED + 1))
        done
        [ "$FAILED" -eq 0 ] || exit 1
        exit 0 ;;
    esac ;;
esac
case "$CMD" in
  all)
    MODEL_IDXS=$(resolve_models "$@")
    [ -z "$MODEL_IDXS" ] && { echo "ERROR: no valid model names matched models.ini"; exit 1; }
    run_full_suite
    ;;
  mtpcheck)
    for m in "$@"; do
      MODEL=$m
      # wait for weights before mtpcheck.
      if ! ensure_model_cached "$m"; then
        echo "  $m: STALL (download failed — skipping)"; continue
      fi
      if ( cmd_mtpcheck ); then
        echo "  $m: drafter-capable (spec-type=$(read_ini_val spec-type) set)"
      else
        echo "  $m: NOT MTP (config restored)"
      fi
    done
    ;;
  mtpverify)
    for m in "$@"; do
      MODEL=$m
      ensure_model_cached "$m" || { echo "  $m: STALL (download failed — skipping)"; continue; }
      ( cmd_mtpverify ) || { echo "  $m: mtpverify FAILED"; continue; }
    done
    ;;
  bisect)
    MODEL=$1
    shift
    ensure_model_cached "$MODEL" || { echo "  $MODEL: STALL (download failed — skipping)"; exit 2; }
    # Subshell: its EXIT trap must not replace the main shell's sync_router_ini.
    ( cmd_bisect "$MODEL" "$@" ) || exit $?
    ;;
  batch)
    # Batch/ubatch tune only: discover ladder + refinement, then apply the pick
    # WITHOUT the confirm gates (saturation, long-decode, pick decode sample).
    if [ $# -eq 0 ]; then
      echo "Usage: bench.sh batch <models...>"
      exit 1
    fi
    BATCH_ONLY=1
    FAILED=0
    for m in "$@"; do
      MODEL=$m
      ensure_model_cached "$m" || { echo "  $m: STALL (download failed — skipping)"; FAILED=$((FAILED + 1)); continue; }
      # Subshell: its EXIT trap must not replace the main shell's sync_router_ini.
      ( cmd_bisect "$m" ) || { echo "  $m: batch tuning did not complete (see log)"; FAILED=$((FAILED + 1)); }
    done
    [ "$FAILED" -eq 0 ] || exit 1
    ;;
  residency)
    MODEL=${1:-}
    [ -z "$MODEL" ] && { echo "Usage: bench.sh residency <model>"; exit 1; }
    ensure_model_cached "$MODEL" || { echo "  $MODEL: STALL (download failed — skipping)"; exit 2; }
    ( cmd_residency ) || exit $?
    ;;
  ctxmax)
    for m in "$@"; do
      MODEL=$m
      ensure_model_cached "$m" || { echo "  $m: STALL (download failed — skipping)"; continue; }
      ( cmd_ctxmax ) || echo "  $m: ctxmax did not complete (see log)"
    done
    ;;
  fetch|draft)
    FAILED=0
    for m in "$@"; do
      lshow ""
      lshow "=== ${CMD^^}: $m ==="
      "${CMD}_model" "$m" || FAILED=$((FAILED + 1))
    done
    [ "$FAILED" -eq 0 ] || exit 1
    ;;
  vision)
    rm -f "$VISION_RESULTS"
    for m in "$@"; do
      MODEL=$m
      lshow ""
      lshow "=== VISION: $m ==="
      ensure_model_cached "$m" || { vision_result "$m" "STALL (download failed — skipping)"; continue; }
      ( cmd_vision ) || true
    done
    lshow ""
    lshow "=== VISION SUMMARY ==="
    while IFS='|' read -r M R; do lshow "  $M: $R"; done < "$VISION_RESULTS"
    rm -f "$VISION_RESULTS"
    ;;
  mtp)
    for m in "$@"; do
      MODEL=$m
      ensure_model_cached "$m" || { echo "  $m: STALL (download failed — skipping)"; continue; }
      ( cmd_mtp ) || { echo "  $m: mtp tuning FAILED"; continue; }
      mtp_off_rebisect || true
    done
    ;;
  moecache)
    # moe-cache-mib on/off sweep for already-tuned CPU-placed entries (cmd_moecache).
    [ $# -ge 1 ] || { echo "Usage: bench.sh moecache <models...>"; exit 1; }
    for m in "$@"; do
      MODEL=$m
      lshow ""
      lshow "=============== MOE-CACHE: $m ==============="
      ensure_model_cached "$m" || { lshow "  $m: STALL (download failed — skipping)"; continue; }
      MC_BEFORE=$(read_ini_val moe-cache-mib); MC_FAM=$(family_members "$m")
      ( cmd_moecache ) || { lshow "  $m: moe-cache tuning FAILED"; continue; }
      [ "$(read_ini_val moe-cache-mib)" = "$MC_BEFORE" ] && continue
      if ! ( cmd_bench ); then lshow "  $m: re-bench FAILED"; continue; fi
      moecache_restore_block "$m"
      if [ "$INHERIT_MODE" -eq 1 ]; then
        moecache_sync_family "$m" "$MC_FAM"
        while read -r SIB; do
          [ -z "$SIB" ] || [ "$SIB" = "$m" ] && continue
          lshow "  $SIB: inheriting from $m (JSON copied, no bench)"; inherit_json "$m" "$SIB"; inherit_remeasure "$m" "$SIB"
        done <<< "$MC_FAM"
      else
        lshow "  $m: siblings not updated (--no-inherit)"
      fi
    done
    ;;
  mtpab)
    # Quick path for already-benched entries: A/B → (re-bisect if MTP off and the
    # batch was memory-bound) → bench → re-inherit the family.
    for m in "$@"; do
      MODEL=$m
      lshow ""
      lshow "=============== MTP A/B: $m ==============="
      ensure_model_cached "$m" || { lshow "  $m: STALL (download failed — skipping)"; continue; }
      if ! ( cmd_mtpab ); then lshow "  $m: MTP A/B FAILED"; continue; fi
      lshow "  $m: $(mtp_ab_verdict "$m")"
      mtp_off_rebisect || true
      if ! ( cmd_bench ); then lshow "  $m: bench FAILED"; continue; fi
      while read -r SIB; do
        [ -z "$SIB" ] || [ "$SIB" = "$m" ] && continue
        if [ "$INHERIT_MODE" -eq 1 ]; then
          lshow "  $SIB: inheriting from $m (JSON copied, no bench)"
          inherit_json "$m" "$SIB"
          inherit_remeasure "$m" "$SIB"
        else
          lshow "  $SIB: not re-inherited (--no-inherit) — run 'bench.sh mtpab $SIB' for its own A/B"
        fi
      done < <(family_members "$m")
    done
    ;;
  bench)
    # Pre-pass: if RESET_PARENT, bench each selected model's parent first
    if [ "$RESET_PARENT" -eq 1 ]; then
      for m in "$@"; do
        PARENT=$(family_of "$m")
        [ "${RESET_DONE[$PARENT]:-0}" -eq 1 ] && continue
        reset_parent_full "$PARENT" || true
      done
    fi
    for m in "$@"; do
      MODEL=$m
      if maybe_inherit "$m"; then
        if [ "$m" = "$(family_of "$m")" ]; then
          log "  $m: family head, already benched (skip)"
        elif [ "${INHERIT_PARENT_FAILED:-0}" -eq 1 ]; then
          log "  $m: skipped — parent $(family_of "$m") was not benched this run"
        else
          log "  $m: inheriting from $(family_of "$m") (JSON copied, no bench)"
        fi
        continue
      fi
      ensure_model_cached "$m" || { echo "  $m: STALL (download failed — skipping)"; continue; }
      ( cmd_bench ) || { echo "  $m: bench FAILED"; continue; }
    done
    ;;
  *)
    echo "Usage: bench.sh [all|mtpcheck|mtpverify|bisect|batch|residency|ctxmax|vision|fetch|draft|mtp|mtpab|bench] <models...>"
    echo "       bench.sh                                    # interactive full suite"
    echo "       bench.sh all <models...>                    # non-interactive full suite"
    echo "       bench.sh mtpcheck <models...>               # MTP capability check"
    echo "       bench.sh mtpverify <models...>              # MTP-on vs off output check (premise test)"
    echo "       bench.sh bisect <model> [test-batch] [--no-confirm]"
    echo "       bench.sh batch <models...>                  # tune batch/ubatch only (skip the confirm gates)"
    echo "       bench.sh residency <model>                  # fast GPU/CPU pre-check (no bench)"
    echo "       bench.sh ctxmax <models...>                 # largest GPU-resident ctx → new entry"
    echo "       bench.sh vision <models...>                 # add [<model>-vision] if the repo ships an mmproj (image test)"
    echo "       bench.sh fetch <models...>                  # download an entry's files (routers are offline)"
    echo "       bench.sh mtp <models...>                    # n_max/p_min tuning, then MTP on/off A/B"
    echo "       bench.sh mtpab <heads...>                   # A/B only on a tuned entry → bench → family"
    echo "       bench.sh bench <models...>                  # benchmark JSON record"
    echo "       global flags: --no-early-ab --backend=llama-cpp|prism-llama-cpp|raon-llama-cpp|inkling-llama-cpp|poly-strata (default: from the model names) --no-inherit --reset-parent --thorough --strict --refine=64|coarse|off --no-confirm|--batch-only"
    echo "       env: BENCH_THOROUGH=1 selects the thorough (legacy) tuners; discover is the default"
    echo "       env: BENCH_REFINE=64|coarse|off sets the discover refinement depth (default 64)"
    exit 1
    ;;
esac
