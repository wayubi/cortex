# Strata trial (Qwen4-35B-A3B, 128K): blocked at engine load

Strata (`niko1221/strata`, MIT, C++ engine plus app) was tried as a possible alternative to llama.cpp for
Qwen4-35B-A3B at 128K context on the RTX 3060 12 GB. **No performance number was obtained**: the engine
stops while loading the model, on every attempt. Nothing was committed to Cortex and no Cortex service was
changed; the trial ran as a standalone container beside it.

Status: dropped for now (owner decision); the fork `robertkarl/UnbiasedStrata` is the next thing to try.

## What was run

- Image `ghcr.io/niko1221/strata:latest-cuda13` (`strata 0.2.36`, engine 0.1.84), then `latest-cuda12`.
  Prebuilt images exist for NVIDIA/AMD/Intel; no build was needed.
- Weights: the Unsloth `UD-Q4_K_XL` shards already in the llama.cpp HF cache (mounted read-only), the same
  quant as the llama.cpp record `qwen-4-35b-a3b-q4-128k`, so the comparison would have been same-quant.
- Settings: `CONTEXT=128k VISION=off PARALLEL=1`, MTP sidecar on (the default; the llama.cpp entry also
  uses `draft-mtp`). Host driver 610.57.04.
- Before the run, the resident llama.cpp model was unloaded with `POST /models/unload` straight to the router
  (not through openresty); it reloads on the next request.

## Findings

1. **The family name is not what the docs suggest.** `FAMILY=unsloth` is Unsloth's quants of Qwen3.8-Flash-Next
   and fails during setup ("Preparing Qwen3.8-Flash-Next ..."). Qwen4 is `FAMILY=qwen4-35b-a3b`
   (found with `strata launch --plan --family <name> --model ud-q4_k_xl --model-path <dir>`; `--plan` changes nothing).
   `MODEL_PATH` must be the folder holding the shards, resolved through the HF cache's symlinks (mount the whole
   `models--...` directory, point `MODEL_PATH` at `snapshots/<rev>/UD-Q4_K_XL`).
2. **Setup works.** It checks the 36 GB of shards (about 8 minutes, nothing downloaded for the model), converts
   the dense half once and writes 25 GB under `/data` (`/opt/strata-test-data` here).
3. **Load fails, every time:** `strata generate: native embedding: cannot pin 272 MiB: unknown error, nor place
   it in VRAM`, preceded by `PCIe probe failed -> pcie_frac default 0.55`. The VRAM stays empty. It repeated
   on: cuda13 image; cuda13 plus `--cap-add IPC_LOCK --ipc=host`; cuda12 image plus `--cap-add IPC_LOCK`
   (all with `--ulimit memlock=-1:-1`). Host RAM was not the cause (100 GiB available per the engine's own guard).
   Cause not found. Not tried: `--privileged`, a non-container run (`strata launch` on the host), other
   `STRATA_*` pinning settings, or an older driver. The failing call is a host-memory pin or CUDA probe,
   so a container/driver interaction is more likely than a model problem, but that is a guess.
4. The engine's own log is `/data/state/strata/launch/docker.engine.log`.

## Not integrated

Strata is not a llama.cpp router, so it would need the "another kind of backend" work in `AGENTS.md`
(coordinator `HOST`/`TARGET`/`BACKENDS`, an unload call, a mock) and a `bench.sh` backend; none of that was
started. Its README claims (for example 100 tok/s on three V100s at 32K, 31 tok/s class numbers elsewhere)
come from the project and were not reproduced here.

## To retry

Run `strata launch` on the host instead of in Docker (the installer is `install.sh` from the project's
release page; read it before running), or try `--privileged`. If the pin error goes away, measure with the same
shape as the llama.cpp record (about 92K-token prefill, then 4000 decode tokens) and compare against
`llama-cpp/models/qwen-4-35b-a3b-q4-128k.json` (decode 33.4 tok/s, prefill 1100 tok/s at 92K).

## Cleanup

`docker rm -f strata-test`; `rm -rf /opt/strata-test-data` (25 GB); `docker rmi ghcr.io/niko1221/strata:latest-cuda13
ghcr.io/niko1221/strata:latest-cuda12` (about 11 GB).
