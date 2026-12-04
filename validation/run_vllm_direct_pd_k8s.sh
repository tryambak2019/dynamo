#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

# Validate Dynamo issue 18792 against two native vLLM Rust frontends in one
# two-GPU Kubernetes pod. The verdict requires positive NIXL transfer telemetry;
# merely sending work to both engines is not considered a pass.

set -Eeuo pipefail

readonly SCRIPT_VERSION="1"
readonly DEFAULT_DYNAMO_SHA="1a3d7eccb7ac71131dae746d12fd88ba59db1ad3"
readonly DEFAULT_VLLM_SHA="38f5888f8ad77616cd3f56bec050c28324346864"

: "${DYNAMO_VLLM_IMAGE:?Set DYNAMO_VLLM_IMAGE to an immutable image@sha256 digest}"
: "${EXPECTED_IMAGE_ID:?Set EXPECTED_IMAGE_ID to the runnable sha256 digest}"

EXPECTED_DYNAMO_SHA="${EXPECTED_DYNAMO_SHA:-$DEFAULT_DYNAMO_SHA}"
EXPECTED_VLLM_SHA="${EXPECTED_VLLM_SHA:-$DEFAULT_VLLM_SHA}"
MODEL="${MODEL:-Qwen/Qwen3-0.6B}"
NAMESPACE="${NAMESPACE:-vllm-direct-18792-$(date -u +%Y%m%d%H%M%S)}"
POD_NAME="${POD_NAME:-direct-pd}"
GPU_RESOURCE_KEY="${GPU_RESOURCE_KEY:-nvidia.com/gpu}"
GPU_COUNT="${GPU_COUNT:-2}"
RDMA_RESOURCE_KEY="${RDMA_RESOURCE_KEY:-}"
RDMA_RESOURCE_COUNT="${RDMA_RESOURCE_COUNT:-1}"
NIXL_BACKENDS_JSON="${NIXL_BACKENDS_JSON:-[\"UCX\"]}"
UCX_TLS="${UCX_TLS:-cuda_copy,cuda_ipc,sm,self}"
UCX_NET_DEVICES="${UCX_NET_DEVICES:-all}"
MAX_MODEL_LEN="${MAX_MODEL_LEN:-1024}"
GPU_MEMORY_UTILIZATION="${GPU_MEMORY_UTILIZATION:-0.75}"
STARTUP_TIMEOUT_SECONDS="${STARTUP_TIMEOUT_SECONDS:-1200}"
KEEP_RESOURCES="${KEEP_RESOURCES:-0}"
RENDER_ONLY="${RENDER_ONLY:-0}"
ARTIFACT_ROOT="${ARTIFACT_ROOT:-$PWD}"
RUN_DIR="${ARTIFACT_ROOT}/vllm-direct-18792-${NAMESPACE}"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

for command_name in kubectl curl jq awk tar; do
  command -v "$command_name" >/dev/null || die "missing required command: $command_name"
done

[[ "$DYNAMO_VLLM_IMAGE" == *@sha256:* ]] || die "DYNAMO_VLLM_IMAGE must be digest-pinned"
[[ "$EXPECTED_IMAGE_ID" =~ ^sha256:[0-9a-f]{64}$ ]] || die "EXPECTED_IMAGE_ID must be sha256:<64 lowercase hex>"
[[ "${DYNAMO_VLLM_IMAGE##*@}" == "$EXPECTED_IMAGE_ID" ]] || die "image digest and EXPECTED_IMAGE_ID differ"
[[ "$EXPECTED_DYNAMO_SHA" =~ ^[0-9a-f]{40}$ ]] || die "EXPECTED_DYNAMO_SHA must be a full commit"
[[ "$EXPECTED_VLLM_SHA" =~ ^[0-9a-f]{40}$ ]] || die "EXPECTED_VLLM_SHA must be a full commit"
[[ "$GPU_COUNT" == "2" ]] || die "this harness requires exactly two GPUs"
jq -e 'type == "array" and length > 0 and all(.[]; type == "string")' <<<"$NIXL_BACKENDS_JSON" >/dev/null \
  || die "NIXL_BACKENDS_JSON must be a non-empty JSON string array"

mkdir -p "$RUN_DIR"

cleanup() {
  if [[ "$KEEP_RESOURCES" != "1" ]]; then
    kubectl delete namespace "$NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  else
    echo "Keeping namespace $NAMESPACE"
  fi
}
trap cleanup EXIT

cat >"$RUN_DIR/run.env" <<EOF
SCRIPT_VERSION=$SCRIPT_VERSION
DYNAMO_VLLM_IMAGE=$DYNAMO_VLLM_IMAGE
EXPECTED_IMAGE_ID=$EXPECTED_IMAGE_ID
EXPECTED_DYNAMO_SHA=$EXPECTED_DYNAMO_SHA
EXPECTED_VLLM_SHA=$EXPECTED_VLLM_SHA
MODEL=$MODEL
NAMESPACE=$NAMESPACE
GPU_RESOURCE_KEY=$GPU_RESOURCE_KEY
GPU_COUNT=$GPU_COUNT
RDMA_RESOURCE_KEY=$RDMA_RESOURCE_KEY
RDMA_RESOURCE_COUNT=$RDMA_RESOURCE_COUNT
NIXL_BACKENDS_JSON=$NIXL_BACKENDS_JSON
UCX_TLS=$UCX_TLS
UCX_NET_DEVICES=$UCX_NET_DEVICES
MAX_MODEL_LEN=$MAX_MODEL_LEN
GPU_MEMORY_UTILIZATION=$GPU_MEMORY_UTILIZATION
EOF

rdma_limit=""
if [[ -n "$RDMA_RESOURCE_KEY" ]]; then
  [[ "$RDMA_RESOURCE_COUNT" =~ ^[1-9][0-9]*$ ]] || die "RDMA_RESOURCE_COUNT must be positive"
  rdma_limit="        ${RDMA_RESOURCE_KEY}: \"${RDMA_RESOURCE_COUNT}\""
fi

cat >"$RUN_DIR/pod.yaml" <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${POD_NAME}
  namespace: ${NAMESPACE}
  labels:
    app: vllm-direct-18792
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 20
  containers:
  - name: appliance
    image: ${DYNAMO_VLLM_IMAGE}
    imagePullPolicy: Always
    securityContext:
      runAsUser: 0
      runAsGroup: 0
    command: ["/bin/bash", "-lc"]
    args:
    - |
      set -Eeuo pipefail
      mkdir -p /evidence
      cat /workspace/lib/direct-validation-build.env | tee /evidence/dynamo-build.env
      cat /opt/validation/vllm-build.env | tee /evidence/vllm-build.env
      grep -qx "DYNAMO_REVISION=${EXPECTED_DYNAMO_SHA}" /evidence/dynamo-build.env
      grep -qx "VLLM_REVISION=${EXPECTED_VLLM_SHA}" /evidence/vllm-build.env
      sha256sum "\$(python3 -c 'import pathlib,vllm; print(pathlib.Path(vllm.__file__).resolve().parent / "vllm-rs")')" | tee /evidence/installed-vllm-rs.sha256
      nvidia-smi -L | tee /evidence/nvidia-smi-L.txt
      nvidia-smi topo -m | tee /evidence/nvidia-smi-topo.txt
      python3 - <<'PY' | tee /evidence/runtime-versions.txt
      import pathlib
      import torch
      import vllm
      print(f"torch={torch.__version__}")
      print(f"torch_cuda={torch.version.cuda}")
      print(f"vllm={vllm.__version__}")
      print(f"vllm_path={pathlib.Path(vllm.__file__).resolve()}")
      try:
          import nixl
          print(f"nixl_path={pathlib.Path(nixl.__file__).resolve()}")
      except Exception as exc:
          print(f"nixl_import_error={exc!r}")
          raise
      PY

      producer_config='{"kv_connector":"NixlConnector","kv_role":"kv_producer","kv_connector_extra_config":{"backends":${NIXL_BACKENDS_JSON}}}'
      consumer_config='{"kv_connector":"NixlConnector","kv_role":"kv_consumer","kv_connector_extra_config":{"backends":${NIXL_BACKENDS_JSON}}}'

      CUDA_VISIBLE_DEVICES=0 VLLM_USE_RUST_FRONTEND=1 \
        vllm serve '${MODEL}' --host 0.0.0.0 --port 8101 --grpc-port 50051 \
        --served-model-name '${MODEL}' --max-model-len '${MAX_MODEL_LEN}' \
        --gpu-memory-utilization '${GPU_MEMORY_UTILIZATION}' --enforce-eager \
        --kv-transfer-config "\$producer_config" > /evidence/prefill.log 2>&1 &
      prefill_pid=\$!

      CUDA_VISIBLE_DEVICES=1 VLLM_USE_RUST_FRONTEND=1 \
        vllm serve '${MODEL}' --host 0.0.0.0 --port 8102 --grpc-port 50052 \
        --served-model-name '${MODEL}' --max-model-len '${MAX_MODEL_LEN}' \
        --gpu-memory-utilization '${GPU_MEMORY_UTILIZATION}' --enforce-eager \
        --kv-transfer-config "\$consumer_config" > /evidence/decode.log 2>&1 &
      decode_pid=\$!

      terminate() { kill "\$prefill_pid" "\$decode_pid" "\${frontend_pid:-}" 2>/dev/null || true; }
      trap terminate EXIT TERM INT

      for endpoint in 8101 8102; do
        for _ in \$(seq 1 1200); do
          curl -fsS "http://127.0.0.1:\${endpoint}/health" >/dev/null && break
          kill -0 "\$prefill_pid" 2>/dev/null && kill -0 "\$decode_pid" 2>/dev/null || exit 31
          sleep 1
        done
        curl -fsS "http://127.0.0.1:\${endpoint}/health" >/dev/null
      done

      python3 -m dynamo.frontend --direct --direct-backend vllm \
        --engine-url grpc://127.0.0.1:50051 \
        --engine-url grpc://127.0.0.1:50052 \
        --http-host 0.0.0.0 --http-port 8000 > /evidence/frontend.log 2>&1 &
      frontend_pid=\$!

      for _ in \$(seq 1 300); do
        curl -fsS http://127.0.0.1:8000/health >/dev/null && break
        kill -0 "\$frontend_pid" 2>/dev/null || exit 32
        sleep 1
      done
      curl -fsS http://127.0.0.1:8000/health >/dev/null
      touch /evidence/ready
      wait
    env:
    - name: HOME
      value: /home/dynamo
    - name: HF_HOME
      value: /model-cache
    - name: UCX_TLS
      value: "${UCX_TLS}"
    - name: UCX_NET_DEVICES
      value: "${UCX_NET_DEVICES}"
    - name: NIXL_BACKENDS_JSON
      value: '${NIXL_BACKENDS_JSON}'
    resources:
      limits:
        ${GPU_RESOURCE_KEY}: "${GPU_COUNT}"
${rdma_limit}
    volumeMounts:
    - name: evidence
      mountPath: /evidence
    - name: model-cache
      mountPath: /model-cache
    - name: dshm
      mountPath: /dev/shm
  volumes:
  - name: evidence
    emptyDir: {}
  - name: model-cache
    emptyDir: {}
  - name: dshm
    emptyDir:
      medium: Memory
      sizeLimit: 8Gi
EOF

if [[ "$RENDER_ONLY" == "1" ]]; then
  echo "Rendered manifest: $RUN_DIR/pod.yaml"
  KEEP_RESOURCES=1
  exit 0
fi

kubectl create namespace "$NAMESPACE" >/dev/null
kubectl apply -f "$RUN_DIR/pod.yaml" >/dev/null

deadline=$((SECONDS + STARTUP_TIMEOUT_SECONDS))
while (( SECONDS < deadline )); do
  phase="$(kubectl -n "$NAMESPACE" get pod "$POD_NAME" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  if kubectl -n "$NAMESPACE" exec "$POD_NAME" -- test -f /evidence/ready >/dev/null 2>&1; then
    break
  fi
  if [[ "$phase" == "Failed" || "$phase" == "Succeeded" ]]; then
    kubectl -n "$NAMESPACE" logs "$POD_NAME" >"$RUN_DIR/pod.log" 2>&1 || true
    kubectl -n "$NAMESPACE" describe pod "$POD_NAME" >"$RUN_DIR/pod.describe.txt" 2>&1 || true
    die "pod terminated during startup with phase $phase"
  fi
  sleep 5
done
kubectl -n "$NAMESPACE" exec "$POD_NAME" -- test -f /evidence/ready >/dev/null 2>&1 \
  || die "startup exceeded ${STARTUP_TIMEOUT_SECONDS}s"

kubectl -n "$NAMESPACE" get pod "$POD_NAME" -o yaml >"$RUN_DIR/pod.actual.yaml"
kubectl -n "$NAMESPACE" describe pod "$POD_NAME" >"$RUN_DIR/pod.describe.txt"
kubectl -n "$NAMESPACE" get events --sort-by=.lastTimestamp >"$RUN_DIR/events.txt" 2>&1 || true

actual_image_id="$(kubectl -n "$NAMESPACE" get pod "$POD_NAME" -o jsonpath='{.status.containerStatuses[?(@.name=="appliance")].imageID}')"
printf '%s\n' "$actual_image_id" >"$RUN_DIR/actual-image-id.txt"
[[ "$actual_image_id" == *@"$EXPECTED_IMAGE_ID" || "$actual_image_id" == "$EXPECTED_IMAGE_ID" ]] \
  || die "running imageID $actual_image_id does not match $EXPECTED_IMAGE_ID"

kubectl -n "$NAMESPACE" exec "$POD_NAME" -- curl -fsS http://127.0.0.1:8101/metrics >"$RUN_DIR/prefill.metrics.before"
kubectl -n "$NAMESPACE" exec "$POD_NAME" -- curl -fsS http://127.0.0.1:8102/metrics >"$RUN_DIR/decode.metrics.before"

request_body="$(jq -cn --arg model "$MODEL" '{model:$model,prompt:"Explain why KV transfer must be measured, not inferred.",max_tokens:32,temperature:0,stream:false}')"
printf '%s\n' "$request_body" >"$RUN_DIR/request.json"
kubectl -n "$NAMESPACE" exec "$POD_NAME" -- \
  curl -fsS --max-time 300 -H 'content-type: application/json' \
  -d "$request_body" http://127.0.0.1:8000/v1/completions >"$RUN_DIR/response.json"
jq -e '.choices[0].text | type == "string"' "$RUN_DIR/response.json" >/dev/null \
  || die "frontend response does not contain completion text"

# Give asynchronous connector telemetry time to reach the metrics endpoint.
sleep 5
kubectl -n "$NAMESPACE" exec "$POD_NAME" -- curl -fsS http://127.0.0.1:8101/metrics >"$RUN_DIR/prefill.metrics.after"
kubectl -n "$NAMESPACE" exec "$POD_NAME" -- curl -fsS http://127.0.0.1:8102/metrics >"$RUN_DIR/decode.metrics.after"

metric_total() {
  local pattern="$1"
  shift
  awk -v pattern="$pattern" '$1 ~ ("^" pattern "({|$)") { total += $NF } END { printf "%.9f", total + 0 }' "$@"
}

before_bytes="$(metric_total 'vllm:nixl_bytes_transferred_sum' "$RUN_DIR/prefill.metrics.before" "$RUN_DIR/decode.metrics.before")"
after_bytes="$(metric_total 'vllm:nixl_bytes_transferred_sum' "$RUN_DIR/prefill.metrics.after" "$RUN_DIR/decode.metrics.after")"
before_transfers="$(metric_total 'vllm:nixl_bytes_transferred_count' "$RUN_DIR/prefill.metrics.before" "$RUN_DIR/decode.metrics.before")"
after_transfers="$(metric_total 'vllm:nixl_bytes_transferred_count' "$RUN_DIR/prefill.metrics.after" "$RUN_DIR/decode.metrics.after")"
before_failures="$(metric_total 'vllm:nixl_num_failed_transfers_total' "$RUN_DIR/prefill.metrics.before" "$RUN_DIR/decode.metrics.before")"
after_failures="$(metric_total 'vllm:nixl_num_failed_transfers_total' "$RUN_DIR/prefill.metrics.after" "$RUN_DIR/decode.metrics.after")"

kubectl -n "$NAMESPACE" exec "$POD_NAME" -- tar -C /evidence -czf - . >"$RUN_DIR/pod-evidence.tar.gz"
kubectl -n "$NAMESPACE" logs "$POD_NAME" >"$RUN_DIR/pod.log" 2>&1 || true

verdict="PASS"
reason="role discovery, inference, and positive NIXL transfer telemetry succeeded"
awk -v before="$before_bytes" -v after="$after_bytes" 'BEGIN { exit !(after > before && after > 0) }' \
  || { verdict="INCONCLUSIVE"; reason="NIXL transferred-byte telemetry did not increase"; }
awk -v before="$before_transfers" -v after="$after_transfers" 'BEGIN { exit !(after > before && after > 0) }' \
  || { verdict="INCONCLUSIVE"; reason="NIXL successful-transfer telemetry did not increase"; }
awk -v before="$before_failures" -v after="$after_failures" 'BEGIN { exit !(after == before) }' \
  || { verdict="FAIL"; reason="NIXL failure counter increased"; }

cat >"$RUN_DIR/summary.txt" <<EOF
verdict=$verdict
reason=$reason
image_id=$actual_image_id
dynamo_revision=$EXPECTED_DYNAMO_SHA
vllm_revision=$EXPECTED_VLLM_SHA
nixl_bytes_before=$before_bytes
nixl_bytes_after=$after_bytes
nixl_transfers_before=$before_transfers
nixl_transfers_after=$after_transfers
nixl_failures_before=$before_failures
nixl_failures_after=$after_failures
EOF

tar -C "$ARTIFACT_ROOT" -czf "${RUN_DIR}.tar.gz" "$(basename "$RUN_DIR")"
cat "$RUN_DIR/summary.txt"
echo "Evidence archive: ${RUN_DIR}.tar.gz"

[[ "$verdict" == "PASS" ]] || exit 2
