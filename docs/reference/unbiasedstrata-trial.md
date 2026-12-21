# UnbiasedStrata trial (Qwen4-35B-A3B UD-Q4_K_XL, 128K)

`robertkarl/UnbiasedStrata` (MIT; a fork of PolyStrata, itself a fork of Strata, with a C++ front end built from
llama.cpp's server code) was built from source and run standalone beside Cortex, on the RTX 3060 12 GB. The
upstream Docker image of Strata could not load the model on this host (see `strata-trial.md`). This one could.
Nothing was committed or integrated into Cortex; no Cortex file was changed.

## Result (single runs, not tuned, not repeated)

Same weights as the llama.cpp record `qwen-4-35b-a3b-q4-128k`: Unsloth `UD-Q4_K_XL`, context 131072.

| | UnbiasedStrata | llama.cpp record (`build 1, commit 74e7f44`) | Betelgeuse trial (UD-IQ4_XS) |
|---|---|---|---|
| decode, short prompt, 4000 tokens | **61.4 tok/s** | 33.4 tok/s | 43.0 tok/s |
| decode with a 99K-token prompt in context | **60.5 tok/s** | not measured | 25.2 tok/s |
| prefill, long prompt | **1172 tok/s** (99,031 tokens) | 1100.6 tok/s (92,344 tokens) | 1019.6 tok/s |
| VRAM / RAM while serving | 11.7 GB / ~42 GB used | n/a | 11.3 GB / ~41 GB |

MTP drafts accepted: 1982 of 2757 (short), 2072 of 2588 (long). Output was read: coherent, not degenerate
(unique-word ratio 0.48 in both, finish reason `length`).

**Caveats, none of which is measured:**
- The llama.cpp record used temperature 0.7 with top-k 20 and top-p 0.8, a `q4_0` KV cache and batch 2304.
  These runs used temperature 0 (greedy), a `q8_0` KV cache and an essay prompt. Greedy decoding raises MTP
  acceptance, so some of the decode gap may come from sampling, not from the engine.
- Different prompts: the llama.cpp prefill record is 92K tokens; this one is 99K (the same file the
  Betelgeuse run used).
- One run each. Run-to-run noise is unknown.
- VRAM was nearly full (343 MiB free after load), so a second client or a larger prompt could fail.
- No quality evaluation beyond reading the output.

## How it was built and run

```sh
git clone --depth 1 https://github.com/robertkarl/UnbiasedStrata.git src   # at 84445bc
cd src && git submodule update --init --depth 1                             # llama.cpp db1f382
make qwen4 CUDA_ARCHS=86          # CUDA 13.3 nvcc on the host; the README says "CUDA 12.x" but 13.3 built cleanly
build-frontend/bin/unbiased-strata --engine strata-poly-qwen4 -m <shard 1 of the GGUF> --jinja --port 8092 -- \
    --max-context 131072 --kv q8_0 --lookup 0 --tail-skip 0 --defer-rank -1 --route-top 0 --threads 8 \
    --conversation-cache-mib 0
```

- The flags come from the project's `bench/correctness/qwen4-35b-a3b.md` (written for an RTX 4090 with
  `--max-context 18432`); only `--max-context` was changed. The README's own build line says
  `CUDA_ARCHS=89` (a 4090); 86 is this card. Build took about 20 minutes on 28 cores.
- It serves an OpenAI-style API (`/v1/chat/completions`, `/v1/models`) and reports llama.cpp-style `timings`.
- The model loaded in about 30 s from the page cache. A second shard (the PLE table) is found beside shard 1.
- No downloads happened at build or start (other than the submodule fetch).
- The project documents `UD-IQ4_XS` as its validated quant; `UD-Q4_K_XL` worked here, but its output was only
  eyeballed, not compared against a reference.

## Integration in Cortex

Built and deployed after the trial (image `unbiased-strata:84445bc`; openresty and model-cache recreated).

- `unbiased-strata/router.py` (stdlib Python) gives the engine the router API: `GET /v1/models`, `POST /models/load`,
  `/models/unload`, `GET /slots`, and a proxy keyed on the request's `model`. One `unbiased-strata` process per
  loaded model; unload returns after the process is gone. `models.ini` keys are the shim's, not llama-server's.
- `cortex.lua` `ROUTERS` has `unbiased_strata`; `nginx.conf` accepts the host in its internal `/__slots` and `/__models`
  locations (the `-llama-cpp` rule is for llama.cpp engines); `tools/test_coordinator.py` has a mock and a scenario (passes offline).
- Weights: the shared HF cache, read-only, offline. `tools/bench.sh fetch qwen-4-35b-a3b-q4-128k-strata` downloads them
  (the same `UD-Q4_K_XL` files llama-cpp uses; nothing extra if they are already cached). Other `bench.sh` commands refuse
  this backend: its tuning knobs are not the engine's.
- NVMe cache: `model-cache` polls the router and reads `--hf-repo` from the loaded entry's args, as for the others.
  `tools/model_cache.py` now also finds shards in Unsloth's quant folder (`snapshots/<rev>/UD-Q4_K_XL/`), which it could
  not before; that applies to llama-cpp's Qwen4 entries too. Restart it to pick this up (`docker compose up -d model-cache`).
- Entries: `qwen-4-35b-a3b-q4-128k-strata` (thinking off, temp 0.7) and `qwen-4-35b-a3b-q4-128k-strata-think` (thinking on, temp 1.0, as llama-cpp's `-think`).
  The think one was checked once: `reasoning_content` comes back separately from `content`. Its speed was not measured.
- Image: `docker compose --profile build build unbiased-strata-build` (pin `84445bc`, CUDA 13.3.1, sm_86).
- Not done: bench-style tuning of the engine's own settings (`--kv`, `--conversation-cache-mib`, threads, `--max-context`),
  prompt caching across turns (`--conversation-cache-mib 0` is the recipe's value and disables it; unmeasured for agent use).

### Verified through openresty `:8080` (single runs, same request files as above, `UD-Q4_K_XL`, 128K)

- A request for `qwen-4-35b-a3b-q4-128k-strata` made the coordinator switch `ollama -> unbiased_strata`
  (unloading `gemma3:12b`), the router started the engine, and the answer came back. `/v1/models` on `:8080` lists
  the entry (105 models) and `/availability` counts `unbiased_strata`.
- Short prompt, 4000 tokens: decode **72.0 tok/s** (1898 of 2742 drafts accepted). 99,031-token prompt, 4000 tokens:
  prefill **1206 tok/s**, decode **68.2 tok/s**. These are higher than the standalone runs above (61.4 / 1172 / 60.5);
  the cause is not known (the router passes the same engine flags; temperature 0 in both; no repeat runs).
- A request for `qwen-4-35b-a3b-q4-128k` (llama-cpp) afterwards logged `unload` in the router, left no engine
  process, and llama-cpp loaded and answered.
- model-cache logged the load (`load 1/3`, `SSD`): it reads `--hf-repo` from the router's status. It copies the files to
  `/opt/cortex-models` on the third load within 7 days (loads of the same file by llama-cpp count too). Observed: the third load
  promoted both shards, the snapshot links in the quant folder now point at the NVMe copies, and the next two loads
  (the think entry, twice) were logged `NVMe`. Whether the engine's reads came from the NVMe was not measured separately.
- Offline: `tools/test_coordinator.py` passes (a mock and a scenario for the new router).

## Next steps if pursued

1. Repeat each measurement 3 times and with the same sampling as the record (temperature 0.7, top-k 20,
   top-p 0.8), and with `--kv q4_0`, so the comparison isolates the engine.
2. Compare output against llama.cpp on a fixed prompt set (the README's "Bob-bench" is the author's own).
3. Check a long-context retrieval at 128K, not only speed.
4. Only then design the coordinator integration.

## Cleanup

remove the scratch build and clone directory (635 MB). The Strata Docker trial leftovers are listed in `strata-trial.md`.
