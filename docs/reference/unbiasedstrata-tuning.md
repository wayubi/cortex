# UnbiasedStrata: tuning notes and how to continue

A hand-off for whoever tunes the `unbiased-strata` router next (a person or an agent). It records what is
known, what is only claimed by upstream docs, and what has not been measured. Companion documents:
`unbiasedstrata-trial.md` (the first runs and the integration) and `strata-trial.md` (why the Docker image of
the original Strata was dropped). Status of the numbers in sections 1-3: single runs, nothing tuned. Section 9 holds the first A/B results (2026-12-21); the settings in `models.ini` have **not** been changed to match them.

## 1. Where things stand

- The router runs UnbiasedStrata's Qwen4 CUDA engine (`strata-poly-qwen4`) behind the coordinator. Entries live in
  `unbiased-strata/models.ini`: `qwen-4-35b-a3b-q4-128k-strata` (thinking off) and `-strata-think`. Both use the same
  Unsloth `UD-Q4_K_XL` GGUF that llama-cpp's Qwen4 entries use, read from the shared HF cache.
- `tools/bench.sh` supports this backend for `fetch` only (see section 6). There is no tuning tool for it yet.
- Every engine setting is the project's published Qwen4 recipe, except `--max-context` (131072) and `--kv q8_0`.

### Measurements so far (RTX 3060 12 GB, 128K context, `UD-Q4_K_XL`, MTP on by default)

| Workload | Standalone run | Through openresty | llama.cpp record (different sampling and KV) |
|---|---|---|---|
| decode, short prompt, 4000 tokens | 61.4 tok/s | 72.0 | 33.4 |
| decode, ~99K-token prompt in context | 60.5 | 68.2 | not measured |
| prefill, ~99K tokens | 1172 tok/s | 1206 | 1100 (92K tokens) |

Caveats that matter when comparing: the llama.cpp record used temperature 0.7 and a `q4_0` KV cache, these runs used
temperature 0 and `q8_0`; greedy decoding raises draft acceptance (MTP accepted about 70-80% of drafts), so part of the
gap may be sampling and not the engine. The through-openresty runs were faster than the standalone ones and the
cause is unknown. VRAM was nearly full after load (about 343 MiB free), so a larger prompt batch or a second client
may fail. Output was only read, not scored.

## 2. Which files the engine accepts

- **Not any GGUF.** Engines are per model architecture. The fork's file list covers Qwen3.8-Flash-Next, Qwen3.6-35B-A3B,
  Qwen4-35B-A3B, Hy4-Flash, Inkling 2 Mini, DeepSeek V4 Flash and GLM-5.3 Flash. Other architectures (Llama, Gemma,
  Mistral and so on) do not load.
- Within a supported architecture, other quantizations, fine-tunes and merges are expected to load (upstream documents
  "your own fine-tune, merge or quantization of a model Strata runs"; a community run used a Q6_K GGUF of a Qwen4
  derivative). The Qwen4 layout is Unsloth's: 41 blocks (40 trunk plus the MTP block), llama.cpp's merged tensors, and
  the PLE table in shard 2. **Seen working here: `UD-Q4_K_XL`. Validated upstream for Qwen4: `UD-IQ4_XS`. No other
  Qwen4 quant has been tried here.**
- The original Strata project also publishes its own `.strata` packs for Qwen4-35B-A3B on Hugging Face
  (Compact 11.49 GB, Balanced 22.64 GB, Ultra 28.08 GB, plus a PLE table of 11.5 or 21.8 GB and a small MTP file).
  They are Strata's own requantizations. Its published agreement with the original model (36 prompts, next-token match):
  Ultra 97.6%, Balanced 96.8%, Compact 89.3%. **These cannot be assumed to load in this fork**: the Qwen4 engine
  built here has no `--pack` or `--native` options (those belong to the original project's engine), and the fork's docs
  show `.strata` files only for Hy4 and Inkling. Not tried.
- A "pack" in the original project's community runs of Unsloth GGUFs is a small preparation folder built from the
  same GGUF (about 1.4 GB), not a different quantization. Nothing found says the `.strata` format by itself is faster.

## 3. Engine options that look like tuning levers

Taken from `strata-poly-qwen4 --help` (run it again for the full, current list; this one was filtered by keyword, so it
is incomplete). The router passes any of them through the `engine-args` key in `models.ini`. Section 9 says which were varied and what happened.

| Option | What the help says (summary) | Analogue in llama.cpp |
|---|---|---|
| `--prompt-batch N` | prompt tokens read at a time, default 1024, about 1.4 MiB of VRAM each | batch-size (no separate ubatch) |
| `--vram-reserve-mib N` | VRAM left free beside the expert cache, at least 256 | part of `-fit` |
| `--vram-pool` | claim the card's free VRAM once at load | - |
| `--kv fmt`, `--kv-whole`, `--kv-resident N` | KV format; give the KV cache VRAM for the whole context; cells kept resident, the rest streamed from host | cache-type-k/v |
| `--basinkv` and `--basinkv-*` | opt-in sparse KV offload with prefetch | - |
| `--ram-experts-mib N`, `--lock-experts` | RAM held for experts outside VRAM; keep them locked in RAM | n-cpu-moe, mlock |
| `--expert-profile FILE`, `--expert-swaps N` | usage counts that decide which experts stay on the card; experts moved in while answering | - |
| `--cold-lut`, `--cold-q2-lut` | repack RAM-resident cold experts into table-lookup formats | - |
| `--stage-mib`, `--stage-ahead`, `--stage-ring`, `--stage-next`, `--stage-read-mib`, `--cpu-share` | how experts outside the cache pass through VRAM during a prompt batch | - |
| `--threads N` | CPU threads for the experts not in VRAM (default 70% of usable) | threads |
| `--no-draft`, `--draft-vocab N`, `--draft-head-q4`, `--lookup N` | the built-in MTP head and its vocabulary; guessing from earlier repeats | spec-type draft-mtp |
| `--draft-model PATH` / `--dflash2 PATH` | an external drafter (the README says the Qwen4 runner supports DFlash2) | draft model |
| `--prompt-cache N`, `--prompt-cache-every N`, `--conversation-cache-mib N` | conversation checkpoints (about 150 MB of RAM each) and parked conversations | slot cache / prompt cache |
| `--ple-gguf PATH`, `--loop-adapter PATH`, `--loop-passes N` | PLE table from a given file; the Looped Qwen4 adapter | - |

Claims from the original project's docs (about its own engine, on other hardware; not reproduced here):
- Holding every expert in RAM instead of a partial budget gave decode x1.34-1.40 and 4K prefill x2.07 on one AMD box.
  This host has 125 GB of RAM, and the engine here runs on its defaults, so placement is the first thing to look at.
- A 24 GB AMD card reached 112-116 tok/s decode and about 3.4-3.8K tok/s prefill on `UD-Q4_K_XL` with MTP and tuned
  placement; a 12 GB NVIDIA card running an Ultra `.strata` with the Loop adapter and MTP off reached 21 tok/s decode.
  Different cards and settings, so these say nothing about which format is faster.

## 4. Suggested tuning plan (nothing below has been run)

Rules that carry over from `AGENTS.md` and `docs/reference/benchmarking.md`: the GPU serves other people, so ask before
loading models; one benchmark at a time; never judge a setting by one run.

1. **Fix the measurement first.** Same sampling as the llama.cpp record (temperature 0.7, top-k 20, top-p 0.8, min-p 0)
   and the same KV type (`q4_0`) for the head-to-head; keep greedy as a second column. Three runs per cell, report the
   range. The request shapes already used: a short prompt with 4000 generated tokens, and a ~99K-token prompt with 4000
   generated tokens (the files are easy to regenerate: a long source file as the prompt, `ignore_eos`, `cache_prompt` false).
2. **Baseline, then one change at a time**, in this order of expected payoff: expert placement (`--ram-experts-mib`,
   `--lock-experts`, `--expert-profile`); `--prompt-batch` (and `--vram-reserve-mib` as VRAM allows); the draft settings
   (`--draft-vocab`, `--draft-head-q4`, an external DFlash2 drafter, `--no-draft` as the control); `--threads`;
   `--kv q8_0` against `q4_0`; the conversation cache for agent use.
3. **Gate every candidate** the way `bench.sh` does for llama.cpp: read the engine log for out-of-memory or fallback
   lines and check VRAM after load. A request that only loads the model proves nothing; send a real long one.
4. **Check output, not only speed.** Compare greedy output against llama.cpp on a fixed prompt set, and run one
   long-context retrieval at 128K. Speed-ups from lookahead settings should not change the output.
5. **Other files**, only after the above: `UD-IQ4_XS` (smaller experts, validated upstream), and whether a `.strata`
   pack loads at all (test with a small download first).
6. Record each result as a dated finding with the exact command, the engine commit (`84445bc` so far) and the sampling.

## 5. Routing and runtime facts a tuner needs

- `unbiased-strata/router.py` reads `models.ini` once at start; keys it understands are listed in its header
  (`hf`, `hf-file`, `ctx-size`, `kv`, `threads`, `engine`, `engine-args`, `frontend-args`, sampling keys, `reasoning`).
  An unknown key fails the load with a message. After editing the ini: `docker compose restart unbiased-strata`. If the
  edit replaced the file (most editors, `sed -i`), also `docker compose up -d --force-recreate openresty`: its mount
  of the ini goes stale, and until then requests for a new entry name route to llama-cpp.
- The router unloads the resident engine before loading another; the coordinator does the cross-router switching.
  Logs: `docker logs cortex-unbiased-strata-1` (`[router] load ...` prints the full command line) and the coordinator's
  `[lua]` lines in the openresty log.
- Engine help: `docker exec cortex-unbiased-strata-1 /opt/strata/bin/strata-poly-qwen4 --help`.
- Model-cache copies the GGUF shards to the fast disk on the third load within 7 days (loads by any engine count).
  It then repoints the snapshot links, including the ones in the quant folder. Whether the engine's reads really come
  from the fast disk was not measured separately.

## 6. What `bench.sh` does for this backend

`tools/bench.sh fetch|batch|all <entry>` (an entry is a section of `unbiased-strata/models.ini`; the backend is detected
from the name). Every other command is refused, because the llama.cpp tuning drives llama-server keys the engine lacks.
- `fetch` downloads the entry's `hf` repo and quant (`.gguf` files only; Strata's `.strata` packs are not fetchable) into the
  shared HF cache, pinned to the commit already cached.
- `batch` and `all` run `fetch`, then `tools/strata_bench.py`: the prompt-batch sweep from section 9, automated. It tries
  1024 (the engine default), 2048, 4096, 8192, one router restart each, through openresty `:8080`. Per candidate: a warm-up,
  3 short decodes, 2 long prefills (70% of the entry's `ctx-size`) and a fixed greedy prompt whose output hash is compared.
  Gates: a request error, an out-of-memory or load failure in the engine log, or decode below 95% of the first candidate
  rejects a candidate; the climb stops at the first rejection or a prefill gain under 3%. If 1024 does not load it
  descends (512, 256, 128). The winner is written to the entry as `prompt-batch = N` and the sweep to
  `unbiased-strata/models/<entry>.json`, in the llama.cpp record layout (`speed`, `mtp`, `hardware`, `discover.ladder`), so `tools/gen_metrics.sh` lists it in `full-metrics.md`; `models.ini` is restored on interruption. It holds `bench.sh`'s usual lock.
- **Families:** entries that differ only in `temp`, `top-k`, `top-p`, `min-p` and `reasoning` run the same engine with the
  same memory use, so they share a prompt-batch. The first such entry in the ini is the head; only it is swept, and its
  value and a full copy of its record (`inherited_from`; the sibling's own sampling and `reasoning` in `config`) go to the siblings. Naming a sibling copies from a head that already
  has a record, without the GPU, or sweeps the head first. `--no-inherit` sweeps the named entry on its own. A different
  `hf`, `ctx-size`, `kv`, `threads` or `engine-args` makes a separate family. (Tested on the ini and the copy step; the
  Qwen4 think entry's record was written by that copy.)
- For a new model: add an entry (`hf`, `ctx-size`, `kv`, a unique name), then `tools/bench.sh all <entry>`. The sweep
  needs about 4 minutes per candidate and takes the GPU.
- **Verified once** (2026-12-21, the Qwen4 entry): it picked 2048 (prefill 1349 against 1197 tok/s at the default,
  decode 74.5 against 71.7), matching the manual A/B. **Greedy output on the fixed prompt was not identical across batch
  sizes** (three different hashes for 1024, 2048 and 4096; the sweep only warns). Different chunking changes the
  floating-point order, so some difference is expected; whether it matters for quality was not examined.
- Only `prompt-batch` is swept. The other options in section 9 (cold-lut, drafter, threads and so on) had no worthwhile
  effect on this model, but a different model could behave differently; adding them to the sweep is future work.

## 7. Open question: disk activity on the slow data disk

Someone saw a lot of activity on the slow SATA data disk while a Strata model was running. Checked once, partially:
- The engine process had written 0 bytes since it started, its two open model files were on the fast disk, and it had read
  about 5.8 GB in total (46 MiB in a 5-second sample). During that sample the slow disk showed about 1 read/s and
  0.1% utilization, so the activity was not reproduced.
- Another container on the host wrote 13 MiB in the same window. Not attributed.
- Not checked: whether the very first load (before the copy to the fast disk) read the shards from the slow disk
  (it should have), the HF snapshot and refs files, any logging, and the other containers.
- To continue: sample per-process I/O while the symptom is happening (`/proc/<pid>/io` deltas, mapped by
  container) and `iostat -x 1` for the disks, and look at the engine's open files under `/proc/<pid>/fd`.

## 9. A/B results, 2026-12-21 (RTX 3060 12 GB, `UD-Q4_K_XL`, 128K, thinking off)

**Method (manual; to be codified later).** One change at a time against the recipe, through openresty and the real
router. Per config: set the keys in the test entry of `models.ini` (edited in place, so the mount stays valid), restart
the router, load through a request, then run a warm-up, 3 short decodes (1500 generated tokens, "essay" prompt) and 2
long requests (a ~99K-token prompt, 400 generated). Temperature 0, `ignore_eos`, prompt cache off, and a unique tag at the
start of every prompt so the engine's conversation cache cannot reuse anything. Numbers come from the response's
`timings`; draft acceptance is `draft_n_accepted / draft_n`. Afterwards the ini is restored and the router restarted.
Noise: short decode varies about +-2 tok/s between runs, depth decode (tokens 60-70) about +-5; treat smaller
differences as nothing.

**Baseline (n=4 runs):** short decode 75.3 tok/s (range 72.7-76.6, 68% of drafts accepted), prefill 1209 tok/s at 99K,
decode at depth 66.0 (61.6-70.4), load 8 s from the fast-disk copy. Expert cache in VRAM: 7927 MiB, 3970 of 10,240 expert
slots (my reading of `expert_slots`), 343 MiB VRAM free.

| Change (one at a time unless noted) | Short decode | Prefill 99K | Depth decode | Other |
|---|---|---|---|---|
| `--prompt-batch 2048` (n=4) | 75.7 | **1350 (+12%)** | 65.5 | expert cache 7389 MiB (3701 slots); load unchanged |
| `--prompt-batch 4096` (n=1) | 71.6-75.3 | 1345 | about 58 | expert cache 6314 MiB; no more prefill than 2048, worse depth decode |
| `--prompt-batch 512` (n=1) | 74.4-75.8 | 1028 (-15%) | 63-69 | |
| `--cold-lut` (n=4) | **78.7 (+4.5%)** | 1212 | **69.0 (+4.5%)** | **load 48 s instead of 8 s**; RAM use not higher |
| `--prompt-batch 2048` + `--cold-lut` (n=3) | 78.1 | 1354 | 67.4 | gains add; load 48 s |
| `--expert-swaps 0` (n=1) | 52-61 (-30%) | 1223-1234 | 46-54 | the live expert swapping (default 64) is worth about 30% |
| `--expert-swaps 256` | 74.1-78.0 | 1212 | 63-68 | same as default |
| `--threads 20` (recipe: 8) | 72.9-76.1 | 1212 | 67-72 | no effect |
| `--lock-experts` | 74.2-76.5 | 1211 | 62-69 | no effect |
| `--stage-ring 1`; `--stage-ring 1 --stage-next 1` | 73.9-75.9 | 1215-1217 | 61-70 | no effect on prefill either |
| `--lookup 3` (recipe: 0) | 74.5-76.5 | 1211 | 59-70 | no effect |
| `--draft-head-q4` | 75.3-77.6 | 1209 | 63-68 | no effect (expert cache 3898 slots) |
| `--draft-vocab 32768` | 74.8-77.1 | 1213 | 64-68 | draft acceptance fell from 0.68 to 0.61, no speed gain |
| `--vram-reserve-mib 256` / `1024` | 73.8-77.1 / 72.9-76.0 | 1212 | 60-68 | expert cache 4029 / 3644 slots, still no decode change |
| `--kv q4_0` (recipe: `q8_0`) | 74.8-75.5 | 1221 | 59-65 | no gain |
| external DFlash2 drafter (RadixArk, 0.79 GB; n=1) | **62.3-63.8 (-17%)** | 1216 | 55-57 | 45-50% of drafts accepted; expert cache 7175 MiB |
| `--no-draft` (MTP off; n=1) | 60.6-62.9 | 1227 | 49-54 | the control: the built-in MTP head is worth about +20% |

**What it means**
- **Take `--prompt-batch 2048`:** +12% prefill, no decode cost seen, a smaller expert cache with no visible effect.
  Applied to the shared `engine-args` in `models.ini`; checked with one request after the change (prefill about 1350 tok/s).
- **`--cold-lut` is a trade, not a win:** about +4.5% decode for about 40 s more on every load. The break-even is roughly
  900 s of generation (about 65K tokens) per load, and Cortex swaps models often. Worth it only for a model that stays loaded.
- **Keep the built-in MTP head.** DFlash2 (about 62 tok/s) is barely above no drafting (about 62) and well below MTP (about 75);
  RadixArk's acceptance numbers were measured on other hardware with an NVFP4 target and thinking on.
- **Decode does not follow expert-cache size, CPU threads or VRAM reserve** (cache sizes from 3162 to 4029 slots all gave
  about 74 tok/s), so something else limits it; not identified. The only things that moved decode were the drafter and the
  live expert swapping.
- **Not tested:** a persisted expert profile (`--expert-profile`, needs a writable mount), `--ram-experts-mib`,
  `--basinkv`, other DFlash2 drafters, other quants, thinking-on workloads, agent-style multi-turn traffic.
- The harness is a throwaway script, not in the repo; the method above is what a `bench.sh` backend would implement.

## 8. Cleanup of trial leftovers

Scratch builds and downloads from the trials (the original Strata's prepared pack, its images, and the source clone
of UnbiasedStrata) are listed in the two trial documents. They are safe to remove once nothing needs them.
