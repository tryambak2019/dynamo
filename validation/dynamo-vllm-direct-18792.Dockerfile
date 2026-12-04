# syntax=docker/dockerfile:1.7
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

ARG VLLM_OVERLAY_IMAGE
ARG DYNAMO_WHEEL_IMAGE=scratch

# Compile only Dynamo's Python/Rust runtime wheel. CUDA, NIXL, UCX, vLLM and
# all unchanged Dynamo runtime dependencies come from the persisted vLLM
# overlay image, which itself is based on a published Dynamo runtime.
FROM ${VLLM_OVERLAY_IMAGE} AS dynamo-wheel-builder
USER root

ARG DYNAMO_REVISION
ARG VLLM_REVISION
ENV DEBIAN_FRONTEND=noninteractive \
    RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    CARGO_TARGET_DIR=/opt/dynamo-target \
    PATH=/usr/local/cargo/bin:/opt/uv/bin:${PATH} \
    PYO3_PYTHON=python3

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        build-essential clang cmake curl libclang-dev libssl-dev \
        pkg-config protobuf-compiler \
    && rm -rf /var/lib/apt/lists/*

RUN curl --proto '=https' --tlsv1.2 -fsSL https://sh.rustup.rs \
      | sh -s -- -y --profile minimal --default-toolchain none \
    && rustup toolchain install 1.96.1 --profile minimal \
    && rustup default 1.96.1 \
    && uv pip install --system 'maturin[patchelf]>=1.0,<2.0'

WORKDIR /opt/dynamo-source
COPY . .

RUN test "$(sed -n 's/^DYNAMO_REVISION=//p' lib/direct-validation-build.env)" = "${DYNAMO_REVISION}" \
    && test "$(sed -n 's/^VLLM_REVISION=//p' lib/direct-validation-build.env)" = "${VLLM_REVISION}" \
    && cargo metadata --locked --format-version 1 \
         --manifest-path lib/bindings/python/Cargo.toml \
         > /tmp/dynamo-metadata.json \
    && jq -e '.packages[] | select(.name == "vllm-proto" and .version == "0.8.0")' \
         /tmp/dynamo-metadata.json >/dev/null

RUN --mount=type=cache,target=/usr/local/cargo/registry,sharing=locked \
    --mount=type=cache,target=/usr/local/cargo/git,sharing=locked \
    --mount=type=cache,target=/opt/dynamo-target,sharing=locked \
    cd lib/bindings/python \
    && maturin build --release --locked --auditwheel skip \
         --features 'kv-indexer,slot-tracker,select-service,mm-routing,ais-forward-pass,request-trace-s3,nvtx' \
         --out /opt/dynamo-wheels \
    && test "$(find /opt/dynamo-wheels -maxdepth 1 -name 'ai_dynamo_runtime-*.whl' | wc -l)" = 1 \
    && cd /opt/dynamo-wheels \
    && sha256sum ai_dynamo_runtime-*.whl \
         > ai-dynamo-runtime.sha256

# Push this target separately. A runner recycle after this point can resume from
# the immutable wheel image without recompiling Dynamo or vLLM.
FROM scratch AS dynamo-wheel-artifact
COPY --from=dynamo-wheel-builder /opt/dynamo-wheels /wheels

FROM ${DYNAMO_WHEEL_IMAGE} AS dynamo-wheel-source

FROM ${VLLM_OVERLAY_IMAGE} AS validation-appliance
USER root

ARG DYNAMO_REVISION
ARG DYNAMO_PARENT_REVISION
ARG DYNAMO_SOURCE_ARCHIVE_SHA256
ARG DYNAMO_BASE_IMAGE
ARG DYNAMO_BASE_REVISION
ARG VLLM_REVISION
ARG VLLM_OVERLAY_DIGEST
ARG DYNAMO_WHEEL_DIGEST

COPY --from=dynamo-wheel-source /wheels /tmp/dynamo-wheels
COPY lib/direct-validation-build.env /workspace/lib/direct-validation-build.env

RUN set -eux; \
    cd /tmp/dynamo-wheels; \
    sha256sum -c ai-dynamo-runtime.sha256; \
    wheel="$(find . -maxdepth 1 -name 'ai_dynamo_runtime-*.whl' -print -quit)"; \
    test -n "${wheel}"; \
    uv pip install --system --no-deps --reinstall "${wheel}"; \
    cd /; \
    rm -rf /tmp/dynamo-wheels; \
    grep -qx "DYNAMO_REVISION=${DYNAMO_REVISION}" /workspace/lib/direct-validation-build.env; \
    grep -qx "VLLM_REVISION=${VLLM_REVISION}" /workspace/lib/direct-validation-build.env; \
    python3 -c 'import dynamo._core; import dynamo.frontend'; \
    python3 -m dynamo.frontend --help >/tmp/dynamo-frontend-help.txt; \
    grep -q -- '--direct-backend' /tmp/dynamo-frontend-help.txt; \
    vllm-rs --version

ENV DYNAMO_VALIDATION_REVISION=${DYNAMO_REVISION}
LABEL org.opencontainers.image.title="Dynamo vLLM direct-mode issue 18792 validation appliance" \
      org.opencontainers.image.description="Layered exact Dynamo and vLLM candidates for direct disaggregated serving validation" \
      org.opencontainers.image.revision="${DYNAMO_REVISION}" \
      org.opencontainers.image.source="https://github.com/tryambak2019/dynamo" \
      ai.dynamo.parent.revision="${DYNAMO_PARENT_REVISION}" \
      ai.dynamo.source.archive.sha256="${DYNAMO_SOURCE_ARCHIVE_SHA256}" \
      ai.dynamo.base.image="${DYNAMO_BASE_IMAGE}" \
      ai.dynamo.base.revision="${DYNAMO_BASE_REVISION}" \
      ai.dynamo.wheel.digest="${DYNAMO_WHEEL_DIGEST}" \
      ai.vllm.revision="${VLLM_REVISION}" \
      ai.vllm.overlay.digest="${VLLM_OVERLAY_DIGEST}"

USER dynamo
