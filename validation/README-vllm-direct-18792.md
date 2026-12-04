# Dynamo issue 18792 validation appliance

This package validates the proposed native vLLM direct-engine contract before
the two upstream pull requests are opened. It combines these exact candidates:

- Dynamo: `1a3d7eccb7ac71131dae746d12fd88ba59db1ad3`
- vLLM: `38f5888f8ad77616cd3f56bec050c28324346864`

The GitHub workflow builds vLLM's modified Rust frontend, overlays the two
modified Python files, builds Dynamo against the candidate's unpublished
`vllm-proto` 0.8.0 crate, and publishes one SBOM/provenance-enabled Linux AMD64
image. The two product branches remain independent; this is an integration
appliance, not a proposed production image.

## Run

Use the runnable AMD64 digest printed in the workflow summary:

```bash
curl -fsSL --retry 3 \
  https://raw.githubusercontent.com/tryambak2019/dynamo/<validation-sha>/validation/run_vllm_direct_pd_k8s.sh \
  -o run_vllm_direct_pd_k8s.sh

DYNAMO_VLLM_IMAGE='ghcr.io/tryambak2019/dynamo-vllm-direct-18792@sha256:<digest>' \
EXPECTED_IMAGE_ID='sha256:<digest>' \
EXPECTED_DYNAMO_SHA='1a3d7eccb7ac71131dae746d12fd88ba59db1ad3' \
EXPECTED_VLLM_SHA='38f5888f8ad77616cd3f56bec050c28324346864' \
bash ./run_vllm_direct_pd_k8s.sh
```

The default profile requests two distinct full L40S GPUs in one Linux AMD64 pod
and uses NIXL's UCX backend with CUDA IPC over PCIe. It verifies compute
capability 8.9, at least 44 GiB visible memory per GPU, driver major 580 or
newer, bidirectional CUDA peer access, unique GPU UUIDs, distinct NIXL handshake
ports, and an observed `cuda_ipc` UCX protocol. L40S has no NVLink and no MIG,
so do not use MIG, time-sliced, or MPS resources for this validation.

The Kubernetes node needs NVIDIA Container Toolkit and the NVIDIA device plugin
with at least two allocatable `nvidia.com/gpu` resources. The image uses CUDA
13.2.1; R595 or newer is preferred, while R580 is the CUDA 13.x compatibility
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

`PASS` requires all of the following:

- the pod's actual `imageID` equals the supplied runnable digest;
- embedded Dynamo and vLLM revisions equal the expected commits;
- both engines and the direct frontend become healthy;
- a completion through the Dynamo frontend succeeds;
- the prompt contains enough tokens to transfer complete KV blocks;
- `vllm:nixl_bytes_transferred` and its successful-transfer count increase;
- `vllm:nixl_num_failed_transfers` does not increase;
- UCX reports the expected `cuda_ipc` transport on the two-L40S same-node run.

If requests succeed but transfer telemetry does not increase, the result is
`INCONCLUSIVE`, not a successful P/D transfer. The harness writes a local
evidence directory and compressed archive containing the pod manifest,
runtime image ID, topology, logs, request/response, events, and before/after
metrics.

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
2. Dynamo maps `kv_producer` and `kv_consumer` to prefill and decode and rejects
   `kv_both` in direct disaggregated mode.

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
