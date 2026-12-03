# 模型生命周期

[English](model-lifecycle.md) | 简体中文

```
S3 中的数据集 ─▶ LoRA 任务 ─▶ S3 中的适配器 ─▶ 评测任务 ─▶ 网关模型列表 ─▶ 流量
                    │                              │
             （Kueue：最低优先级）          （与当前适配器对比）
```

## S3 目录布局

```
<models 桶>
  base/<base-model>/                 基座权重，HF 格式
  adapters/<base-model>/<name>/      LoRA 适配器；每分钟同步到 vllm-base
  full/<name>/                       全量微调模型；每个对应一个 vLLM 部署

<artifacts 桶>
  datasets/<dataset>/train.jsonl     每行一条 {"messages": [...]} 或 {"text": "..."}
  datasets/<dataset>/eval.jsonl
  checkpoints/<job>/                 自动过期（checkpoint_retention_days）
  eval/<run>/<eval-set>/metrics.json
```

适配器的名字就是客户端调用时用的模型名，所以应当把它当作不可变且带版本的：用 `support-bot-v3`，不要用 `support-bot`。新版本用新名字上传，不要覆盖旧的。

## 1. 微调

使用 [`training/jobs/lora.yaml`](../training/jobs/lora.yaml)。任务在 `lora` 队列里等待，直到共享池有空闲 GPU。如果之后推理需要这张 GPU，Kueue 会挂起任务；重新准入后，它从最近的 checkpoint 继续。

```bash
kubectl -n training get jobs,workloads     # QUEUED / ADMITTED / FINISHED
kubectl -n training logs -f job/lora-$RUN
```

## 2. 评测

使用 [`training/jobs/eval.yaml`](../training/jobs/eval.yaml)，配一个固定的、从不用于训练的评测集。先对不带适配器的基座模型跑一次（`ADAPTER=`）得到基线，再对每个候选适配器各跑一次。

内置指标是评测 loss 和困惑度。它能发现训练是否跑坏了，但说明不了任务质量：在任何面向客户的场景上线之前，请加上针对任务的检查（精确匹配、LLM 评审、人工抽样审阅）。

## 3. 上线

训练任务完成后一分钟内，适配器就已经在每个 `vllm-base` 副本的本地磁盘上；vLLM 在第一次请求时把它加载进内存。要让它可以被调用，把它加入 `platform/gateway/litellm.yaml` 的 `model_list` 并应用。删除这一条就能下线，不需要动 S3。

vLLM 只加载 `adapter_config.json` 里写明了所服务基座模型的适配器（`base_model_name_or_path: base`）。`train.py` 会自动写入这个字段；在别处训练的适配器需要在上传前手动修改它。

## 什么时候做全量微调

每个全量微调模型都需要自己的 vLLM 部署，并在显存里占一份完整的权重，所以推理成本随模型数量线性增长。本平台默认的规则是：

1. 先用 LoRA。放弃之前先把秩调高（`--lora-r 64`）。
2. 只有评测表明 LoRA 达不到目标时，才做全量微调。
3. 用 [`inference/vllm-standalone.yaml`](../inference/vllm-standalone.yaml) 部署产出的模型；当更新的基座上的 LoRA 能达到同样效果时，把它下线。

## 回滚

让客户端（或网关里的别名）指回上一个适配器的名字即可。旧适配器仍在 S3 和本地磁盘上，不需要重新部署任何东西。
