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
- `reasoning = off` becomes `reasoning_effort: none`. A request's own `reasoning_effort` wins.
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

**The entries are thinking only.** Without thinking, Inkling said it would call a tool and stopped (0 of 4 requests).
Its entry sets `reasoning-effort = 0.1` (minimal), as llama.cpp's does, and called the tool 4 of 4 times. Qwen4 has no presence penalty here, which its model card asks for without
thinking and which would turn MTP off. A request can still name a lower `reasoning_effort`.

## Benchmark method

`tools/bench.sh all <entry>` first compares drafters and writes the winner to the entry as `drafter`, then runs the
`prompt-batch` sweep; `batch` runs only the sweep. The method and its gates are in the header of
`tools/strata_bench.py`.

| Model | Candidates |
|---|---|
| Qwen4-35B-A3B | `none`, `mtp` (built in), `dflash2` |
| Inkling 2 Mini | `none`, `dflash2`, `dspark` |

The external drafters, with their expected sizes and checksums, are `DRAFTERS` in `poly-strata/router.py` (from
PolyStrata's setup). `bench.sh all` downloads the ones it compares; `bench.sh fetch` downloads the one an entry names.
The comparison measures decode speed on short prompts; the long prompt of each candidate is a memory gate and reports
prefill, but writing speed after a long context is not compared.
Replies are capped at 1200 tokens, so a thinking model may spend much of one reasoning.

### Results, 2026-12-21 (RTX 3060 12 GB, 128K, `bench.sh all`)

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

Not done: tuning of `kv`, threads or `engine-args`, the persisted expert profile, and slot saving across model swaps.
