# Capacity

English | [简体中文](capacity.zh-CN.md)

GPU capacity, not Kubernetes, is what usually blocks an LLM platform. Sort this
out before `make infra`.

## 1. Service quotas

EC2 quotas are counted in vCPUs per instance family group, per region. Request
increases in the Service Quotas console; approval is manual and can take days.

| Quota | Covers | Needed for |
|---|---|---|
| Running On-Demand G and VT instances | G6, G6e | Inference on the shared pool |
| All G and VT Spot Instance Requests | G6, G6e | LoRA jobs on Spot |
| Running On-Demand P instances | P5, P5en, P6 | `train-single`, `train-burst` |

Size the request from the pool limits: a `g6e.xlarge` is 4 vCPUs per GPU, a
`g6e.12xlarge` is 48 vCPUs for 4 GPUs, a `p5.48xlarge` is 192 vCPUs for 8 GPUs.

## 2. Where each pool gets its capacity

**Shared pool (G6e).** On-demand is normally available in the large regions, but
not guaranteed. If serving must never fail to scale, buy an On-Demand Capacity
Reservation for the inference minimum. Spot G6e availability varies by AZ, which
is why the pool spans every AZ in the VPC.

**Single-node training (P5).** On-demand P5 is rarely available. Buy a Capacity
Block for one instance for the days you need, then tag it so Karpenter may use it:

```bash
aws ec2 create-tags --resources cr-0123456789abcdef0 \
  --tags Key=llm-platform/pool,Value=train-single
```

Karpenter launches into the reservation while it is active and falls back to
on-demand otherwise. Submit the job when the block starts. If you cannot get a
P5 at all, a 7B-class full fine-tune also fits on a `g6e.48xlarge` (8×L40S): add
that instance type to the `gpu-train-single` NodePool. It is slower, but
on-demand is easier to get.

**Burst training (multi-node P5).** Always a Capacity Block. Put its ID, AZ and
size in `terraform.tfvars`, then `make burst-up` at the start time. See
[operations.md](operations.md#burst-training-pool).

Capacity Blocks are paid up front, live in one AZ, and end at a fixed time: EC2
starts terminating the instances shortly before the end. Schedule the final
checkpoint and upload with room to spare.

## 3. Sizing models to GPUs

Rough starting points. Measure with your own model, context length and batch
size before committing to a reservation.

| Model size | Inference | LoRA / QLoRA | Full fine-tune |
|---|---|---|---|
| 7B–14B | 1 × L40S | 1 × L40S | 1 × P5 (8×H100) |
| ~30B | 1 × L40S quantized, or 2 at full precision | 2–4 × L40S | 1 × P5, tight |
| ~70B | 4 × L40S, or 1 with 4-bit quantization (tight) | 4–8 × L40S | Multi-node P5 (burst pool) |

Full fine-tuning needs several times the memory of inference: weights, gradients
and optimizer state all live on the GPU.

## 4. Keeping limits consistent

Three numbers describe each pool and must agree:

1. The EC2 quota (hard limit, set by AWS)
2. `limits` in `nodepools/nodepools.yaml` (what Karpenter may launch)
3. `nominalQuota` in `platform/kueue/queues.yaml` (what Kueue may admit)

If Kueue's quota is higher than Karpenter's limit, admitted pods sit Pending. If
it is lower, GPUs you are allowed to launch never get used.
