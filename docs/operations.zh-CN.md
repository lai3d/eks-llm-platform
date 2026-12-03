# 运维

[English](operations.md) | 简体中文

## 突发训练池

多节点训练池只应当在一个 Capacity Block 的时长内存在。

1. 购买 Capacity Block。记下它的 ID、可用区和实例数。
2. 在 `terraform/terraform.tfvars` 里设置 `burst_capacity_reservation_id`、`burst_availability_zone` 和 `burst_node_count`。可用区必须是 VPC 已经覆盖的。
3. Capacity Block 开始时运行 `make burst-up`。它会创建节点组（带 EFA 和 cluster placement group）、关联到 artifacts 桶的 FSx for Lustre、EFA 设备插件以及 `burst` 队列。
4. 提交 [`training/jobs/burst-multinode.yaml`](../training/jobs/burst-multinode.yaml)，镜像要基于 AWS Deep Learning Container 构建（见 Dockerfile）。
5. 确认最终权重已在 `s3://<models>/full/<run>/`，然后运行 `make burst-down`。FSx 上的内容在写入时会自动导出到 S3，但销毁文件系统之前请先核对。

第一次正式训练之前，请确认 NCCL 确实在使用 EFA（设置 `NCCL_DEBUG=INFO`，在 NCCL 调试日志里查找 OFI 插件）。悄悄回退到 TCP 也能跑，但你花钱买的大部分性能就浪费了。

## 谁能拿到 GPU

| 优先级 | 工作负载 | 队列 | 是否可被抢占 |
|---|---|---|---|
| 1000 | 推理 | `inference` | 否 |
| 500 | 全量微调 | `full-finetune`、`burst` | 否（独立节点池） |
| 100 | LoRA、评测 | `lora` | 是，会被推理抢占 |

```bash
kubectl get clusterqueues                      # 每个队列的等待数和已准入数
kubectl -n training get workloads              # 任务为什么在等待
kubectl get nodeclaims -o wide                 # Karpenter 启动了哪些节点
```

要给各团队分配独立的预算，可以为每个团队创建一个 ClusterQueue，放进同一个 `cohortName`，把节点池的配额拆分给它们，并允许互相借用。

## 故障排查

| 现象 | 可能的原因 |
|---|---|
| Workload 一直是 `QUEUED` | 配额用尽。`kubectl describe workload` 会显示是哪种资源。 |
| Pod 已准入但 Pending，没有新节点出现 | 达到 Karpenter 上限、EC2 没有容量，或配额不足。`kubectl describe nodeclaim` 和 Karpenter 日志会说明是哪一种。 |
| 节点已就绪，但 pod 仍因 `nvidia.com/gpu` 而 Pending | 设备插件没有在该节点上运行；检查 DaemonSet 和 `llm-platform/gpu` 标签。 |
| vLLM 副本要很多分钟才 Ready | 从 S3 下载模型再加载。大模型属于正常现象；缩容的稳定窗口设得很长也是这个原因。 |
| 请求某个适配器时返回 "model not found" | 适配器还没同步过来，或者它的 `base_model_name_or_path` 不是 `base`。 |
| LoRA 任务从第 0 步重新开始 | 被抢占之前没有完整的 checkpoint 传到 S3。调小 `--save-steps` 或 `CHECKPOINT_SYNC_SECONDS`。 |

## 升级

版本固定在 `Makefile` 和 `terraform/*.tf` 里。在非生产集群上一次只升级一个组件：

- **Kubernetes：** 先查 Karpenter 的兼容性矩阵，再修改 `kubernetes_version`。
- **Karpenter、Kueue：** 阅读发布说明里的 CRD 变更；这两个项目在小版本之间仍会改动 API。
- **节点 AMI：** `al2023@latest` 意味着新节点会在新 AMI（以及新的 NVIDIA 驱动）发布后立刻用上它。生产环境请固定到带日期的别名。
- **vLLM：** 滚动更新之前，先测试 LoRA 加载和客户端的请求格式。

## 已知缺口

生产部署需要、但本仓库没有配置的东西：

- **网关的 Ingress 和 TLS。** LiteLLM 的 Service 只在集群内部可达。
- **网关的持久化状态。** LiteLLM 需要一个 Postgres 数据库来保存虚拟密钥、预算和用量历史；没有它就只能按配置文件运行。
- **Terraform 远程状态。** `terraform/versions.tf` 里有一段被注释掉的 S3 backend。
- **网络策略和 Pod 安全标准。**
- **镜像版本固定。** `aws-cli` 和 LiteLLM 的镜像用的是浮动标签。
- **成本分摊。** Kueue 和 DCGM 的指标能给出每个命名空间的 GPU 小时数；要做成内部结算，可以用 Kubecost 或自建 Grafana 面板。
- **更快的冷启动。** 权重是每个 pod 各自下载的。预先做好 EBS 快照或共享缓存卷，可以缩短副本的启动时间。
- **LoRA 秩的检查。** vLLM 会拒绝超过 `--max-lora-rank` 的适配器；目前没有机制阻止任务训练出这样的适配器。
