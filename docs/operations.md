# Operations

English | [简体中文](operations.zh-CN.md)

## Burst training pool

The multi-node pool is meant to exist only for the length of a Capacity Block.

1. Buy the Capacity Block. Note its ID, AZ and instance count.
2. In `terraform/terraform.tfvars` set `burst_capacity_reservation_id`,
   `burst_availability_zone` and `burst_node_count`. The AZ must be one the VPC
   already covers.
3. When the block starts: `make burst-up`. This creates the node group (EFA,
   cluster placement group), FSx for Lustre linked to the artifacts bucket, the
   EFA device plugin and the `burst` queue.
4. Submit [`training/jobs/burst-multinode.yaml`](../training/jobs/burst-multinode.yaml)
   using an image built on an AWS Deep Learning Container (see the Dockerfile).
5. Confirm the final weights are in `s3://<models>/full/<run>/`, then
   `make burst-down`. FSx contents are exported to S3 as they are written, but
   check before destroying the file system.

Before the first real run, verify NCCL is actually using EFA (look for the OFI
plugin in the NCCL debug log with `NCCL_DEBUG=INFO`). A silent fallback to TCP
works but wastes most of what you are paying for.

## Who gets a GPU

| Priority | Workload | Queue | Can be preempted |
|---|---|---|---|
| 1000 | Inference | `inference` | No |
| 500 | Full fine-tune | `full-finetune`, `burst` | No (own pools) |
| 100 | LoRA, eval | `lora` | Yes, by inference |

```bash
kubectl get clusterqueues                      # pending / admitted per queue
kubectl -n training get workloads              # why a job is waiting
kubectl get nodeclaims -o wide                 # what Karpenter launched
```

To give teams separate budgets, create one ClusterQueue per team in a shared
`cohortName`, split the pool's quota between them, and allow borrowing.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| Workload stays `QUEUED` | Quota exhausted. `kubectl describe workload` shows which resource. |
| Pod admitted but Pending, no node appears | Karpenter limit reached, no EC2 capacity, or quota. `kubectl describe nodeclaim` and the Karpenter logs say which. |
| Node is up but pod still Pending on `nvidia.com/gpu` | Device plugin not running on the node; check the DaemonSet and the `llm-platform/gpu` label. |
| vLLM replica takes many minutes to become Ready | Model download from S3 plus load. Expected for large models; scale-down stabilization is long for this reason. |
| Request for an adapter returns "model not found" | Adapter not yet synced, or its `base_model_name_or_path` is not `base`. |
| LoRA job restarts from step 0 | No complete checkpoint reached S3 before preemption. Lower `--save-steps` or `CHECKPOINT_SYNC_SECONDS`. |

## Upgrades

Versions are pinned in the `Makefile` and in `terraform/*.tf`. Upgrade one
component at a time on a non-production cluster:

- **Kubernetes:** check Karpenter's compatibility matrix first, then bump
  `kubernetes_version`.
- **Karpenter, Kueue:** read the release notes for CRD changes; both projects
  still change their APIs between minor versions.
- **Node AMIs:** `al2023@latest` means new nodes pick up new AMIs (and NVIDIA
  drivers) as soon as they are released. Pin a dated alias in production.
- **vLLM:** test LoRA loading and your client's request shapes before rolling.

## Known gaps

Things a production deployment needs that this repository does not set up:

- **Ingress and TLS** for the gateway. The LiteLLM Service is cluster-internal.
- **Persistent gateway state.** LiteLLM needs a Postgres database for virtual
  keys, budgets and usage history; without one it runs from the config file only.
- **Remote Terraform state.** A commented S3 backend is in `terraform/versions.tf`.
- **Network policies and pod security standards.**
- **Image pinning.** The `aws-cli` and LiteLLM images use floating tags.
- **Cost allocation.** Kueue and DCGM metrics give GPU-hours per namespace; turn
  that into chargeback with Kubecost or your own Grafana dashboard.
- **Faster cold starts.** Weights are downloaded per pod. Pre-seeding an EBS
  snapshot or a shared cache volume would cut replica start time.
- **A LoRA rank guard.** vLLM rejects adapters above `--max-lora-rank`; nothing
  stops a job from training one.
