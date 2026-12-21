# UnbiasedStrata (robertkarl/UnbiasedStrata): the Qwen4 CUDA engine plus its llama.cpp-based front end,
# and router.py, which gives them the router API the coordinator speaks. Pins live in compose.yml.
#   docker compose --profile build build unbiased-strata-build
# CUDA 13.3.1 is what the trial built and ran with (the project's README says 12.x; 13.3 built cleanly).
ARG CUDA_VERSION=13.3.1

FROM nvidia/cuda:${CUDA_VERSION}-devel-ubuntu24.04 AS builder
ARG UNBIASED_COMMIT
ARG CUDA_ARCH=86
ARG BUILD_JOBS=16
RUN apt-get update && apt-get install -y --no-install-recommends \
        git ca-certificates cmake make g++ pkg-config python3 libzstd-dev libssl-dev libcurl4-openssl-dev \
    && rm -rf /var/lib/apt/lists/*
RUN test -n "$UNBIASED_COMMIT" \
    && git clone https://github.com/robertkarl/UnbiasedStrata.git /src \
    && git -C /src checkout "$UNBIASED_COMMIT" \
    && git -C /src submodule update --init --depth 1
WORKDIR /src
# libcuda is the host driver's; link against the toolkit's stub
ENV LIBRARY_PATH=/usr/local/cuda/lib64/stubs LD_LIBRARY_PATH=/usr/local/cuda/lib64/stubs
RUN make qwen4 CUDA_ARCHS=${CUDA_ARCH} JOBS=${BUILD_JOBS} \
    && ls -l build-frontend/bin/unbiased-strata build-frontend/bin/strata-poly-qwen4

FROM nvidia/cuda:${CUDA_VERSION}-runtime-ubuntu24.04
RUN apt-get update && apt-get install -y --no-install-recommends python3 libgomp1 libzstd1 \
    && rm -rf /var/lib/apt/lists/*
COPY --from=builder /src/build-frontend/bin/unbiased-strata /src/build-frontend/bin/strata-poly-qwen4 /opt/strata/bin/
COPY router.py /opt/strata/router.py
ENV NVIDIA_DRIVER_CAPABILITIES=compute,utility HF_HUB=/root/.cache/huggingface/hub
EXPOSE 8080
ENTRYPOINT ["python3", "-u", "/opt/strata/router.py"]
