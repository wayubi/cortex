# The poly-strata backend

PolyStrata (simplexai-labs/PolyStrata, engine `strata-poly`) serves Qwen4-35B-A3B, Inkling 2 Mini and Gemma 4 26B-A4B
behind the coordinator. Entries: `poly-strata/models.ini`. Image: `poly-strata/Dockerfile`, pinned in `compose.yml`.

## How `router.py` drives it

PolyStrata's Python server serves one model from one run config. For each load the router writes that config, extracts
the tokenizer from the GGUF (PolyStrata's `strata_tokenizer.py`), starts the server, and reports `loaded` when
`/health` says so. Behaviour that matters:

- **Only inference and status paths are proxied.** The server has its own load and unload API, which would bypass the
  coordinator.
- **The engine runs in its own process group**, so unload also waits for (and if needed kills) `strata-poly`.
- **The engine writes its errors to the config's `log` file only.** The router copies that file to its own log, where
  `docker logs` and the bench gates read it.
- **`presence_penalty` is set to 0** unless an entry says otherwise: the model card's 1.5, which the server would apply
  to Qwen4 with thinking off, turns the MTP drafts off.
- **`ple-gguf` names a second GGUF inside the `hf` repo's cached snapshot** (a path relative to the snapshot root, or an
  absolute path) and is passed to the engine as `--ple-gguf`. For Qwen4's GSQ-RCO builds that is the shared
  `ngram/Qwen4-35B-A3B-ngram-Q8_0.gguf` table: the main file is the first of two shards, and the engine allows the
  missing sibling shard 2 when `--ple-gguf` supplies the PLE table. `bench.sh fetch` downloads that file too
  (`tools/bench.sh` reads both `shard` and `ple-gguf`); `poly-strata/drafters.json` maps the GSQ-RCO repo to DFlash2.
  Measured 2026-12-24 (records in `poly-strata/models/`), DFlash2 picked for both GSQ-RCO entries: standard decode 89
  tok/s and prefill 2117 tok/s without thinking; a separate run with thinking measured 98 and 2124 (the UD-Q4_K_XL
  thinking entry: 75 and 2167). The `-think` record is inherited from the non-thinking one.
- **A PLE table that is not in the page cache slows decode** (GSQ-RCO, no drafter: 34-38 tok/s on the first replies
  after evicting it, 80-83 cached). `model-cache` copies the table with the model once
  the model is loaded often enough; read it first (`cat <file> >/dev/null`) before benchmarking.
- `reasoning = off` becomes `reasoning_effort: none`. A request's own `reasoning_effort` wins.
- `reasoning-effort` takes a number (Inkling) or a level name. Qwen4 takes `low`, `high` (its default) and
  `xhigh`; the engine reads `medium` as `high`.
- The server ignores `ignore_eos` and `cache_prompt`; a unique tag at the start of a prompt avoids cache reuse.
- No `/v1/completions`, `/tokenize` or `/detokenize`.

## Checked on 2026-12-21 (RTX 3060 12 GB, 128K, `UD-Q4_K_XL`, `--kv q8_0`, `prompt-batch` 2048)

Single requests through openresty, not a benchmark.

| | Qwen4 | Inkling 2 Mini |
|---|---|---|
| Load | 18 s (first) | 16 s first, 6 s again |
| Long prompt | 91,664 tokens, 2058 tok/s | 112,078 tokens, 616 tok/s |
| Decode | 60 tok/s after the long prompt, 69-80 on short ones (MTP) | 41-57 tok/s (no drafter) |
| VRAM free while loaded | about 400 MiB | about 380 MiB |

Qwen4 also passed: thinking on, a streamed tool call, a second turn that reused 16,569 of 16,598 prompt tokens, a client disconnect, and a switch to a llama.cpp model (no
engine process left, VRAM released).

**The checked UD-Q4_K_XL entries are thinking only.** Without thinking, Inkling said it would call a tool and stopped (0 of 4 requests).
Its entry sets `reasoning-effort = 0.1` (minimal), as llama.cpp's does, and called the tool 4 of 4 times. Qwen4 has no presence penalty here, which its model card asks for without
thinking and which would turn MTP off. A request can still name a lower `reasoning_effort`.

## Benchmark method

`tools/bench.sh all <entry>` tunes one knob at a time, keeping each pick for the next: drafter, repeat guessing
(`lookup`), how far ahead it guesses (`window`, `mtp-window`), `leviathan`, `threads`, `prompt-batch`, a full-context
check, and a learned expert profile. Settings that change the model's output are measured and reported in the record,
never applied: PolyStrata's small-card flags where it has them, and with `STRATA_OPTIONAL=1` the `kv` formats too. `batch` runs only the `prompt-batch` step and the
full-context check. A change is taken only when it beats the current value in every one of three alternating rounds by
more than 3% and twice the current value's own spread. A value not ahead in the first round is not run again. The method and its gates are in the header of
`tools/strata_bench.py`. Each run restarts the engine: Gemma 4 26B at 32k took 75 restarts and
about 95 minutes with the output-changing settings included and before early dropping.

**Speeds that compare with llama.cpp.** A record's `speed` and `request` blocks, the columns of `full-metrics.md`, come
from the same requests `bench.sh` makes for a llama.cpp entry (a 75%-of-context prompt, then its long report prompt to a
natural stop, one request each), at the end of `all` and `batch`. `bench.sh bench <entry>` takes only this measurement
and changes no setting. The tuning comparisons use shorter prompts of their own and stay in `tune` and `discover`.
Records written before 2026-12-23 hold speeds from 800-token essays and do not compare until re-measured.

The drafter candidates:

| Model | Candidates |
|---|---|
| Qwen4-35B-A3B | `none`, `mtp` (built in), `dflash2` |
| Inkling 2 Mini | `none`, `dflash2`, `dspark` |
| Gemma 4 26B-A4B | `none`, `mtp` (Google's draft model, a separate GGUF) |

The external drafters, with their repository, sizes and checksums, are `poly-strata/drafters.json`, which the router
reads at each load. `bench.sh all` fills it before comparing: from PolyStrata's own catalog (`setup.py` in the image,
matched on repo and quant), and, for an `mtp-*.gguf` or `dspark-*.gguf` that neither the catalog nor the file has, from a
Hugging Face search (`tools/find_drafter.py`; no MTP search for Qwen4, which has it built in). DFlash2 drafters come
only from the catalog and the file. The engine may not load what a search finds;
the comparison decides. In a record, `mtp.ab.decision`
`untested` means there was no drafter to try, and `failed` that every one failed. `bench.sh all` downloads the
drafters it compares; `bench.sh fetch` downloads the one an entry names.
### Results, 2026-12-21 (RTX 3060 12 GB, 128K)

From the earlier method (drafter and `prompt-batch` only, one run each, `lookup` off).

Decode tok/s on the three short prompts, served sampling; in brackets the gain over `none`.

| Drafter | Qwen4 | Inkling 2 Mini |
|---|---|---|
| `none` | 60.9 | 46.6 |
| `mtp` | 80.5 (+32%) | |
| `dflash2` | 97.6 (+60%), kept | 50.7 (+9%), kept |
| `dspark` | | 47.0 (+1%) |

Both entries: `prompt-batch` 2048, about 11.6 GB of VRAM at peak. The batch sweep, on one greedy essay prompt with
`dflash2`, decoded at 88 tok/s (Qwen4) and 38 tok/s (Inkling). Inkling's 38 is below its `none` figure above, on a
different prompt and sampling. The greedy output hash
differed between batch sizes on both models (a warning, not a gate).

The same essay prompt run again on Inkling, three served and two greedy requests each: `none` 49.1 and 49.3 tok/s,
`dflash2` 46.5 and 47.0 (about 5% slower). The sweep's 38 did not recur, and why it was low is not known.

**Expert profiles.** The engine loads its built-in profile for Qwen4 by itself; Inkling gets none. PolyStrata's setup
would pass `terminal/data/expert-profile-inkling-mini.txt` (looped layers 6-17 weighted three times the others) with
`--expert-profile`. Tried on 2026-12-21 against an empty profile, two rounds of the three prompts after a load: 46.5 and
48.9 tok/s with it, 46.2 and 50.5 without, prefill of 24K tokens 761 and 765 tok/s. No difference beyond the spread
between runs, so it is not loaded. PolyStrata's other Qwen4 file (`terminal/data/expert-profile-qwen4.txt`) is untested.

Not done when these were measured: tuning of `kv`, threads or `engine-args`, the persisted expert profile, and slot saving
across model swaps. `bench.sh all` now covers all but the last; it has not been run on the real engine yet. The earlier
bench's check that greedy output matched across `prompt-batch` values is no longer made.

**Slot saving across swaps.** The pinned server has llama-server's `POST /slots/0?action=save|restore` when its run config
names a `slot_save_path`, so `router.py` sets it to `/slot-cache` (a tmpfs) and the coordinator saves and restores as it
does for llama.cpp. A session file holds the conversation's cache rows and its last checkpoints, and is bound to the
engine version, the model files and the KV format (not the drafter). A save needs the file plus 4 GiB free.

Measured 2026-12-28 through openresty on the pinned engine, a real next turn after a swap (the earlier reply added,
then a new question), against the same request sent with `X-Cortex-No-Slot-Cache`:

| Entry | Prompt read after restore | without | First token (load included) | without | File | Save / restore |
|---|---|---|---|---|---|---|
| inkling-2-mini q4 128k | 67 of 59470 tokens, 1.6 s | 81.6 s | 20 s | 99 s | 1255 MiB at 59.6K tokens | 0.9 / 0.8 s |
| qwen-4-35b q4 128k | 104 of 48078 tokens, 0.7 s | 24.7 s | 27 s | 42 s | 923 MiB at 48K tokens | 0.7 / 0.6 s |

One run each. Qwen4's DFlash2 drafter kept working after a restore (65.1 t/s, 65.2 without). A request cancelled while
generating still saved, and the same prompt after a swap read 1 of 19115 tokens.

**`q4_0` KV cannot be restored for the Qwen 3.6 35B entries** (measured 2026-12-30, pinned engine
bb3381b). On nail-qwen, a turn after a swap and restore was garbage (repeated phrases, chat markers) in
6 of 6 tries with `kv = q4_0`, drafter on or off, while the same request without a restore was right.
With `kv = q8_0` it was right in 4 of 4, and in a 6-turn test at about 80K tokens with a swap before
each turn, nail and cyber-tiel were right in all 10 restored turns. Not tested: a full 128K context,
`q4_0` restore on other architectures, and whether a newer engine fixes it. A request without a restore
works on either format, so a benchmark does not show this: check a restored turn before using `q4_0`.
