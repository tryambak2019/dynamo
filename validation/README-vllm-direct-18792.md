# Dynamo issue 18792 validation appliance

This package validates the native vLLM direct-engine contract proposed by the
two draft pull requests. It combines these exact candidates:

- Dynamo: `60648927179552ef2ea4af619c8c0a77d9bc0916`
- vLLM: `2f567089158662d27f4b46b4dd4c5b3ca889a22f`

The workflow starts from the published Dynamo vLLM nightly at immutable AMD64
digest `sha256:62a378b624f704b3dc97c927644eb9e5148312261387710c82687eaadb59808e`
(Dynamo `b5e3bc6882492f0c6fd18e66d19060b6d6f369b4`). It persists three layers:
the exact vLLM package and Rust frontend, the exact Dynamo runtime wheel built
against the unpublished `vllm-proto` 0.8.0 crate, and the final appliance.
Registry-backed BuildKit caches and immutable intermediate tags allow a recycled
runner to resume without rebuilding completed stages. The two product branches
remain independent; this is an integration appliance, not a production image.

## Run

Use the runnable AMD64 digest printed in the workflow summary:

```bash
curl -fsSL --retry 3 \
  https://raw.githubusercontent.com/tryambak2019/dynamo/<validation-sha>/validation/run_vllm_direct_pd_k8s.sh \
  -o run_vllm_direct_pd_k8s.sh

DYNAMO_VLLM_IMAGE='ghcr.io/tryambak2019/dynamo-vllm-direct-18792@sha256:<digest>' \
EXPECTED_IMAGE_ID='sha256:<digest>' \
EXPECTED_DYNAMO_SHA='60648927179552ef2ea4af619c8c0a77d9bc0916' \
EXPECTED_VLLM_SHA='2f567089158662d27f4b46b4dd4c5b3ca889a22f' \
bash ./run_vllm_direct_pd_k8s.sh
```

The default profile requests two distinct full L40S GPUs in one Linux AMD64 pod
and uses NIXL's UCX backend with CUDA IPC over PCIe. It verifies compute
capability 8.9, at least 44 GiB visible memory per GPU, driver major 580 or
newer, bidirectional CUDA peer access, unique GPU UUIDs, distinct NIXL handshake
ports, and an observed `cuda_ipc` UCX protocol. L40S has no NVLink and no MIG,
so do not use MIG, time-sliced, or MPS resources for this validation.

The Kubernetes node needs NVIDIA Container Toolkit and the NVIDIA device plugin
with at least two allocatable `nvidia.com/gpu` resources. The pinned published
base uses CUDA 13.0.2; R595 or newer is preferred, while R580 is the CUDA 13.x compatibility
minimum. The public Qwen model also requires outbound Hugging Face access unless
it is already present in the node/container cache.

For a separate cross-node RDMA campaign, additionally set the cluster's resource
and UCX selection, for example:

```bash
RDMA_RESOURCE_KEY='rdma/rdma_shared_device_a' \
RDMA_RESOURCE_COUNT=1 \
UCX_TLS='rc,rc_gda,cuda_copy,cuda_ipc,sm,self' \
UCX_NET_DEVICES='mlx5_0:1,cuda0-mlx5_0:1' \
bash ./run_vllm_direct_pd_k8s.sh
```

Do not copy SGLang/Mooncake-specific variables such as
`SGLANG_TCP_STORE_PORT` or `MOONCAKE_IB_DEVICE` into this test.

Before running, confirm the target node exposes two full GPUs and peer access:

```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,GPU:.status.allocatable.nvidia\.com/gpu
nvidia-smi --query-gpu=name,uuid,driver_version,memory.total,pci.bus_id --format=csv
nvidia-smi topo -m
nvidia-smi topo -p2p p
```

## Verdict contract

`PASS` requires all of the following across two sequential phases:

- the pod's actual `imageID` equals the supplied runnable digest;
- embedded Dynamo and vLLM revisions equal the expected commits;
- one `kv_both` engine and a frontend listing its URL exactly once become
  healthy and return a completion through the two logical role registrations;
- the dual-role processes stop before the split-engine phase starts;
- distinct producer and consumer engines and their direct frontend become healthy;
- a completion through the Dynamo frontend succeeds;
- the prompt contains enough tokens to transfer complete KV blocks;
- `vllm:nixl_bytes_transferred` and its successful-transfer count increase;
- `vllm:nixl_num_failed_transfers` does not increase;
- UCX reports the expected `cuda_ipc` transport on the two-L40S same-node run.

If requests succeed but transfer telemetry does not increase, the result is
`INCONCLUSIVE`, not a successful P/D transfer. The harness writes one local
evidence directory containing the pod manifest, runtime image ID, topology,
logs, request/response, events, and before/after metrics.

## Evidence and cleanup

Every invocation creates exactly one timestamped directory under
`ARTIFACT_ROOT` (the current directory by default). It creates no compressed
archive and does not ask the reviewer to upload evidence. An EXIT trap collects
all evidence that is still available on success, test failure, startup timeout,
scheduling failure, or interruption. The container also emits the last 2,000
lines of the prefill, decode, and frontend logs to the Kubernetes pod log before
it exits, so engine logs survive even when `kubectl exec` is no longer possible.

Following the fixed-slot-recovery harness pattern, the command line prints JSON
timeline events while the run progresses, a compact request result and NIXL
verdict at the end, and bounded log tails on failure. It then prints exact
commands for inspecting only the requested response, timeline, frontend,
prefill, or decode log. Full evidence remains as ordinary files in the one run
directory: `evidence.json`, `timeline.jsonl`, `summary.txt`, `hygiene.txt`, the
requested and actual pod manifests, namespace state, pod description, events,
timestamped pod logs, metrics, and interconnect diagnostics.

By default, the harness waits for namespace deletion after evidence collection.
Set `KEEP_RESOURCES=1` only for live debugging. No evidence upload is required;
after review, delete the exact local directory printed by the harness.
Kubernetes namespace cleanup does not remove the image from the node container
runtime's cache.

## Requested reviewer confirmation

The evidence is intended to let the reviewer confirm these two semantics:

1. vLLM reports its configured KV-transfer role through `ServerInfo`.
2. Dynamo maps `kv_producer` and `kv_consumer` to prefill and decode, and maps
   one `kv_both` URL to two stable logical registrations over one connection.

The dual-role phase explicitly pins `prefill_context_parallel_size=1` and
`pipeline_parallel_size=1`, matching current NIXL requirements. vLLM currently
marks NIXL `kv_both` as deprecated; the separate producer/consumer phase remains
the transport-quality proof and must show positive transfer telemetry.

The upstream vLLM PR should be opened first. The Dynamo PR should then reference
it as a dependency and reference ai-dynamo/dynamo issue 18792.

## Configuration references

- [NVIDIA L40S specifications](https://www.nvidia.com/en-us/data-center/l40s/)
  (48 GB, PCIe Gen4 x16, no NVLink, no MIG)
- [NVIDIA CUDA compatibility](https://docs.nvidia.com/deploy/cuda-compatibility/latest/595/minor-version-compatibility.html)
  (CUDA 13.x requires driver 580 or newer)
- [vLLM NixlConnector guide](https://docs.vllm.ai/en/latest/features/nixl_connector_usage/)
  (unique side-channel ports, UCX configuration, roles, failure policy, and metrics)
- [NVIDIA Kubernetes device plugin](https://github.com/NVIDIA/k8s-device-plugin)
  (`nvidia.com/gpu`, NVIDIA Container Toolkit, and runtime prerequisites)
