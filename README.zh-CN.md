# eks-llm-platform

[English](README.md) | 简体中文

在 Amazon EKS 上部署和微调大语言模型的参考平台。适用的团队规模：十张以上 GPU，日常以推理和 LoRA 微调为主，有少量全量微调，偶尔需要一次多节点的大规模训练。

- **一个集群，三个 GPU 池。** 推理和 LoRA 任务共用一个 G6e（L40S）节点池。全量微调使用一台 8 卡 P5，空闲时缩到零。带 EFA 和 FSx for Lustre 的多节点 P5 池只在需要时才创建。
- **一个基座模型，多个适配器。** vLLM 部署一个基座模型，并按需从 S3 加载 LoRA 适配器。十个微调版本只占一份权重的显存，而不是十份。
- **由 Kueue 决定谁拿到 GPU。** 推理的优先级高于训练。LoRA 任务使用共享池里的空闲 GPU，推理需要时会被挂起，之后从最近的 checkpoint 继续。

> **状态：** Terraform 已通过校验，清单已对照 `Makefile` 中固定版本的 CRD 检查过，但整套内容还没有在真实的 AWS 账号上部署过。首次部署时预计需要调整。

## 目录结构

```
terraform/   VPC、EKS、Karpenter 的 IAM、S3、Pod Identity；突发训练池和 FSx 由开关控制
nodepools/   Karpenter 节点类和节点池（CPU、共享 GPU、单机训练）
platform/    Kueue 队列、监控、网关
inference/   vLLM 部署：多 LoRA 基座模型、独立部署的全量微调模型
training/    训练镜像和任务模板（LoRA、全量微调、评测、多节点）
docs/        容量规划、模型生命周期、运维
```

## GPU 池

| 节点池 | 实例 | 用途 | 容量来源 | 空闲时 |
|---|---|---|---|---|
| `gpu-shared` | G6e（L40S 48 GB） | 推理、LoRA 微调、评测 | 推理用按需实例，训练用 Spot | 缩到推理的最小副本数 |
| `train-single` | 一台 P5（8×H100） | 7B–14B 模型的全量微调 | 打了标签的 Capacity Block 或 ODCR，否则按需 | 零节点 |
| `train-burst` | N 台带 EFA 的 P5 | 多节点训练 | Capacity Block | 不存在（`burst_enabled = false`） |

## 前置条件

- Terraform ≥ 1.9、AWS CLI v2、kubectl、Helm ≥ 3.14、`envsubst`、Docker
- 一个 AWS 账号，并且已有所需 GPU 实例族的服务配额（见 [docs/capacity.zh-CN.md](docs/capacity.zh-CN.md)。请最先申请，这一步耗时最长）
- 一个存放训练镜像的容器镜像仓库

## 快速开始

```bash
cp terraform/terraform.tfvars.example terraform/terraform.tfvars   # 设置区域，收紧 API 端点的访问范围
make infra        # VPC、EKS、IAM、S3
make kubeconfig
make platform     # Karpenter、GPU 插件、Prometheus、JobSet、Kueue、KEDA、网关
make nodepools
```

上传基座模型并部署：

```bash
aws s3 sync ./qwen2.5-14b-instruct "s3://$(terraform -chdir=terraform output -raw models_bucket)/base/qwen2.5-14b-instruct/"
make deploy-base  # 先在 inference/vllm-base.yaml 里设置 BASE_MODEL
```

构建训练镜像并提交一个 LoRA 任务：

```bash
docker build -t <registry>/llm-train:v1 training/image && docker push <registry>/llm-train:v1

export RUN=support-bot-v1 BASE_MODEL=qwen2.5-14b-instruct DATASET=support-bot/v1 \
       TRAIN_IMAGE=<registry>/llm-train:v1 \
       MODELS_BUCKET=$(terraform -chdir=terraform output -raw models_bucket) \
       ARTIFACTS_BUCKET=$(terraform -chdir=terraform output -raw artifacts_bucket)
envsubst < training/jobs/lora.yaml | kubectl apply -f -
```

任务完成后，适配器已经在 S3 里，`vllm-base` 会在一分钟内同步到本地。把它加入网关的模型列表后，就可以按名字调用：

```bash
curl http://litellm.inference.svc/v1/chat/completions \
  -H "Authorization: Bearer $LITELLM_KEY" -H "Content-Type: application/json" \
  -d '{"model": "support-bot-v1", "messages": [{"role": "user", "content": "hello"}]}'
```

从数据集到上线的完整流程见 [docs/model-lifecycle.zh-CN.md](docs/model-lifecycle.zh-CN.md)。

## 通常需要修改的配置

| 配置项 | 位置 |
|---|---|
| 区域、集群名、Kubernetes 版本、API 端点允许的 CIDR | `terraform/terraform.tfvars` |
| 各节点池的 GPU 上限 | `nodepools/nodepools.yaml`（`limits`）**和** `platform/kueue/queues.yaml`（`nominalQuota`），两处必须相等 |
| 基座模型、LoRA 相关上限 | `inference/vllm-base.yaml` |
| 自动伸缩的范围和阈值 | `inference/vllm-base.yaml` 里的 `ScaledObject` |
| 已上线的模型和 API 密钥 | `platform/gateway/litellm.yaml` |
| 各组件版本 | `Makefile` |

## 检查

```bash
make validate   # terraform fmt 和 validate、YAML 解析；不需要 AWS 凭证
```

## 文档

- [docs/capacity.zh-CN.md](docs/capacity.zh-CN.md)：配额、Capacity Block、模型与 GPU 的对应关系
- [docs/model-lifecycle.zh-CN.md](docs/model-lifecycle.zh-CN.md)：数据集 → 微调 → 评测 → 上线
- [docs/operations.zh-CN.md](docs/operations.zh-CN.md)：突发训练池、升级、故障排查、已知缺口
