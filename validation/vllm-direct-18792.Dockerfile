# syntax=docker/dockerfile:1.7
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

ARG VLLM_BASE_IMAGE=nvcr.io/nvidia/ai-dynamo/vllm-runtime-nightly@sha256:62a378b624f704b3dc97c927644eb9e5148312261387710c82687eaadb59808e

# Reuse the published Dynamo vLLM runtime, including its CUDA, NIXL, UCX and
# Python dependency stack. Build only the exact candidate package and Rust
# frontend that differ from that immutable base.
FROM ${VLLM_BASE_IMAGE} AS vllm-rust-builder
USER root
ARG VLLM_REVISION
ARG VLLM_PARENT_REVISION
ARG VLLM_WHEEL_VARIANT=cu132
ARG VLLM_BUILD_VERSION
ENV DEBIAN_FRONTEND=noninteractive \
    VLLM_USE_PRECOMPILED=1 \
    VLLM_PRECOMPILED_WHEEL_COMMIT=${VLLM_PARENT_REVISION} \
    VLLM_PRECOMPILED_WHEEL_VARIANT=${VLLM_WHEEL_VARIANT}
ENV VLLM_RS_BUILD_VERSION=${VLLM_BUILD_VERSION} \
    SETUPTOOLS_SCM_PRETEND_VERSION=${VLLM_BUILD_VERSION}

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        build-essential curl git make perl pkg-config protobuf-compiler libssl-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /opt/vllm-source
COPY . .

# Build the candidate Python package with the exact parent commit's published
# native wheel. This avoids mixing current-main Python with v0.34 release
# extensions; setup.py's precompiled-wheel path extracts the parent artifacts.
RUN --mount=type=cache,target=/opt/uv/cache,sharing=locked \
    uv pip install --target /opt/vllm-candidate --no-deps . \
    && test -d /opt/vllm-candidate/vllm

RUN uv pip install --system -r requirements/build/rust.txt
RUN --mount=type=cache,target=/root/.cargo/registry,sharing=locked \
    --mount=type=cache,target=/root/.cargo/git,sharing=locked \
    bash tools/build_rust.sh \
    && test -x vllm/vllm-rs \
    && sha256sum vllm/vllm-rs > /tmp/vllm-rs.sha256

FROM ${VLLM_BASE_IMAGE} AS vllm-role-overlay
USER root
ARG VLLM_REVISION
ARG VLLM_PARENT_REVISION
ARG VLLM_BUILD_VERSION
ARG VLLM_SOURCE_ARCHIVE_SHA256
ARG VLLM_BASE_IMAGE_DIGEST
ARG VLLM_PARENT_WHEEL_METADATA_SHA256

COPY --from=vllm-rust-builder /opt/vllm-source/vllm/vllm-rs /opt/validation/vllm-rs
COPY --from=vllm-rust-builder /tmp/vllm-rs.sha256 /opt/validation/vllm-rs.sha256
COPY --from=vllm-rust-builder /opt/vllm-candidate /opt/vllm-candidate

RUN set -eux; \
    package_dir="$(python3 -c 'import pathlib,vllm; print(pathlib.Path(vllm.__file__).resolve().parent)')"; \
    site_dir="$(python3 -c 'import site; print(site.getsitepackages()[0])')"; \
    cp -a /opt/vllm-candidate/vllm/. "${package_dir}/"; \
    rm -rf "${site_dir}"/vllm-*.dist-info; \
    cp -a /opt/vllm-candidate/vllm-*.dist-info "${site_dir}/"; \
    install -m 0755 /opt/validation/vllm-rs "${package_dir}/vllm-rs"; \
    ln -sf "${package_dir}/vllm-rs" /usr/local/bin/vllm-rs; \
    vllm-rs --version; \
    python3 -c 'import importlib.metadata, pathlib, vllm; print(importlib.metadata.version("vllm")); print(pathlib.Path(vllm.__file__).resolve())'; \
    python3 -m compileall -q "${package_dir}/v1/engine"; \
    printf '%s\n' \
      "VLLM_REVISION=${VLLM_REVISION}" \
      "VLLM_PARENT_REVISION=${VLLM_PARENT_REVISION}" \
      "VLLM_BUILD_VERSION=${VLLM_BUILD_VERSION}" \
      "VLLM_SOURCE_ARCHIVE_SHA256=${VLLM_SOURCE_ARCHIVE_SHA256}" \
      "VLLM_BASE_IMAGE_DIGEST=${VLLM_BASE_IMAGE_DIGEST}" \
      "VLLM_PARENT_WHEEL_METADATA_SHA256=${VLLM_PARENT_WHEEL_METADATA_SHA256}" \
      > /opt/validation/vllm-build.env

ENV VLLM_VALIDATION_REVISION=${VLLM_REVISION}
LABEL org.opencontainers.image.title="vLLM role-reporting validation overlay" \
      org.opencontainers.image.description="Pinned vLLM Rust/Python overlay for Dynamo issue 18792 validation" \
      org.opencontainers.image.revision="${VLLM_REVISION}" \
      org.opencontainers.image.source="https://github.com/tryambak2019/vllm" \
      org.opencontainers.image.base.digest="${VLLM_BASE_IMAGE_DIGEST}" \
      ai.vllm.parent.revision="${VLLM_PARENT_REVISION}" \
      ai.vllm.source.archive.sha256="${VLLM_SOURCE_ARCHIVE_SHA256}" \
      ai.vllm.parent.wheel.metadata.sha256="${VLLM_PARENT_WHEEL_METADATA_SHA256}"
