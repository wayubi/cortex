# The poly-strata backend

PolyStrata (simplexai-labs/PolyStrata, engine `strata-poly`) serves Qwen4-35B-A3B and Inkling 2 Mini behind the
coordinator. Entries: `poly-strata/models.ini`. Image: `poly-strata/Dockerfile`, pinned in `compose.yml`.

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

`tools/bench.sh all <entry>` runs the `prompt-batch` sweep; the method and its gates are in the header of
`tools/strata_bench.py`.

Not done: a `prompt-batch` sweep or any tuning on this engine, a run of `tools/strata_bench.py` against it, the
persisted expert profile, DFlash2, and slot saving across model swaps.
