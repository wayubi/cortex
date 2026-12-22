# PolyStrata (simplexai-labs/PolyStrata): the strata-poly engine and its Python server, plus router.py, which
# gives them the router API the coordinator speaks. Pins live in compose.yml.
#   docker compose --profile build build poly-strata-build
ARG CUDA_VERSION=13.3.1

FROM nvidia/cuda:${CUDA_VERSION}-devel-ubuntu24.04 AS builder
ARG POLYSTRATA_COMMIT
ARG CUDA_ARCH=86
ARG BUILD_JOBS=16
RUN apt-get update && apt-get install -y --no-install-recommends \
        git ca-certificates build-essential python3 python3-venv \
    && rm -rf /var/lib/apt/lists/*
RUN test -n "$POLYSTRATA_COMMIT" \
    && git init -q /src \
    && git -C /src fetch -q --depth 1 https://github.com/simplexai-labs/PolyStrata.git "$POLYSTRATA_COMMIT" \
    && git -C /src checkout -q FETCH_HEAD
WORKDIR /src
RUN python3 -m venv /venv && /venv/bin/pip install --no-cache-dir -r terminal/requirements-build.txt
# ggml is vendored under engine/third_party. Native CPU code: the image is built on the machine that runs it.
RUN /venv/bin/cmake -G Ninja -S engine -B build -DCMAKE_MAKE_PROGRAM=/venv/bin/ninja -DCMAKE_BUILD_TYPE=Release \
        -DSTRATA_ENABLE_CUDA=ON -DSTRATA_BUILD_TESTS=OFF -DSTRATA_NATIVE_EXPERTS=ON -DSTRATA_PORTABLE=OFF \
        -DSTRATA_Q6K_EXPERTS=ON "-DCMAKE_CUDA_ARCHITECTURES=${CUDA_ARCH}-real;${CUDA_ARCH}-virtual" \
    && /venv/bin/cmake --build build --target strata-poly -j "${BUILD_JOBS}" \
    && mkdir -p /out && cp "$(find build -name strata-poly -type f -perm -u+x | head -1)" /out/

FROM nvidia/cuda:${CUDA_VERSION}-runtime-ubuntu24.04
RUN apt-get update && apt-get install -y --no-install-recommends python3 python3-venv libgomp1 libatomic1 \
    && rm -rf /var/lib/apt/lists/*
COPY --from=builder /src/terminal /opt/poly/terminal
RUN python3 -m venv /opt/poly/venv && /opt/poly/venv/bin/pip install --no-cache-dir -r /opt/poly/terminal/requirements.txt
COPY --from=builder /out/strata-poly /opt/poly/bin/strata-poly
COPY router.py /opt/poly/router.py
ENV NVIDIA_DRIVER_CAPABILITIES=compute,utility HF_HUB=/root/.cache/huggingface/hub HF_HUB_OFFLINE=1
EXPOSE 8080
ENTRYPOINT ["/opt/poly/venv/bin/python", "-u", "/opt/poly/router.py"]
