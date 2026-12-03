# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

Infrastructure-as-code for serving and fine-tuning LLMs on Amazon EKS. There is no application code beyond one training script. The repository has only been statically validated; it has never been applied to a live AWS account, so treat anything that depends on runtime behaviour as unproven.

## Commands

```bash
make validate     # terraform fmt -check + validate, and a YAML parse of every manifest. No AWS credentials or cluster needed.
terraform -chdir=terraform fmt        # fix formatting before validate
terraform -chdir=terraform validate   # Terraform only

make infra        # terraform init + apply (VPC, EKS, IAM, S3)
make kubeconfig
make platform     # Helm installs: Karpenter, NVIDIA plugin, Prometheus, DCGM, JobSet, Kueue, KEDA; then queues and gateway
make nodepools    # Karpenter EC2NodeClasses and NodePools
make deploy-base  # vLLM base model with multi-LoRA serving
make burst-up / make burst-down   # multi-node training pool, for the length of a Capacity Block
```

`make infra`, `platform`, `nodepools`, `deploy-base` and `burst-*` change real AWS resources or a live cluster. Do not run them without being asked.

`make validate` only proves the YAML parses. It does not check manifests against CRD schemas. When changing a custom resource, check the fields against the CRDs of the version pinned in the `Makefile`, for example:

```bash
helm show crds oci://public.ecr.aws/karpenter/karpenter --version <KARPENTER_VERSION>
helm template kueue oci://registry.k8s.io/kueue/charts/kueue --version <KUEUE_VERSION>   # CRDs are in the rendered output
```

After changing a Helm values file, render the chart with it (`helm template ... -f <values>`) to confirm the keys are accepted.

## Architecture

### Three layers, applied in order

1. **`terraform/`** creates only AWS resources. It deliberately has no Kubernetes or Helm provider, so there is no provider-ordering problem at cluster creation.
2. **`make platform`** installs every cluster add-on with Helm, reading cluster-specific values from `terraform output`.
3. **Plain YAML manifests** (`nodepools/`, `platform/`, `inference/`, `training/jobs/`) are applied with `kubectl`, some through `envsubst`.

### GPU pools and how they connect

Every GPU node carries the labels `llm-platform/pool=<pool>` and `llm-platform/gpu=true`. These labels are the glue between layers:

- Kueue `ResourceFlavor`s select nodes by `llm-platform/pool` and inject the matching tolerations, so workloads do not set a pool selector themselves.
- The NVIDIA device plugin and DCGM exporter schedule onto `llm-platform/gpu=true`.

| Pool | Defined in | Notes |
|---|---|---|
| `gpu-shared` | `nodepools/nodepools.yaml` (two NodePools: on-demand and Spot) | Inference and LoRA share it |
| `train-single` | `nodepools/nodepools.yaml` | One 8-GPU P5, scales to zero, can use tagged capacity reservations |
| `train-burst` | `terraform/burst.tf` | EKS managed node group, not Karpenter, because it needs Capacity Block + EFA + placement group together. Exists only when `burst_enabled = true` |

A new GPU pool needs: the node labels above, a Kueue `ResourceFlavor` and quota, and matching taints/tolerations.

### Numbers that must stay equal

GPU ceilings are written in two places and must match: `limits` in `nodepools/nodepools.yaml` and `nominalQuota` in `platform/kueue/queues.yaml`. For the burst pool the quota is derived in the `Makefile` from `burst_node_count` and `burst_efa_per_node`.

### Scheduling model

Kueue, not pod priority, decides who gets a GPU. Inference `Deployment`s and LoRA `Job`s are admitted through the same `gpu-shared` ClusterQueue, and `WorkloadPriorityClass` (inference 1000, full-finetune 500, lora 100) with `withinClusterQueue: LowerPriority` lets inference evict LoRA jobs. Kubernetes `PriorityClass` is intentionally not used, because scheduler preemption would kill training pods even when Karpenter could add a node.

Only namespaces labelled `llm-platform/kueue-managed=true` are managed, and only workloads carrying a `kueue.x-k8s.io/queue-name` label. The LiteLLM gateway lives in the `inference` namespace without that label on purpose.

### Model flow and the S3 contract

```
<models bucket>     base/<base-model>/   adapters/<base-model>/<name>/   full/<name>/
<artifacts bucket>  datasets/<dataset>/{train,eval}.jsonl   checkpoints/<job>/   eval/<run>/<eval-set>/
```

These prefixes are a contract between `terraform/storage.tf` (IAM policy paths, checkpoint lifecycle rule), `training/image/entrypoint.sh`, the job templates and the vLLM manifests. Changing a prefix means changing all of them.

Adapter serving depends on one coupling that is easy to break: vLLM's filesystem LoRA resolver only loads an adapter whose `adapter_config.json` has `base_model_name_or_path` equal to the served model name. `SERVED_NAME` in `inference/vllm-base.yaml`, `--base-model-name` in `training/jobs/lora.yaml`, and the rewrite at the end of `training/image/train.py` must agree (currently `base`).

### Training image

`training/image/train.py` is the single script behind LoRA, full fine-tune and eval jobs (`--mode`, `--eval-only`). `entrypoint.sh` wraps it with S3 staging and background checkpoint upload so jobs survive Spot interruption and Kueue preemption; `train.py` resumes from the newest checkpoint that contains `trainer_state.json`, since a checkpoint may have been uploaded half-written. In multi-pod jobs only the pod with `JOB_COMPLETION_INDEX=0` uploads.

## Conventions

- **envsubst templates.** Manifests use `${VAR}` placeholders. Where a manifest also contains shell `${...}` inside a container script, the `Makefile` passes an explicit variable list to `envsubst`. Job templates under `training/jobs/` are rendered with bare `envsubst`, so every `${...}` in them must be a variable the header comment tells the user to export.
- **Version pinning.** Chart versions live at the top of the `Makefile`; Terraform module versions in `terraform/*.tf`. Karpenter and Kueue change their APIs between minor versions (Kueue is on `v1beta2`), so re-check CRD fields and the Kueue manager config schema when bumping.
- **Public repository.** No account IDs, internal hostnames or real quota numbers. Bucket names get the account ID at apply time from `aws_caller_identity`; `*.tfvars` is git-ignored and only `terraform.tfvars.example` is committed.
- **Docs.** Repository docs and comments are in English. `README.md` and each file in `docs/` has a Chinese translation beside it (`*.zh-CN.md`); change both together, keep the language switcher line at the top of each, and make links in a Chinese file point to the Chinese version of the target. `docs/operations.md` ends with a "Known gaps" list; update it when closing or discovering one.
