# eks-llm-platform

English | [简体中文](README.zh-CN.md)

A reference platform for serving and fine-tuning LLMs on Amazon EKS, sized for a
team with ten or more GPUs that mostly runs inference and LoRA fine-tuning, does
some full fine-tuning, and occasionally needs a large multi-node training run.

- **One cluster, three GPU pools.** Inference and LoRA jobs share a pool of G6e
  (L40S) nodes. Full fine-tunes get a single 8-GPU P5 that scales to zero. A
  multi-node P5 pool with EFA and FSx for Lustre exists only while you need it.
- **One base model, many adapters.** vLLM serves a base model and loads LoRA
  adapters from S3 on demand, so ten fine-tuned variants cost one copy of the
  weights in GPU memory instead of ten.
- **Kueue decides who gets a GPU.** Inference outranks training. LoRA jobs run on
  idle shared GPUs, are suspended when inference needs them back, and resume from
  their last checkpoint.

> **Status:** the Terraform validates and the manifests are checked against the
> CRD versions pinned in the `Makefile`, but nothing here has been applied to a
> live AWS account yet. Expect to adjust it on first deployment.

## Layout

```
terraform/   VPC, EKS, Karpenter IAM, S3, Pod Identity; burst pool + FSx behind a switch
nodepools/   Karpenter node classes and pools (CPU, shared GPU, single-node training)
platform/    Kueue queues, monitoring, gateway
inference/   vLLM deployments: multi-LoRA base model, standalone full fine-tune
training/    Training image and job templates (LoRA, full fine-tune, eval, multi-node)
docs/        Capacity planning, model lifecycle, operations
```

## GPU pools

| Pool | Instances | Used for | Capacity | When idle |
|---|---|---|---|---|
| `gpu-shared` | G6e (L40S 48 GB) | Inference, LoRA fine-tuning, eval | On-demand for serving, Spot for training | Scales down to the inference minimum |
| `train-single` | One P5 (8×H100) | Full fine-tuning of 7B–14B models | Tagged Capacity Block / ODCR, else on-demand | Zero nodes |
| `train-burst` | N × P5 with EFA | Multi-node training | Capacity Block | Does not exist (`burst_enabled = false`) |

## Prerequisites

- Terraform ≥ 1.9, AWS CLI v2, kubectl, Helm ≥ 3.14, `envsubst`, Docker
- An AWS account with service quota for the GPU instance families you plan to use
  (see [docs/capacity.md](docs/capacity.md) — request this first, it takes the longest)
- A container registry for the training image

## Quick start

```bash
cp terraform/terraform.tfvars.example terraform/terraform.tfvars   # set region, lock down the API endpoint
make infra        # VPC, EKS, IAM, S3
make kubeconfig
make platform     # Karpenter, GPU plugins, Prometheus, JobSet, Kueue, KEDA, gateway
make nodepools
```

Upload a base model and serve it:

```bash
aws s3 sync ./qwen2.5-14b-instruct "s3://$(terraform -chdir=terraform output -raw models_bucket)/base/qwen2.5-14b-instruct/"
make deploy-base  # set BASE_MODEL in inference/vllm-base.yaml first
```

Build the training image and submit a LoRA job:

```bash
docker build -t <registry>/llm-train:v1 training/image && docker push <registry>/llm-train:v1

export RUN=support-bot-v1 BASE_MODEL=qwen2.5-14b-instruct DATASET=support-bot/v1 \
       TRAIN_IMAGE=<registry>/llm-train:v1 \
       MODELS_BUCKET=$(terraform -chdir=terraform output -raw models_bucket) \
       ARTIFACTS_BUCKET=$(terraform -chdir=terraform output -raw artifacts_bucket)
envsubst < training/jobs/lora.yaml | kubectl apply -f -
```

When the job finishes, the adapter is in S3 and `vllm-base` picks it up within a
minute. Call it by name once you add it to the gateway's model list:

```bash
curl http://litellm.inference.svc/v1/chat/completions \
  -H "Authorization: Bearer $LITELLM_KEY" -H "Content-Type: application/json" \
  -d '{"model": "support-bot-v1", "messages": [{"role": "user", "content": "hello"}]}'
```

The full path from dataset to production is in [docs/model-lifecycle.md](docs/model-lifecycle.md).

## Configuration you will want to change

| What | Where |
|---|---|
| Region, cluster name, Kubernetes version, API endpoint CIDRs | `terraform/terraform.tfvars` |
| GPU ceilings per pool | `nodepools/nodepools.yaml` (`limits`) **and** `platform/kueue/queues.yaml` (`nominalQuota`) — keep them equal |
| Base model, LoRA limits | `inference/vllm-base.yaml` |
| Autoscaling bounds and threshold | `ScaledObject` in `inference/vllm-base.yaml` |
| Live models and API keys | `platform/gateway/litellm.yaml` |
| Component versions | `Makefile` |

## Checks

```bash
make validate   # terraform fmt + validate, YAML parse; needs no AWS credentials
```

## Documentation

- [docs/capacity.md](docs/capacity.md) — quotas, Capacity Blocks, sizing models to GPUs
- [docs/model-lifecycle.md](docs/model-lifecycle.md) — dataset → fine-tune → eval → serve
- [docs/operations.md](docs/operations.md) — the burst pool, upgrades, troubleshooting, known gaps
