# Betelgeuse as a Cortex router: what was tried, what was found, how to rebuild it

Betelgeuse (`Betelgeuse-AI/Betelgeuse`, MIT) is a llama.cpp fork for MoE models on one 12 GB card:
routed experts are paged into a bounded VRAM pool, and the KV cache can live in host RAM as NVFP4.
Its server, `bel-server`, is llama.cpp's router server with extra flags, so it fits Cortex as one more
router (`AGENTS.md`, "Adding a llama.cpp router").

**Status (2026-12-21): tried, measured once, then removed from Cortex.** Qwen4 ran end to end through
openresty at 128K. The speed gain over the existing llama.cpp router was small and confounded (below),
and the integration is not worth keeping until `bench.sh` can drive it. This page holds everything
needed to put it back. Nothing here was committed; the removal restored the tree to the pre-Betelgeuse
state.

## Result

Hardware: RTX 3060 12 GB, 125 GB RAM. Betelgeuse v0.10.1 (commit `14e996a`), model
`unsloth/Qwen4-35B-A3B-GGUF` quant `UD-IQ4_XS` (20.5 GB + 11.5 GB), 128K context, the project's
`reference` launch profile (settings below). Every number is one run, none repeated.

| | Betelgeuse | existing llama-cpp router |
|---|---|---|
| quant | UD-IQ4_XS | UD-Q4_K_XL (record `qwen-4-35b-a3b-q4-128k`) |
| prefill, long prompt | 1020 tok/s (99,031 tokens) | 1101 tok/s (92,344 tokens) |
| decode, short prompt, 4000 tokens | 43.0 tok/s | 33.4 tok/s |
| decode with ~99K tokens already in context | 25.2 tok/s | not measured |
| peak VRAM / RAM during the run | 11.3 GB / 41 GB | |

- The decode gain (+29%) is confounded: the quants differ (IQ4_XS is the smaller file, and decode on
  a memory-bound MoE speeds up with smaller weights). A same-quant llama.cpp run was **not** done.
- The README's headline (~72 tok/s) is the project's `ordinary` research profile at short context:
  its own table gives 72 tok/s at 4K, 57 at 32K, 39 at 64K and 31 at 128K. It needs an expert-layout
  file (`BEL_EXPERT_LAYOUT`, 10240 bytes) produced from a calibration trace on the author's machine,
  plus a research branch build; neither is in the v0.10.1 tag. It was **not** reproduced here.
- Settings used (all from the project's `reference` profile; none tuned or measured here, `kv-host-mib`
  scaled by this repo's author from the project's "2880 MiB at 512K"): `moe-cache-mib 2048`,
  `kv-host-mib 1024`, `kv-hot-mib 64`, `n-cpu-moe 25`, batch/ubatch 512, `-ctk/-ctv nvfp4`,
  `load-mode none`, `override-tensor per_layer_token_embd.weight=CPU`.
- First load plus first reply of a 28-token prompt took 10.9 s (model files on NVMe).

## Findings that cost time (read before rebuilding)

1. **Toolchain must be CUDA 13.3.1 exactly.** The tiled-QSA kernels (needed by host-backed KV) compile
   only `#if CUB_VERSION == 300304` (`ggml/src/ggml-cuda/lightning-indexer.cu`). Measured CUB:
   CUDA 13.0.1 = 300001, 13.3.0 = 300303, 13.3.1 = 300304. On any other toolkit the build succeeds and
   the context fails at load with `BEL_QSA_HOST_MIB requires a CUDA backend with tiled QSA support`
   (raised in `src/models/qwen4exp.cpp`). Setting `kv-placement = gpu-resident` or dropping
   `kv-host-mib` does not avoid it. Base image: `nvidia/cuda:13.3.1-devel-ubuntu24.04`. Host driver
   was 610 (the project's release notes say 610.43).
2. **`liburing`** is linked unconditionally: `liburing-dev` in the builder, `liburing2` at runtime.
3. **`libnccl.so.2`** is needed at runtime even with one GPU: copy `libnccl.so*` from the builder
   (as `llama-cpp/Dockerfile` does).
4. **No `slot-save-path` without a tmpfs.** `slot-save-path = /slot-cache` makes every child exit with
   `not a directory: /slot-cache` when the router has no `/slot-cache` mount. This router had no slot
   cache (not checked whether the build writes context checkpoints into slot files).
5. **`kv-placement` defaults to `host`** whenever the KV type is nvfp4. `--kv-host-mib` only sizes it.
6. **Single-file mounts go stale.** `sed -i` and most editors replace the file; a running container
   keeps the old inode. openresty then kept routing from an old `models.ini` (it only knew the 32K
   entry), sent a request for the new name to the default router, and the coordinator waited its full
   300 s slot-cache timeout. Edit the ini in place (`python`'s `open(p,'w')`, or `cat >`) or recreate
   the container. A **new** mount needs `docker compose up -d openresty` (recreate), not `restart`.
7. **A router restart unloads the model; a coordinator switch to another model also evicts it.** Any
   user request for another model unloads Betelgeuse's resident model, as designed.
8. `bel-server --version` fails outside the NVIDIA runtime (`libcuda.so.1`); that is expected, not a
   broken image.

## Rebuild, A to Z

Everything below is what was in the tree. Replace nothing except the host model directory.

### 1. `betelgeuse-llama-cpp/Dockerfile`

```dockerfile
# Betelgeuse (a llama.cpp fork: host-backed expert pool and NVFP4 KV cache for
# a 12 GB card). Its own Dockerfile: it needs CUDA 13 and builds `bel-server`,
# not `llama-server`. Pinned by commit; compose.yml holds the pin.
# CUDA 13.3.1 is required: the tiled QSA kernels compile only when CUB_VERSION is
# 300304 (13.3.0 has 300303); on an older toolkit the engine fails at context creation.
FROM nvidia/cuda:13.3.1-devel-ubuntu24.04 AS builder
ARG BUILD_JOBS=6
ARG BEL_REPO=https://github.com/Betelgeuse-AI/Betelgeuse.git
ARG BEL_COMMIT
ARG CUDA_ARCH=86
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
        git cmake build-essential libcurl4-openssl-dev libssl-dev liburing-dev ca-certificates \
    && rm -rf /var/lib/apt/lists/*
RUN set -e; test -n "${BEL_COMMIT}" || { echo "BEL_COMMIT is required" >&2; exit 1; }; \
    git init /src && cd /src && git remote add origin "${BEL_REPO}" \
    && git fetch --depth 1 origin "${BEL_COMMIT}" && git checkout --detach FETCH_HEAD
WORKDIR /src
RUN ln -sf /usr/local/cuda/lib64/stubs/libcuda.so /usr/local/cuda/lib64/stubs/libcuda.so.1
ENV LD_LIBRARY_PATH=/usr/local/cuda/lib64/stubs:/usr/local/cuda/lib64
RUN cmake -S . -B build -DCMAKE_BUILD_TYPE=Release \
        -DGGML_CUDA=ON -DGGML_CUDA_FA=ON -DGGML_CUDA_GRAPHS=ON \
        -DGGML_CUDA_ARCHITECTURES=${CUDA_ARCH} -DCMAKE_CUDA_ARCHITECTURES=${CUDA_ARCH} \
        -DGGML_NATIVE=OFF -DLLAMA_BUILD_INKLING2_ENGINE=ON -DLLAMA_BUILD_SERVER=ON \
        -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF \
        -DLLAMA_USE_PREBUILT_UI=OFF -DLLAMA_BUILD_UI=OFF \
        -DCMAKE_EXE_LINKER_FLAGS="-L/usr/local/cuda/lib64/stubs -Wl,-rpath,/usr/local/cuda/lib64" \
    && cmake --build build --target bel-server -j${BUILD_JOBS}

FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
        libcurl4 libgomp1 liburing2 ca-certificates && rm -rf /var/lib/apt/lists/*
COPY --from=builder /src/build/bin/ /usr/local/lib/
COPY --from=builder /usr/local/cuda/lib64/libcudart.so* /usr/local/cuda/lib64/libcublas.so* \
     /usr/local/cuda/lib64/libcublasLt.so* /usr/local/lib/
COPY --from=builder /usr/lib/x86_64-linux-gnu/libnccl.so* /usr/local/lib/
COPY --from=builder /src/build/bin/bel-server /usr/local/bin/bel-server
RUN ldconfig && mkdir -p /root/.cache/huggingface/hub
EXPOSE 8080
ENTRYPOINT ["bel-server"]
```

Build cost: about 10 to 12 minutes on 20 jobs, CPU only; it does not touch the GPU, but it competes with
a running benchmark for CPU. Source pin: tag `v0.10.1` = commit
`14e996ab6dde304e9228ff833fc5872c849b9687`. The latest GitHub *release* was v0.10.0; v0.10.1 is a tag
without a release (its release notes are what the README describes).

### 2. `compose.yml`

Two services, inserted before `ollama:`, and one line in openresty's volumes.

```yaml
  betelgeuse-llama-build:
    # docker compose --profile build build betelgeuse-llama-build
    profiles: ["build"]
    build:
      context: ./betelgeuse-llama-cpp
      dockerfile: Dockerfile
      args:
        BUILD_JOBS: "20"
        BEL_COMMIT: "14e996ab6dde304e9228ff833fc5872c849b9687"
      tags:
        - "betelgeuse-llama-cpp:v0.10.1"
    image: betelgeuse-llama-cpp:latest

  betelgeuse-llama-cpp:
    runtime: nvidia
    restart: unless-stopped
    image: betelgeuse-llama-cpp:latest
    pull_policy: never
    networks:
      - cortex_network
    volumes:
      - ./betelgeuse-llama-cpp/models.ini:/models.ini
      # Phase-1 integration should drop this and use the shared HF cache instead
      - ${BETELGEUSE_MODEL_DIR:-/opt/betelgeuse-models}:/betelgeuse-models:ro
    environment:
      - NVIDIA_VISIBLE_DEVICES=all
    ulimits:
      memlock: {soft: -1, hard: -1}
      core: {soft: 0, hard: 0}
    command: ["--models-preset", "/models.ini", "--port", "8080", "--host", "0.0.0.0"]
```

openresty volumes, next to the inkling line:

```yaml
      - ./betelgeuse-llama-cpp/models.ini:/etc/nginx/betelgeuse-models.ini:ro
```

### 3. `openresty/cortex.lua`

One entry at the end of `M.ROUTERS` (no `slot_cache`: the build was not checked for checkpoints in slot
files; look for `restored from a slot file` in its server library before enabling):

```lua
    -- Betelgeuse (llama.cpp fork: MoE expert paging, host-backed NVFP4 KV)
    { key = "betelgeuse_llama_cpp", host = "betelgeuse-llama-cpp",
      ini = "/etc/nginx/betelgeuse-models.ini" },
```

### 4. `betelgeuse-llama-cpp/models.ini`

```ini
[*]
ngl              = 99
flash-attn       = on
cache-type-k     = nvfp4
cache-type-v     = nvfp4
threads          = 6
load-mode        = none
cache-ram        = 0
no-warmup        = true
fit              = off
n-cpu-moe        = 25
moe-cache-cpu-share = 0
parallel         = 1
offline          = true
jinja            = true

[qwen-4-35b-a3b-bel-128k]
model            = /betelgeuse-models/Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf
ple              = /betelgeuse-models/Qwen4-35B-A3B-UD-IQ4_XS-00002-of-00002.gguf
ctx-size         = 131072
batch-size       = 512
ubatch-size      = 512
moe-cache-mib    = 2048
override-tensor  = per_layer_token_embd.weight=CPU
kv-host-mib      = 1024
kv-hot-mib       = 64
```

The second shard is **not** found automatically: Betelgeuse takes it as `--ple <file>` (ini key `ple`).
All values: provenance above, unmeasured here.

### 5. Model files

Qwen4 `UD-IQ4_XS` from `unsloth/Qwen4-35B-A3B-GGUF`, folder `UD-IQ4_XS/`, two shards, 32 GB in all, onto
the NVMe. A throwaway container did it (the HF cache layout was not used):

```sh
docker run --rm --init -v /opt/betelgeuse-models:/out python:3.12-slim sh -c \
  'pip install -q huggingface_hub && python -c "from huggingface_hub import snapshot_download as d; \
   d(\"unsloth/Qwen4-35B-A3B-GGUF\", allow_patterns=[\"UD-IQ4_XS/*\"], local_dir=\"/out\")"'
mv /opt/betelgeuse-models/UD-IQ4_XS/*.gguf /opt/betelgeuse-models/ && rmdir /opt/betelgeuse-models/UD-IQ4_XS
```

It took about 12 minutes. The files are checked by size only (20,516,282,464 and 11,520,258,240 bytes).

### 6. Start

```sh
docker compose --profile build build betelgeuse-llama-build   # CPU only
docker compose up -d betelgeuse-llama-cpp                      # loads no model
docker compose up -d openresty                                 # RECREATE: new mount; interrupts users
```

Check before any request: `docker exec cortex-openresty-1 grep '^\[qwen' /etc/nginx/betelgeuse-models.ini`
shows the entry, and `curl localhost:8080/v1/models` lists `qwen-4-35b-a3b-bel-128k`. The first request
loads the model on the GPU and evicts whatever is resident, so ask first (`AGENTS.md`, rules).

### 7. Watch a load

```sh
docker logs -f cortex-betelgeuse-llama-cpp-1 | grep -E 'bel config| E |OOM|cudaMalloc|exited'
```

A good start prints `bel config: ctx=131072 kv=nvfp4/nvfp4 placement=host host_mib=1024 hot_mib=64 …`.
Measurement script used: a ~300 KB text prompt (about 99K tokens) with `max_tokens 4000`,
`cache_prompt false`, `ignore_eos true`, `chat_template_kwargs {"enable_thinking": false}`, plus a
short-prompt 4000-token run for decode; read `timings.prompt_per_second` and `predicted_per_second`.

## The web interface and the terminal monitor (**not working, root cause known, fix not verified**)

- The dashboard is `GET /betelgeuse` on `bel-server`; it polls `/betelgeuse/telemetry` and
  `/betelgeuse/telemetry/profile`. The terminal monitor is a separate binary, `bel-monitor`
  (`tools/monitor`, CMake target `bel-monitor`), which attaches to running servers.
- **The image does not contain `bel-monitor`**: the Dockerfile builds only `--target bel-server`. Add
  `bel-monitor` to the target list and `COPY` it into the runtime stage to get it.
- **Through openresty `:8080` the dashboard does not reach Betelgeuse.** openresty sends a GET that names
  no model to the default router (`llama-cpp`). So `/betelgeuse` needs either a published port on the
  `betelgeuse-llama-cpp` service, or an openresty route.
- **Even directly against the router the page showed everything as "Unavailable" with
  `Telemetry request failed · HTTP 400`.** In router mode the model runs as a child process on its own
  random localhost port (`--port 0`); the router's model-specific endpoints want `?model=<name>` and the
  dashboard does not send it. Not tested: whether `/betelgeuse/telemetry?model=…` through the router
  works while a model is loaded.
- What did work, in a limited check: with a model loaded, the child's `/betelgeuse` returned 200 and
  its `/slots` returned 200 (`/metrics` returned 501). Reaching the child required a socat container
  sharing the router's network namespace (`docker run --network container:<router> … socat
  TCP-LISTEN:8082 TCP:127.0.0.1:<child port>`) and a second socat container publishing a localhost-only
  host port onto it. The child port is new at every load (read it from `/proc/net/tcp` in the router
  container), so this needs a script, and it exposes an unauthenticated server: bind to localhost and
  tunnel. The page was **not** confirmed to render live telemetry through that path.
- Likely better fixes to evaluate: make the router child listen on a fixed port; or test whether the
  dashboard works when its URL carries `?model=`; or run a plain `bel-server -m …` (no router mode) as
  its own service for the one model, which also has a fixed port.

## Making `bench.sh` work with it (the reason to bring it back)

`bench.sh` (`tools/bench.sh`, ~7,300 lines; not read in full) tunes `batch-size`/`ubatch-size`, MTP and
saturation checks for `llama-server` routers. Betelgeuse speaks the same router API (`/models/load`,
`/models/unload`, `/v1/models`, `/slots`), so the mechanics likely carry over.

**Phase 1: make it a normal benched router.**
- Add `betelgeuse-llama-cpp` to `BENCH_BACKENDS` (`tools/bench.sh:64` and the usage line ~7325),
  `BACKENDS` in `tools/gen_metrics.sh` (line 15, and the backend sentence ~152), the `CORTEX_ROUTERS`
  default in `tools/model_cache.py`, and `EXTRA` plus a scenario in `tools/test_coordinator.py`
  (a mock for the new router). `AGENTS.md`, "Adding a llama.cpp router", lists the rest.
- Use the shared HF cache instead of `/opt/betelgeuse-models`: ini `hf = unsloth/Qwen4-35B-A3B-GGUF:UD-IQ4_XS`
  and let `bench.sh fetch` (`fetch_weights`, `tools/bench.sh:2221`; `tools/hf_fetch.sh` pins to the
  cached commit) download it. Open problem: the second shard must be passed as `ple =` with a path, and
  the snapshot path contains the commit hash; `fetch` would have to write it into the ini (or the ini
  would need `ple` to accept a repo-relative name; check `common/arg.cpp` for `--ple`/`--shard`).
  Whether `hf =` resolves offline for this fork's split-shard layout is untested.
- Keep the safety gates from `AGENTS.md` (OOM read from the log, CPU-placement check, real long
  decode); Betelgeuse's own log lines differ (`bel config:`), so the OOM grep list needs checking.
- Re-bench against the **same quant** in the llama.cpp router to separate engine from quant.

**Phase 2: tune what actually moves Betelgeuse's speed.** `bench.sh` only knows batch/ubatch/MTP. For
Betelgeuse the axes are `moe-cache-mib` (expert pool), `kv-host-mib`/`kv-hot-mib`, `n-cpu-moe`,
`override-tensor` and the prefill options (`prefill-min-tokens`, `prefill-ubatch`). They interact with
VRAM, so each needs the same OOM and CPU-placement gates. This is a large design item: write it as a
work order for the `engineer` agent (`tracker/`), not a one-pass change.

## Removing it again (what was done on 2026-12-21)

1. `docker stop bel-dash-proxy bel-child-bridge` (the throwaway proxies, if running).
2. `docker compose stop betelgeuse-llama-cpp && docker compose rm -f betelgeuse-llama-cpp`.
3. Revert `compose.yml` and `openresty/cortex.lua` (`git checkout -- compose.yml openresty/cortex.lua`
   when they hold only the Betelgeuse edits), delete `betelgeuse-llama-cpp/`.
4. `docker compose up -d openresty` to recreate it without the mount and route.
5. `docker rmi betelgeuse-llama-cpp:latest betelgeuse-llama-cpp:v0.10.1` (rebuild: about 12 minutes).
6. The 32 GB of weights in `/opt/betelgeuse-models` are separate from all of the above.

## Not done

Inkling 2 Mini natively (the README says it runs from the original safetensors, Linux SM86 only; the
sidecars are Hugging Face repos under `Betelgeuse-AI`); the project's faster `ordinary` profile; a
same-quant llama.cpp comparison; `bench.sh`, metrics, coordinator test and slot-cache support.
