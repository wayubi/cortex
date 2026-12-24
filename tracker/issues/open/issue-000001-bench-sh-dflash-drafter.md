# issue-000001: bench.sh: DFlash drafter support for llama.cpp entries

**Status:** open
**Opened:** 2026-12-24
**Area:** `tools/bench.sh`, `tools/gen_metrics.sh`
**Severity:** medium

## Summary

`bench.sh` tunes and records llama.cpp router entries, but its speculative-decoding path is
MTP-only (`spec-type = draft-mtp`). A DFlash drafter (`--spec-type draft-dflash`, the kind
ISTA-DASLab's Muse-Glimmer GSQ-RCO repo ships) has no automated path at all: the fast fetch
never grabs the `dflash-*.gguf` sidecar, there is no A/B, and a benchmark record would
mislabel the drafter as "none". Extend `bench.sh` and `gen_metrics.sh` so a DFlash entry is
configured, fetched, A/B-tuned and recorded by the tool, with no hand-editing of `models.ini`.
First consumer: a `muse-glimmer` IQ2_XS @128k + DFlash entry on the pinned b12969 build, as the
proving run. Adding further muse-glimmer entries (e.g. an IQ2_S no-drafter baseline) is a
separate follow-up.

## Evidence

Tooling is MTP-only (verified in-tree):

- `tools/bench.sh:2190` — the fast-fetch aux set excludes dflash:
  `aux = lambda p: p.lower().startswith(("mmproj", "mtp-", "dspark"))`
- `tools/bench.sh:2204` — only `mtp-` sidecars are collected:
  `mtp = sorted((p for p in root if p.lower().startswith("mtp-")), key=size.get)`
- `tools/bench.sh:2129` — the `draft` subcommand refuses a repo that ships its own drafter:
  `sys.exit(print("  the repo ships its own drafter; nothing to map"))`
- `tools/bench.sh:395` — `FAMILY_FREE` includes `spec-type spec-draft-n-max spec-draft-p-min`,
  so spec keys are family-shared, but a brand-new entry has no head to inherit from.
- `tools/gen_metrics.sh:116` — drafter column keys on MTP only:
  `'drafter': 'in-model' if 'draft-mtp' in sec else 'none',`
- `tools/gen_metrics.sh:157-159` — header rows say `n_max`/`p_min` are "(MTP models only)" and
  list `dflash2`/`dspark` as poly-strata-only.
- `tools/find_drafter.py:4` — already knows the kind: `Usage: find_drafter.py <hf-repo>
  <kind: mtp|dflash|eagle3|dspark>`
- `compose.yml:16` — the pin: `LLAMA_REF: "b12969"`

Build support (from upstream release/PR history; the pin postdates all of it):

- `muse-glimmer` arch landed in b10353 (PR #26841, merged 2026-08-10); `--spec-type draft-dflash`
  has existed since PR #22105 (Apr 2026); `draft-dflash2`/`draft-lilicorr` landed in b12377
  (2026-11-14). All predate b12969 (2026-12-03), so text Glimmer + DFlash are loadable on the pin.
- Glimmer **1.5 vision/video** needs PR #35153 (merged 2026-12-18) — **after** the pin, so this
  build is text-only for 1.5.
- Upstream issue #26894 (closed "not planned", **no fix merged**): with a DFlash draft, loading can
  die with `vector::_M_range_check: __n (which is 1) >= this->size() (which is 1)` when the GPU has
  ~0 free VRAM at draft-load time (root cause is a NaN in default-split layer assignment under OOM;
  the sliding-window theory was retracted by the author). Confirmed boundary on a 24 GB card:
  `-c 130000` fails, `-c 100000` works. **Treat that error as an OOM signal on this 12 GiB card.**
- Reported by review, **verify before building**: PR #25811 ("common: auto-download dflash- and
  eagle3- HF sidecars") mirrors the `mtp-` sidecar logic, so a `draft-dflash` load with `-hf <repo>`
  may auto-discover and download `dflash-*.gguf` siblings — which would mean the engine already
  resolves a same-repo drafter and the fetch fix is small.

## Suggested approach

Order: **verify → extend → entry.** Do not start implementation until the two open questions below
are answered by real runs, not code reading.

**Verify first (needs user go-ahead; GPU is in live use):**

1. Does `--models-preset` pass a drafter key (`hf-draft` / `model-draft`) through as a llama-server
   flag on b12969, and does the engine auto-resolve the dflash sidecar (PR #25811)? Existing entries
   use flat flag names (`spec-type`, `spec-draft-n-max`); an unknown key may be silently dropped.
2. Does IQ2_XS + DFlash + 128k (q4_1/q4_0 KV) actually load and decode on the 3060 without hitting
   the #26894 crash? Measure the fit **before** any tuning is recorded.

**Fetch (`tools/bench.sh`):**

- Add `dflash-*.gguf` to `hf_fetch_entry`'s wanted set (the `aux`/`mtp` block, ~2190/2204) so a
  same-repo drafter is fetched by name. This is the minimal fix; if PR #25811 auto-discovery is
  confirmed it may be even smaller.
- Keep `link_drafter`/`drafters.json` as the cross-repo fallback (it already handles `dflash-` files
  via `find_drafter.py`). Treat `hf-draft`/`-hfd` as a verification outcome, **not** the primary
  design: use it only if the preset key passes through and the sidecar auto-resolves; otherwise wire
  `model-draft = <file>`.
- The `draft` subcommand's "ships its own drafter; nothing to map" refusal (~2129) is **intended** —
  the fetch path is the fix, not `draft`. Record this so nobody "fixes" the refusal.
- Before wiring, confirm the ISTA repo's file names match the fetch parser's `-<quant>.gguf` suffix
  (e.g. `...-IQ2_XS.gguf`); the quant regex may not match their naming.

**Runtime wiring + A/B:**

- Entry needs `spec-type = draft-dflash` plus the drafter pointer decided by verification above.
- Generalize the MTP A/B (`mtpab`, called ~4095) to a drafter A/B: drafter off vs `draft-dflash` on,
  reusing the same restart/fire_request/oom_count/decode machinery. Decide the record schema: the
  existing `mtp_ab` block keys on MTP, so a DFlash A/B must not be stored/labeled as an "MTP A/B".

**Metrics (`tools/gen_metrics.sh`):**

- `:116` — match a `draft-` prefix or an explicit set, not just `draft-mtp` (which won't match
  `draft-dflash`), so a DFlash entry is not recorded as drafter "none".
- Update the header rows `:157-159` (`n_max`/`p_min` no longer MTP-only; `dflash` is no longer
  poly-strata-only) and the `full-metrics.md` generator notes.

**Safety gates (never relaxed):**

- Teach the OOM grep `vector::_M_range_check` and `failed to load draft model` so a too-tight config
  is recorded as OOM, not a mystery failure. State where the crash surfaces (load-time abort vs first
  decode) and what the implementation does when the gate fires (skip / record-as-fail / abort).
- `-fit` never budgets the draft: on a tight model the draft lands on CPU silently. Re-check GPU
  placement after any `spec-draft-n-max` change (AGENTS.md rule).
- `slot_cache = true` only if b12969 writes context checkpoints for this arch (look for
  `restored from a slot file` in the build); otherwise set it false and say so in the entry.

**Entry (the proving run):**

- `muse-glimmer` IQ2_XS @128k + DFlash. Use `--no-inherit` (new entry, no head, sits at the spill
  ceiling). Model name carries **no** DFlash tag (same rule as MTP/QAT tags). Bench via
  `bench.sh all`.
- `tools/test_coordinator.py` changes are **not** expected (this is an entry, not a new router);
  confirm and state that explicitly rather than leaving it ambiguous.

## Acceptance criteria

- A DFlash entry can be configured, fetched, A/B-tuned and recorded entirely through `bench.sh` /
  `gen_metrics.sh` with no hand-edit of `models.ini` or `drafters.json`.
- The two verify-first questions are answered with real runs and recorded: preset key pass-through +
  sidecar resolution, and IQ2_XS+DFlash@128k fit (or a recorded OOM/crash with the gate behaving as
  specified).
- A `muse-glimmer` IQ2_XS @128k + DFlash entry is benched end-to-end on b12969; its `full-metrics.md`
  row shows the drafter correctly (not "none"), and GPU placement is verified (draft not on CPU).
- The OOM gate fires on the `vector::_M_range_check` / `failed to load draft model` patterns and the
  entry is recorded accordingly.
- `python3 tools/test_coordinator.py` still passes (or a note that it is unaffected because no new
  router was added).