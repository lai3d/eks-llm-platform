# Model lifecycle

English | [简体中文](model-lifecycle.zh-CN.md)

```
dataset in S3 ─▶ LoRA job ─▶ adapter in S3 ─▶ eval job ─▶ gateway model list ─▶ traffic
                    │                             │
                 (Kueue: lowest priority)     (compare with the current adapter)
```

## S3 layout

```
<models bucket>
  base/<base-model>/                 base weights, HF format
  adapters/<base-model>/<name>/      LoRA adapters; synced into vllm-base every minute
  full/<name>/                       full fine-tunes; one vLLM deployment each

<artifacts bucket>
  datasets/<dataset>/train.jsonl     {"messages": [...]} or {"text": "..."} per line
  datasets/<dataset>/eval.jsonl
  checkpoints/<job>/                 expired automatically (checkpoint_retention_days)
  eval/<run>/<eval-set>/metrics.json
```

Adapter names are the model names clients call, so treat them as immutable and
versioned: `support-bot-v3`, not `support-bot`. Upload a new version under a new
name instead of overwriting.

## 1. Fine-tune

Use [`training/jobs/lora.yaml`](../training/jobs/lora.yaml). The job waits in the
`lora` queue until a shared GPU is free. If inference later needs that GPU, Kueue
suspends the job; when it is readmitted it resumes from the last checkpoint.

```bash
kubectl -n training get jobs,workloads     # QUEUED / ADMITTED / FINISHED
kubectl -n training logs -f job/lora-$RUN
```

## 2. Evaluate

Use [`training/jobs/eval.yaml`](../training/jobs/eval.yaml) with a fixed eval set
that is never used for training. Run it once against the bare base model
(`ADAPTER=`) to get a baseline, then against each candidate.

The built-in metric is eval loss and perplexity. That catches a broken training
run but says little about task quality: add task-specific checks (exact match,
an LLM judge, human review of a sample) before anything customer-facing.

## 3. Serve

The adapter is already on every `vllm-base` replica within a minute of the
training job finishing; vLLM loads it into memory on first request. To make it
callable, add it to `model_list` in `platform/gateway/litellm.yaml` and apply.
Removing the entry takes it out of service without touching S3.

vLLM only loads an adapter whose `adapter_config.json` names the served base
model (`base_model_name_or_path: base`). `train.py` writes this for you; adapters
trained elsewhere need that field edited before upload.

## When to full fine-tune

Every full fine-tune needs its own vLLM deployment and its own copy of the
weights in GPU memory, so serving cost grows linearly with the number of models.
The rule this platform assumes:

1. Start with LoRA. Raise the rank (`--lora-r 64`) before giving up on it.
2. Full fine-tune only when eval shows LoRA cannot reach the target.
3. Serve the result with [`inference/vllm-standalone.yaml`](../inference/vllm-standalone.yaml)
   and retire it when a LoRA on a newer base matches it.

## Rollback

Point clients (or the gateway alias) back at the previous adapter name. Old
adapters stay in S3 and on disk; nothing needs to be redeployed.
