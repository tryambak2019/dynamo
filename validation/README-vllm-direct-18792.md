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

The default profile requests two GPUs in one pod and uses NIXL's UCX backend
with CUDA IPC. For an RDMA cluster, additionally set the cluster's resource and
UCX selection, for example:

```bash
RDMA_RESOURCE_KEY='rdma/rdma_shared_device_a' \
RDMA_RESOURCE_COUNT=1 \
UCX_TLS='rc,rc_gda,cuda_copy,cuda_ipc,sm,self' \
UCX_NET_DEVICES='mlx5_0:1,cuda0-mlx5_0:1' \
bash ./run_vllm_direct_pd_k8s.sh
```

Do not copy SGLang/Mooncake-specific variables such as
`SGLANG_TCP_STORE_PORT` or `MOONCAKE_IB_DEVICE` into this test.

## Verdict contract

`PASS` requires all of the following:

- the pod's actual `imageID` equals the supplied runnable digest;
- embedded Dynamo and vLLM revisions equal the expected commits;
- both engines and the direct frontend become healthy;
- a completion through the Dynamo frontend succeeds;
- `vllm:nixl_bytes_transferred` and its successful-transfer count increase;
- `vllm:nixl_num_failed_transfers` does not increase.

If requests succeed but transfer telemetry does not increase, the result is
`INCONCLUSIVE`, not a successful P/D transfer. The harness writes a local
evidence directory and compressed archive containing the pod manifest,
runtime image ID, topology, logs, request/response, events, and before/after
metrics.

## Requested reviewer confirmation

The evidence is intended to let the reviewer confirm these two semantics:

1. vLLM reports its configured KV-transfer role through `ServerInfo`.
2. Dynamo maps `kv_producer` and `kv_consumer` to prefill and decode and rejects
   `kv_both` in direct disaggregated mode.

The upstream vLLM PR should be opened first. The Dynamo PR should then reference
it as a dependency and reference ai-dynamo/dynamo issue 18792.
