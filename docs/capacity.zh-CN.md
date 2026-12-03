# 容量

[English](capacity.md) | 简体中文

卡住一个 LLM 平台的通常是 GPU 容量，而不是 Kubernetes。请在 `make infra` 之前把这件事解决。

## 1. 服务配额

EC2 配额按实例族分组、按区域、以 vCPU 数计算。在 Service Quotas 控制台申请提升；审批是人工的，可能需要几天。

| 配额 | 涵盖的实例 | 用途 |
|---|---|---|
| Running On-Demand G and VT instances | G6、G6e | 共享池上的推理 |
| All G and VT Spot Instance Requests | G6、G6e | 用 Spot 跑的 LoRA 任务 |
| Running On-Demand P instances | P5、P5en、P6 | `train-single`、`train-burst` |

根据节点池上限来估算申请量：`g6e.xlarge` 是每张 GPU 4 个 vCPU，`g6e.12xlarge` 是 4 张 GPU 共 48 个 vCPU，`p5.48xlarge` 是 8 张 GPU 共 192 个 vCPU。

## 2. 各节点池的容量来源

**共享池（G6e）。** 在大区域里按需实例通常拿得到，但没有保证。如果推理扩容绝不能失败，就为推理的最小副本数购买按需容量预留（ODCR）。G6e 的 Spot 可用性因可用区而异，所以这个池跨越 VPC 的所有可用区。

**单机训练（P5）。** P5 的按需实例很少能拿到。按需要的天数购买一台实例的 Capacity Block，然后给它打上标签，让 Karpenter 可以使用：

```bash
aws ec2 create-tags --resources cr-0123456789abcdef0 \
  --tags Key=llm-platform/pool,Value=train-single
```

预留生效期间，Karpenter 会把节点启动在预留里，否则回退到按需实例。在 Capacity Block 开始时提交任务。如果完全拿不到 P5，7B 级别的全量微调也可以放在 `g6e.48xlarge`（8×L40S）上：把这个实例类型加进 `gpu-train-single` 节点池即可。速度会慢一些，但按需实例更容易拿到。

**突发训练（多节点 P5）。** 只能用 Capacity Block。把它的 ID、可用区和实例数写进 `terraform.tfvars`，到开始时间后运行 `make burst-up`。详见 [operations.zh-CN.md](operations.zh-CN.md#突发训练池)。

Capacity Block 需要预付费，只在单个可用区内，并且在固定时间结束：EC2 会在结束时间之前不久开始终止实例。安排最后一次 checkpoint 和上传时要留出余量。

## 3. 模型与 GPU 的对应关系

以下只是粗略的起点。在确定预留量之前，请用自己的模型、上下文长度和 batch 大小实测。

| 模型规模 | 推理 | LoRA / QLoRA | 全量微调 |
|---|---|---|---|
| 7B–14B | 1 × L40S | 1 × L40S | 1 台 P5（8×H100） |
| 约 30B | 1 × L40S（量化），或 2 张（全精度） | 2–4 × L40S | 1 台 P5，较紧 |
| 约 70B | 4 × L40S，或 1 张（4-bit 量化，较紧） | 4–8 × L40S | 多节点 P5（突发训练池） |

全量微调需要的显存是推理的数倍：权重、梯度和优化器状态都放在 GPU 上。

## 4. 保持各处上限一致

每个节点池由三个数字描述，它们必须相符：

1. EC2 配额（硬上限，由 AWS 设定）
2. `nodepools/nodepools.yaml` 里的 `limits`（Karpenter 最多可以启动多少）
3. `platform/kueue/queues.yaml` 里的 `nominalQuota`（Kueue 最多可以准入多少）

如果 Kueue 的配额高于 Karpenter 的上限，已准入的 pod 会一直 Pending。如果低于，允许启动的 GPU 就永远用不上。
