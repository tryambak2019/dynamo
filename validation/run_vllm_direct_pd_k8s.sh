#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

# Validate Dynamo issue 18792 in two phases in one two-GPU Kubernetes pod:
# one URL configured as kv_both, then separate producer/consumer engines. The
# verdict requires positive NIXL transfer telemetry in the second phase;
# merely sending work to both engines is not considered a pass.

set -Eeuo pipefail

readonly SCRIPT_VERSION="6"
readonly DEFAULT_DYNAMO_SHA="60648927179552ef2ea4af619c8c0a77d9bc0916"
readonly DEFAULT_VLLM_SHA="2f567089158662d27f4b46b4dd4c5b3ca889a22f"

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
UCX_PROTO_INFO="${UCX_PROTO_INFO:-y}"
PREFILL_NIXL_SIDE_CHANNEL_PORT="${PREFILL_NIXL_SIDE_CHANNEL_PORT:-5600}"
DECODE_NIXL_SIDE_CHANNEL_PORT="${DECODE_NIXL_SIDE_CHANNEL_PORT:-5601}"
BOTH_NIXL_SIDE_CHANNEL_PORT="${BOTH_NIXL_SIDE_CHANNEL_PORT:-5599}"
EXPECTED_GPU_NAME_SUBSTRING="${EXPECTED_GPU_NAME_SUBSTRING:-L40S}"
EXPECTED_COMPUTE_CAPABILITY="${EXPECTED_COMPUTE_CAPABILITY:-8.9}"
MIN_DRIVER_MAJOR="${MIN_DRIVER_MAJOR:-580}"
REQUIRE_CUDA_P2P="${REQUIRE_CUDA_P2P:-1}"
REQUIRE_CUDA_IPC="${REQUIRE_CUDA_IPC:-1}"
MAX_MODEL_LEN="${MAX_MODEL_LEN:-1024}"
GPU_MEMORY_UTILIZATION="${GPU_MEMORY_UTILIZATION:-0.75}"
STARTUP_TIMEOUT_SECONDS="${STARTUP_TIMEOUT_SECONDS:-1800}"
KEEP_RESOURCES="${KEEP_RESOURCES:-0}"
RENDER_ONLY="${RENDER_ONLY:-0}"
ARTIFACT_ROOT="${ARTIFACT_ROOT:-$PWD}"
RUN_DIR="${ARTIFACT_ROOT}/vllm-direct-18792-${NAMESPACE}"
STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
RUN_STARTED_SECONDS=$SECONDS
NAMESPACE_CREATED=0
POD_APPLIED=0
FAILURE_REASON=""
LAST_ERROR_LINE=""
LAST_ERROR_STATUS=""
NAMESPACE_DISPOSITION="not-created"

die() {
  FAILURE_REASON="$*"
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
[[ "$PREFILL_NIXL_SIDE_CHANNEL_PORT" =~ ^[1-9][0-9]*$ ]] || die "invalid prefill NIXL side-channel port"
[[ "$DECODE_NIXL_SIDE_CHANNEL_PORT" =~ ^[1-9][0-9]*$ ]] || die "invalid decode NIXL side-channel port"
[[ "$BOTH_NIXL_SIDE_CHANNEL_PORT" =~ ^[1-9][0-9]*$ ]] || die "invalid kv_both NIXL side-channel port"
[[ "$PREFILL_NIXL_SIDE_CHANNEL_PORT" != "$DECODE_NIXL_SIDE_CHANNEL_PORT" ]] \
  || die "prefill and decode require distinct NIXL side-channel ports"
[[ "$BOTH_NIXL_SIDE_CHANNEL_PORT" != "$PREFILL_NIXL_SIDE_CHANNEL_PORT" \
  && "$BOTH_NIXL_SIDE_CHANNEL_PORT" != "$DECODE_NIXL_SIDE_CHANNEL_PORT" ]] \
  || die "kv_both and split engines require distinct NIXL side-channel ports"
[[ "$MIN_DRIVER_MAJOR" =~ ^[0-9]+$ ]] || die "MIN_DRIVER_MAJOR must be numeric"
[[ "$REQUIRE_CUDA_P2P" == "0" || "$REQUIRE_CUDA_P2P" == "1" ]] || die "REQUIRE_CUDA_P2P must be 0 or 1"
[[ "$REQUIRE_CUDA_IPC" == "0" || "$REQUIRE_CUDA_IPC" == "1" ]] || die "REQUIRE_CUDA_IPC must be 0 or 1"
jq -e 'type == "array" and length > 0 and all(.[]; type == "string")' <<<"$NIXL_BACKENDS_JSON" >/dev/null \
  || die "NIXL_BACKENDS_JSON must be a non-empty JSON string array"

mkdir -p "$RUN_DIR"

record_error() {
  LAST_ERROR_STATUS="$?"
  LAST_ERROR_LINE="${BASH_LINENO[0]:-unknown}"
}

emit_event() {
  local event="$1"
  local details="${2-}"
  [[ -n "$details" ]] || details='{}'
  jq -cn \
    --arg timestamp "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg event "$event" \
    --argjson elapsed_seconds "$((SECONDS - RUN_STARTED_SECONDS))" \
    --argjson details "$details" \
    '{timestamp:$timestamp,elapsed_seconds:$elapsed_seconds,event:$event} + $details' \
    | tee -a "$RUN_DIR/timeline.jsonl"
}

collect_evidence() {
  local exit_status="$1"
  local pod_phase="unknown"

  if [[ "$NAMESPACE_CREATED" == "1" ]]; then
    kubectl get namespace "$NAMESPACE" -o yaml >"$RUN_DIR/namespace.actual.yaml" 2>&1 || true
    kubectl -n "$NAMESPACE" get events --sort-by=.lastTimestamp >"$RUN_DIR/events.txt" 2>&1 || true
  fi

  if [[ "$POD_APPLIED" == "1" ]]; then
    kubectl -n "$NAMESPACE" get pod "$POD_NAME" -o yaml >"$RUN_DIR/pod.actual.yaml" 2>&1 || true
    kubectl -n "$NAMESPACE" describe pod "$POD_NAME" >"$RUN_DIR/pod.describe.txt" 2>&1 || true
    kubectl -n "$NAMESPACE" logs "$POD_NAME" --timestamps >"$RUN_DIR/pod.log" 2>&1 || true
    pod_phase="$(kubectl -n "$NAMESPACE" get pod "$POD_NAME" -o jsonpath='{.status.phase}' 2>/dev/null || true)"

    # A running container can provide the complete evidence volume as ordinary
    # files for on-demand inspection. If it has already exited, its EXIT trap
    # emits the tails of all three process logs into pod.log instead.
    mkdir -p "$RUN_DIR/container-evidence"
    {
      kubectl -n "$NAMESPACE" exec "$POD_NAME" -- tar -C /evidence -cf - . \
        | tar -C "$RUN_DIR/container-evidence" -xf -
    } 2>"$RUN_DIR/container-evidence.error.txt" || true
    kubectl -n "$NAMESPACE" exec "$POD_NAME" -- sh -c '
      echo "proc_cmdline=$(cat /proc/cmdline 2>/dev/null || true)"
      echo "iommu_groups=$(find /sys/kernel/iommu_groups -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)"
      command -v lspci >/dev/null && lspci -tv || true
      command -v lsmod >/dev/null && lsmod | grep -E "nvidia_peermem|nvidia" || true
    ' >"$RUN_DIR/interconnect-host-view.txt" 2>&1 || true
  fi

  if [[ ! -f "$RUN_DIR/summary.txt" ]]; then
    cat >"$RUN_DIR/summary.txt" <<EOF
verdict=ERROR
reason=${FAILURE_REASON:-harness exited before producing a semantic verdict}
EOF
  fi
  cat >>"$RUN_DIR/summary.txt" <<EOF
harness_exit_status=$exit_status
last_error_status=${LAST_ERROR_STATUS:-none}
last_error_line=${LAST_ERROR_LINE:-none}
pod_phase=${pod_phase:-unknown}
started_at=$STARTED_AT
finished_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
}

print_terminal_report() {
  local exit_status="$1"
  echo
  echo "=== vLLM direct-mode validation result ==="
  cat "$RUN_DIR/summary.txt"
  if [[ -s "$RUN_DIR/response.json" ]]; then
    echo
    echo "=== Request result ==="
    jq '{id,model,usage,finish_reason:.choices[0].finish_reason,text_preview:(.choices[0].text[:240])}' \
      "$RUN_DIR/response.json" 2>/dev/null || true
  fi
  if [[ "$exit_status" != "0" ]]; then
    echo
    echo "=== Failure log tail ==="
    if [[ -s "$RUN_DIR/container-evidence/frontend.log" ]]; then
      for log_file in both-engine.log both-frontend.log prefill.log decode.log frontend.log; do
        echo "--- $log_file (last 200 lines) ---"
        tail -n 200 "$RUN_DIR/container-evidence/$log_file" 2>/dev/null || true
      done
    else
      tail -n 600 "$RUN_DIR/pod.log" 2>/dev/null || true
    fi
  fi
  echo
  echo "=== On-demand evidence ==="
  printf 'Summary:      sed -n '\''1,240p'\'' %q\n' "$RUN_DIR/summary.txt"
  printf 'Timeline:     jq . %q\n' "$RUN_DIR/timeline.jsonl"
  printf 'Request:      jq . %q\n' "$RUN_DIR/request.json"
  printf 'Response:     jq . %q\n' "$RUN_DIR/response.json"
  printf 'Frontend log: sed -n '\''1,240p'\'' %q\n' "$RUN_DIR/container-evidence/frontend.log"
  printf 'Both frontend: sed -n '\''1,240p'\'' %q\n' "$RUN_DIR/container-evidence/both-frontend.log"
  printf 'Both engine:   sed -n '\''1,240p'\'' %q\n' "$RUN_DIR/container-evidence/both-engine.log"
  printf 'Prefill log:  sed -n '\''1,240p'\'' %q\n' "$RUN_DIR/container-evidence/prefill.log"
  printf 'Decode log:   sed -n '\''1,240p'\'' %q\n' "$RUN_DIR/container-evidence/decode.log"
  echo "All local evidence: $RUN_DIR"
  echo "No evidence upload is required; delete this exact directory after review."
}

cleanup() {
  if [[ "$NAMESPACE_CREATED" != "1" ]]; then
    NAMESPACE_DISPOSITION="not-created"
  elif [[ "$KEEP_RESOURCES" == "1" ]]; then
    NAMESPACE_DISPOSITION="kept"
    echo "Keeping namespace $NAMESPACE"
  elif kubectl delete namespace "$NAMESPACE" --ignore-not-found --wait=true --timeout=120s \
    >"$RUN_DIR/namespace.delete.txt" 2>&1; then
    NAMESPACE_DISPOSITION="deleted"
  else
    NAMESPACE_DISPOSITION="delete-failed"
  fi
}

finalize() {
  local exit_status="$?"
  trap - EXIT ERR
  set +e
  collect_evidence "$exit_status"
  cleanup
  emit_event "namespace_cleanup" "$(jq -cn --arg disposition "$NAMESPACE_DISPOSITION" '{namespace_disposition:$disposition}')"
  cat >"$RUN_DIR/hygiene.txt" <<EOF
local_evidence_directory=$RUN_DIR
namespace=$NAMESPACE
namespace_disposition=$NAMESPACE_DISPOSITION
node_container_image_cache=not_removed
EOF
  if [[ "$NAMESPACE_DISPOSITION" == "delete-failed" && "$exit_status" == "0" ]]; then
    exit_status=4
  fi
  cat >>"$RUN_DIR/summary.txt" <<EOF
final_exit_status=$exit_status
namespace_disposition=$NAMESPACE_DISPOSITION
EOF
  emit_event "run_finished" "$(jq -cn --argjson exit_status "$exit_status" '{harness_exit_status:$exit_status}')"
  jq -n \
    --arg run_directory "$RUN_DIR" \
    --arg namespace "$NAMESPACE" \
    --arg namespace_disposition "$NAMESPACE_DISPOSITION" \
    --slurpfile timeline "$RUN_DIR/timeline.jsonl" \
    '{run_directory:$run_directory,namespace:$namespace,namespace_disposition:$namespace_disposition,timeline:$timeline}' \
    >"$RUN_DIR/evidence.json" 2>/dev/null || true
  print_terminal_report "$exit_status"
  exit "$exit_status"
}

trap record_error ERR
trap finalize EXIT
trap 'FAILURE_REASON="interrupted by SIGINT"; exit 130' INT
trap 'FAILURE_REASON="interrupted by SIGTERM"; exit 143' TERM
emit_event "run_started" "$(jq -cn --arg image "$DYNAMO_VLLM_IMAGE" --arg model "$MODEL" '{image:$image,model:$model}')"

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
UCX_PROTO_INFO=$UCX_PROTO_INFO
PREFILL_NIXL_SIDE_CHANNEL_PORT=$PREFILL_NIXL_SIDE_CHANNEL_PORT
DECODE_NIXL_SIDE_CHANNEL_PORT=$DECODE_NIXL_SIDE_CHANNEL_PORT
BOTH_NIXL_SIDE_CHANNEL_PORT=$BOTH_NIXL_SIDE_CHANNEL_PORT
EXPECTED_GPU_NAME_SUBSTRING=$EXPECTED_GPU_NAME_SUBSTRING
EXPECTED_COMPUTE_CAPABILITY=$EXPECTED_COMPUTE_CAPABILITY
MIN_DRIVER_MAJOR=$MIN_DRIVER_MAJOR
REQUIRE_CUDA_P2P=$REQUIRE_CUDA_P2P
REQUIRE_CUDA_IPC=$REQUIRE_CUDA_IPC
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
  nodeSelector:
    kubernetes.io/arch: amd64
  tolerations:
  - key: nvidia.com/gpu
    operator: Exists
    effect: NoSchedule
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
      nvidia-smi --query-gpu=index,name,uuid,driver_version,memory.total,pci.bus_id --format=csv,noheader \
        | tee /evidence/nvidia-smi-query.txt
      nvidia-smi topo -m | tee /evidence/nvidia-smi-topo.txt
      nvidia-smi topo -p2p p | tee /evidence/nvidia-smi-p2p-p.txt || true
      python3 - <<'PY' | tee /evidence/runtime-versions.txt
      import os
      import pathlib
      import subprocess
      import torch
      import vllm

      expected_count = 2
      expected_name = os.environ["EXPECTED_GPU_NAME_SUBSTRING"].lower()
      expected_cc = tuple(map(int, os.environ["EXPECTED_COMPUTE_CAPABILITY"].split(".")))
      minimum_driver_major = int(os.environ["MIN_DRIVER_MAJOR"])
      require_p2p = os.environ["REQUIRE_CUDA_P2P"] == "1"

      count = torch.cuda.device_count()
      if count != expected_count:
          raise RuntimeError(f"expected {expected_count} distinct visible GPUs, found {count}")
      for index in range(count):
          properties = torch.cuda.get_device_properties(index)
          if expected_name not in properties.name.lower():
              raise RuntimeError(f"GPU {index} is {properties.name!r}, expected name containing {expected_name!r}")
          if torch.cuda.get_device_capability(index) != expected_cc:
              raise RuntimeError(
                  f"GPU {index} compute capability is {torch.cuda.get_device_capability(index)}, expected {expected_cc}"
              )
          if properties.total_memory < 44 * 1024**3:
              raise RuntimeError(f"GPU {index} exposes only {properties.total_memory / 1024**3:.1f} GiB")
      uuids = subprocess.check_output(
          ["nvidia-smi", "--query-gpu=uuid", "--format=csv,noheader,nounits"], text=True
      ).splitlines()
      if len(set(uuids)) != expected_count:
          raise RuntimeError(f"GPU allocation is not two unique physical devices: {uuids}")

      driver = subprocess.check_output(
          ["nvidia-smi", "--query-gpu=driver_version", "--format=csv,noheader"], text=True
      ).splitlines()[0].strip()
      if int(driver.split(".", 1)[0]) < minimum_driver_major:
          raise RuntimeError(f"driver {driver} is older than required major {minimum_driver_major}")

      peer_01 = torch.cuda.can_device_access_peer(0, 1)
      peer_10 = torch.cuda.can_device_access_peer(1, 0)
      if require_p2p and not (peer_01 and peer_10):
          raise RuntimeError(f"CUDA PCIe peer access is unavailable: 0->1={peer_01}, 1->0={peer_10}")

      print(f"torch={torch.__version__}")
      print(f"torch_cuda={torch.version.cuda}")
      print(f"vllm={vllm.__version__}")
      print(f"vllm_path={pathlib.Path(vllm.__file__).resolve()}")
      print(f"driver={driver}")
      print(f"gpu_uuids={uuids}")
      print(f"cuda_peer_access_0_to_1={peer_01}")
      print(f"cuda_peer_access_1_to_0={peer_10}")
      try:
          import nixl
          print(f"nixl_path={pathlib.Path(nixl.__file__).resolve()}")
      except Exception as exc:
          print(f"nixl_import_error={exc!r}")
          raise
      PY

      both_engine_pid=""
      both_frontend_pid=""
      prefill_pid=""
      decode_pid=""
      frontend_pid=""

      terminate() {
        for pid in "\$both_frontend_pid" "\$both_engine_pid" "\$frontend_pid" "\$prefill_pid" "\$decode_pid"; do
          [[ -z "\$pid" ]] || kill "\$pid" 2>/dev/null || true
        done
      }
      container_finalize() {
        rc=\$?
        trap - EXIT TERM INT
        terminate
        for log_file in /evidence/both-engine.log /evidence/both-frontend.log /evidence/prefill.log /evidence/decode.log /evidence/frontend.log; do
          echo "===== \${log_file} (last 2000 lines) ====="
          tail -n 2000 "\$log_file" 2>/dev/null || true
        done
        exit "\$rc"
      }
      stop_process() {
        pid="\$1"
        [[ -z "\$pid" ]] && return
        kill "\$pid" 2>/dev/null || true
        for _ in \$(seq 1 60); do
          kill -0 "\$pid" 2>/dev/null || break
          sleep 1
        done
        kill -KILL "\$pid" 2>/dev/null || true
        wait "\$pid" 2>/dev/null || true
      }
      trap container_finalize EXIT
      trap 'exit 143' TERM
      trap 'exit 130' INT

      # Phase 1: one physical vLLM engine reports kv_both. Listing its URL once
      # must give Dynamo one prefill and one decode view over the same transport.
      both_config='{"kv_connector":"NixlConnector","kv_role":"kv_both","kv_load_failure_policy":"fail","kv_connector_extra_config":{"backends":${NIXL_BACKENDS_JSON}}}'
      CUDA_VISIBLE_DEVICES=0 VLLM_USE_RUST_FRONTEND=1 \
        VLLM_NIXL_SIDE_CHANNEL_HOST=127.0.0.1 \
        VLLM_NIXL_SIDE_CHANNEL_PORT='${BOTH_NIXL_SIDE_CHANNEL_PORT}' \
        vllm serve '${MODEL}' --host 0.0.0.0 --port 8099 --grpc-port 50050 \
        --served-model-name '${MODEL}' --max-model-len '${MAX_MODEL_LEN}' \
        --gpu-memory-utilization '${GPU_MEMORY_UTILIZATION}' --enforce-eager \
        --pipeline-parallel-size 1 --prefill-context-parallel-size 1 \
        --kv-transfer-config "\$both_config" > /evidence/both-engine.log 2>&1 &
      both_engine_pid=\$!

      for _ in \$(seq 1 1200); do
        curl -fsS http://127.0.0.1:8099/health >/dev/null && break
        kill -0 "\$both_engine_pid" 2>/dev/null || exit 33
        sleep 1
      done
      curl -fsS http://127.0.0.1:8099/health >/dev/null

      python3 -m dynamo.frontend --direct --direct-backend vllm \
        --engine-url grpc://127.0.0.1:50050 \
        --http-host 0.0.0.0 --http-port 7999 > /evidence/both-frontend.log 2>&1 &
      both_frontend_pid=\$!
      for _ in \$(seq 1 300); do
        curl -fsS http://127.0.0.1:7999/health >/dev/null && break
        kill -0 "\$both_frontend_pid" 2>/dev/null || exit 34
        sleep 1
      done
      curl -fsS http://127.0.0.1:7999/health >/dev/null
      curl -fsS --max-time 300 -H 'content-type: application/json' \
        -d '{"model":"${MODEL}","prompt":"one URL dual role validation","max_tokens":8,"temperature":0,"stream":false}' \
        http://127.0.0.1:7999/v1/completions > /evidence/both-response.json
      python3 - <<'PY'
      import json
      with open('/evidence/both-response.json', encoding='utf-8') as response_file:
          response = json.load(response_file)
      assert isinstance(response['choices'][0]['text'], str)
      PY
      touch /evidence/both-passed

      stop_process "\$both_frontend_pid"
      both_frontend_pid=""
      stop_process "\$both_engine_pid"
      both_engine_pid=""
      nvidia-smi --query-compute-apps=pid,used_memory --format=csv,noheader \
        | tee /evidence/after-both-processes.txt || true

      # Phase 2: distinct producer and consumer engines prove real P-to-D KV
      # movement. This is deliberately separate from the dual-role smoke test.
      producer_config='{"kv_connector":"NixlConnector","kv_role":"kv_producer","kv_load_failure_policy":"fail","kv_connector_extra_config":{"backends":${NIXL_BACKENDS_JSON}}}'
      consumer_config='{"kv_connector":"NixlConnector","kv_role":"kv_consumer","kv_load_failure_policy":"fail","kv_connector_extra_config":{"backends":${NIXL_BACKENDS_JSON}}}'

      CUDA_VISIBLE_DEVICES=0 VLLM_USE_RUST_FRONTEND=1 \
        VLLM_NIXL_SIDE_CHANNEL_HOST=127.0.0.1 \
        VLLM_NIXL_SIDE_CHANNEL_PORT='${PREFILL_NIXL_SIDE_CHANNEL_PORT}' \
        vllm serve '${MODEL}' --host 0.0.0.0 --port 8101 --grpc-port 50051 \
        --served-model-name '${MODEL}' --max-model-len '${MAX_MODEL_LEN}' \
        --gpu-memory-utilization '${GPU_MEMORY_UTILIZATION}' --enforce-eager \
        --kv-transfer-config "\$producer_config" > /evidence/prefill.log 2>&1 &
      prefill_pid=\$!

      CUDA_VISIBLE_DEVICES=1 VLLM_USE_RUST_FRONTEND=1 \
        VLLM_NIXL_SIDE_CHANNEL_HOST=127.0.0.1 \
        VLLM_NIXL_SIDE_CHANNEL_PORT='${DECODE_NIXL_SIDE_CHANNEL_PORT}' \
        vllm serve '${MODEL}' --host 0.0.0.0 --port 8102 --grpc-port 50052 \
        --served-model-name '${MODEL}' --max-model-len '${MAX_MODEL_LEN}' \
        --gpu-memory-utilization '${GPU_MEMORY_UTILIZATION}' --enforce-eager \
        --kv-transfer-config "\$consumer_config" > /evidence/decode.log 2>&1 &
      decode_pid=\$!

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
    - name: UCX_PROTO_INFO
      value: "${UCX_PROTO_INFO}"
    - name: NIXL_BACKENDS_JSON
      value: '${NIXL_BACKENDS_JSON}'
    - name: EXPECTED_GPU_NAME_SUBSTRING
      value: "${EXPECTED_GPU_NAME_SUBSTRING}"
    - name: EXPECTED_COMPUTE_CAPABILITY
      value: "${EXPECTED_COMPUTE_CAPABILITY}"
    - name: MIN_DRIVER_MAJOR
      value: "${MIN_DRIVER_MAJOR}"
    - name: REQUIRE_CUDA_P2P
      value: "${REQUIRE_CUDA_P2P}"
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
  cat >"$RUN_DIR/summary.txt" <<EOF
verdict=RENDERED
reason=manifest rendered without creating Kubernetes resources
EOF
  emit_event "manifest_rendered" "$(jq -cn --arg manifest "$RUN_DIR/pod.yaml" '{manifest:$manifest}')"
  KEEP_RESOURCES=1
  exit 0
fi

kubectl create namespace "$NAMESPACE" >/dev/null
NAMESPACE_CREATED=1
emit_event "namespace_created" "$(jq -cn --arg namespace "$NAMESPACE" '{namespace:$namespace}')"
kubectl apply -f "$RUN_DIR/pod.yaml" >/dev/null
POD_APPLIED=1
emit_event "pod_applied" "$(jq -cn --arg pod "$POD_NAME" '{pod:$pod}')"

deadline=$((SECONDS + STARTUP_TIMEOUT_SECONDS))
while (( SECONDS < deadline )); do
  phase="$(kubectl -n "$NAMESPACE" get pod "$POD_NAME" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  if kubectl -n "$NAMESPACE" exec "$POD_NAME" -- test -f /evidence/ready >/dev/null 2>&1; then
    break
  fi
  if [[ "$phase" == "Failed" || "$phase" == "Succeeded" ]]; then
    die "pod terminated during startup with phase $phase"
  fi
  sleep 5
done
kubectl -n "$NAMESPACE" exec "$POD_NAME" -- test -f /evidence/ready >/dev/null 2>&1 \
  || die "startup exceeded ${STARTUP_TIMEOUT_SECONDS}s"
emit_event "services_ready"

kubectl -n "$NAMESPACE" get pod "$POD_NAME" -o yaml >"$RUN_DIR/pod.actual.yaml"
kubectl -n "$NAMESPACE" describe pod "$POD_NAME" >"$RUN_DIR/pod.describe.txt"
kubectl -n "$NAMESPACE" get events --sort-by=.lastTimestamp >"$RUN_DIR/events.txt" 2>&1 || true

actual_image_id="$(kubectl -n "$NAMESPACE" get pod "$POD_NAME" -o jsonpath='{.status.containerStatuses[?(@.name=="appliance")].imageID}')"
printf '%s\n' "$actual_image_id" >"$RUN_DIR/actual-image-id.txt"
[[ "$actual_image_id" == *@"$EXPECTED_IMAGE_ID" || "$actual_image_id" == "$EXPECTED_IMAGE_ID" ]] \
  || die "running imageID $actual_image_id does not match $EXPECTED_IMAGE_ID"
emit_event "image_verified" "$(jq -cn --arg image_id "$actual_image_id" '{image_id:$image_id}')"

kubectl -n "$NAMESPACE" exec "$POD_NAME" -- test -f /evidence/both-passed \
  || die "single-URL kv_both phase did not complete"
kubectl -n "$NAMESPACE" exec "$POD_NAME" -- cat /evidence/both-response.json >"$RUN_DIR/both-response.json"
jq -e '.choices[0].text | type == "string"' "$RUN_DIR/both-response.json" >/dev/null \
  || die "kv_both response does not contain completion text"
emit_event "both_role_completion_succeeded" "$(jq -c '{request_id:.id,completion_tokens:.usage.completion_tokens,finish_reason:.choices[0].finish_reason}' "$RUN_DIR/both-response.json")"

kubectl -n "$NAMESPACE" exec "$POD_NAME" -- curl -fsS http://127.0.0.1:8101/metrics >"$RUN_DIR/prefill.metrics.before"
kubectl -n "$NAMESPACE" exec "$POD_NAME" -- curl -fsS http://127.0.0.1:8102/metrics >"$RUN_DIR/decode.metrics.before"

metric_total() {
  local pattern="$1"
  shift
  awk -v pattern="$pattern" '$1 ~ ("^" pattern "({|$)") { total += $NF } END { printf "%.9f", total + 0 }' "$@"
}

before_bytes="$(metric_total 'vllm:nixl_bytes_transferred_sum' "$RUN_DIR/prefill.metrics.before" "$RUN_DIR/decode.metrics.before")"
before_transfers="$(metric_total 'vllm:nixl_bytes_transferred_count' "$RUN_DIR/prefill.metrics.before" "$RUN_DIR/decode.metrics.before")"
before_failures="$(metric_total 'vllm:nixl_num_failed_transfers_total' "$RUN_DIR/prefill.metrics.before" "$RUN_DIR/decode.metrics.before")"

request_body="$(jq -cn --arg model "$MODEL" \
  '{model:$model,prompt:([range(0;64) | "KV transfer validation requires real cache blocks."] | join(" ")),max_tokens:32,temperature:0,stream:false}')"
printf '%s\n' "$request_body" >"$RUN_DIR/request.json"
kubectl -n "$NAMESPACE" exec "$POD_NAME" -- \
  curl -fsS --max-time 300 -H 'content-type: application/json' \
  -d "$request_body" http://127.0.0.1:8000/v1/completions >"$RUN_DIR/response.json"
jq -e '.choices[0].text | type == "string"' "$RUN_DIR/response.json" >/dev/null \
  || die "frontend response does not contain completion text"
jq -e '.usage.prompt_tokens >= 128' "$RUN_DIR/response.json" >/dev/null \
  || die "validation prompt did not create enough KV blocks"
emit_event "completion_succeeded" "$(jq -c '{request_id:.id,prompt_tokens:.usage.prompt_tokens,completion_tokens:.usage.completion_tokens,finish_reason:.choices[0].finish_reason}' "$RUN_DIR/response.json")"

# Connector stats cross process boundaries asynchronously. Poll for up to one
# minute instead of sampling once and misclassifying a delayed update.
after_bytes="$before_bytes"
after_transfers="$before_transfers"
after_failures="$before_failures"
for _ in $(seq 1 30); do
  sleep 2
  kubectl -n "$NAMESPACE" exec "$POD_NAME" -- curl -fsS http://127.0.0.1:8101/metrics >"$RUN_DIR/prefill.metrics.after"
  kubectl -n "$NAMESPACE" exec "$POD_NAME" -- curl -fsS http://127.0.0.1:8102/metrics >"$RUN_DIR/decode.metrics.after"
  after_bytes="$(metric_total 'vllm:nixl_bytes_transferred_sum' "$RUN_DIR/prefill.metrics.after" "$RUN_DIR/decode.metrics.after")"
  after_transfers="$(metric_total 'vllm:nixl_bytes_transferred_count' "$RUN_DIR/prefill.metrics.after" "$RUN_DIR/decode.metrics.after")"
  after_failures="$(metric_total 'vllm:nixl_num_failed_transfers_total' "$RUN_DIR/prefill.metrics.after" "$RUN_DIR/decode.metrics.after")"
  if awk -v before="$before_bytes" -v after="$after_bytes" 'BEGIN { exit !(after > before && after > 0) }' \
    && awk -v before="$before_transfers" -v after="$after_transfers" 'BEGIN { exit !(after > before && after > 0) }'; then
    break
  fi
done

kubectl -n "$NAMESPACE" logs "$POD_NAME" >"$RUN_DIR/pod.log" 2>&1 || true
kubectl -n "$NAMESPACE" exec "$POD_NAME" -- \
  sh -c 'grep -hi "cuda_ipc" /evidence/prefill.log /evidence/decode.log || true' \
  >"$RUN_DIR/ucx-cuda-ipc.txt"

cuda_ipc_seen=0
[[ -s "$RUN_DIR/ucx-cuda-ipc.txt" ]] && cuda_ipc_seen=1

verdict="PASS"
reason="single-URL dual-role discovery, inference, and positive split-engine NIXL transfer telemetry succeeded"
awk -v before="$before_bytes" -v after="$after_bytes" 'BEGIN { exit !(after > before && after > 0) }' \
  || { verdict="INCONCLUSIVE"; reason="NIXL transferred-byte telemetry did not increase"; }
awk -v before="$before_transfers" -v after="$after_transfers" 'BEGIN { exit !(after > before && after > 0) }' \
  || { verdict="INCONCLUSIVE"; reason="NIXL successful-transfer telemetry did not increase"; }
awk -v before="$before_failures" -v after="$after_failures" 'BEGIN { exit !(after == before) }' \
  || { verdict="FAIL"; reason="NIXL failure counter increased"; }
if [[ "$REQUIRE_CUDA_IPC" == "1" && "$cuda_ipc_seen" != "1" && "$verdict" == "PASS" ]]; then
  verdict="INCONCLUSIVE"
  reason="NIXL transferred KV but UCX did not report the expected L40S cuda_ipc path"
fi

cat >"$RUN_DIR/summary.txt" <<EOF
verdict=$verdict
reason=$reason
image_id=$actual_image_id
dynamo_revision=$EXPECTED_DYNAMO_SHA
vllm_revision=$EXPECTED_VLLM_SHA
both_role_probe=PASS
nixl_bytes_before=$before_bytes
nixl_bytes_after=$after_bytes
nixl_transfers_before=$before_transfers
nixl_transfers_after=$after_transfers
nixl_failures_before=$before_failures
nixl_failures_after=$after_failures
cuda_ipc_seen=$cuda_ipc_seen
EOF

emit_event "validation_completed" "$(jq -cn \
  --arg verdict "$verdict" \
  --arg reason "$reason" \
  --argjson nixl_bytes_before "$before_bytes" \
  --argjson nixl_bytes_after "$after_bytes" \
  --argjson nixl_transfers_before "$before_transfers" \
  --argjson nixl_transfers_after "$after_transfers" \
  --argjson nixl_failures_before "$before_failures" \
  --argjson nixl_failures_after "$after_failures" \
  --argjson cuda_ipc_seen "$cuda_ipc_seen" \
  '{verdict:$verdict,reason:$reason,nixl_bytes:{before:$nixl_bytes_before,after:$nixl_bytes_after},nixl_transfers:{before:$nixl_transfers_before,after:$nixl_transfers_after},nixl_failures:{before:$nixl_failures_before,after:$nixl_failures_after},cuda_ipc_seen:($cuda_ipc_seen == 1)}')"

if [[ "$verdict" != "PASS" ]]; then
  FAILURE_REASON="$reason"
  exit 2
fi
