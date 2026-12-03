"""Fine-tune or evaluate a causal LM.

One script for every job template:

  LoRA / QLoRA    python train.py --mode lora --base-model-name base ...
  full fine-tune  torchrun --nproc_per_node 8 train.py --mode full ...
  eval only       python train.py --eval-only --adapter-dir ... --eval-file ...

Datasets are JSONL with either {"messages": [{"role": ..., "content": ...}, ...]}
(formatted with the tokenizer's chat template) or {"text": "..."}.

Training resumes from the newest complete checkpoint in --checkpoint-dir, so a
preempted or interrupted job continues where it stopped when it is rescheduled.
"""

import argparse
import json
import math
import os
from pathlib import Path

import torch
from datasets import load_dataset
from transformers import (
    AutoModelForCausalLM,
    AutoTokenizer,
    DataCollatorForLanguageModeling,
    Trainer,
    TrainingArguments,
)


def parse_args():
    p = argparse.ArgumentParser()
    p.add_argument("--mode", choices=["lora", "full"], default="lora")
    p.add_argument("--base-model-dir", default="/work/base")
    p.add_argument(
        "--base-model-name",
        default="base",
        help="Name the base model is served under. Written into adapter_config.json; "
        "vLLM only loads an adapter whose base name matches its served model name.",
    )
    p.add_argument("--train-file", default="/work/data/train.jsonl")
    p.add_argument("--eval-file", default=None)
    p.add_argument("--checkpoint-dir", default=os.environ.get("CHECKPOINT_DIR", "/work/checkpoints"))
    p.add_argument("--output-dir", default=os.environ.get("OUTPUT_DIR", "/work/output"))
    p.add_argument("--adapter-dir", default=None, help="Adapter to load for --eval-only.")
    p.add_argument("--eval-only", action="store_true")

    p.add_argument("--epochs", type=float, default=3.0)
    p.add_argument("--learning-rate", type=float, default=None, help="Default: 2e-4 for LoRA, 1e-5 for full.")
    p.add_argument("--batch-size", type=int, default=4, help="Per GPU.")
    p.add_argument("--grad-accum", type=int, default=4)
    p.add_argument("--max-length", type=int, default=2048)
    p.add_argument("--save-steps", type=int, default=200)
    p.add_argument("--keep-checkpoints", type=int, default=2)

    p.add_argument("--lora-r", type=int, default=16)
    p.add_argument("--lora-alpha", type=int, default=32)
    p.add_argument("--lora-dropout", type=float, default=0.05)
    p.add_argument("--qlora", action="store_true", help="Load the base model in 4-bit (single GPU).")
    return p.parse_args()


def load_split(path, tokenizer, max_length):
    ds = load_dataset("json", data_files=path, split="train")

    def encode(row):
        if row.get("messages"):
            text = tokenizer.apply_chat_template(row["messages"], tokenize=False)
        else:
            text = row["text"]
        return tokenizer(text, truncation=True, max_length=max_length)

    return ds.map(encode, remove_columns=ds.column_names)


def latest_complete_checkpoint(checkpoint_dir):
    """Newest checkpoint that finished writing.

    Checkpoints are copied to S3 while training runs, so the newest directory
    may be half-written. trainer_state.json is the last file the Trainer writes.
    """
    candidates = []
    for d in Path(checkpoint_dir).glob("checkpoint-*"):
        if (d / "trainer_state.json").exists():
            candidates.append((int(d.name.split("-")[-1]), d))
    return str(max(candidates)[1]) if candidates else None


def load_model(args):
    kwargs = {"torch_dtype": torch.bfloat16}
    if args.qlora:
        from transformers import BitsAndBytesConfig

        kwargs["quantization_config"] = BitsAndBytesConfig(
            load_in_4bit=True,
            bnb_4bit_quant_type="nf4",
            bnb_4bit_compute_dtype=torch.bfloat16,
        )
        kwargs["device_map"] = {"": 0}
    model = AutoModelForCausalLM.from_pretrained(args.base_model_dir, **kwargs)

    if args.eval_only:
        # An empty adapter directory means "score the bare base model".
        if args.adapter_dir and (Path(args.adapter_dir) / "adapter_config.json").exists():
            from peft import PeftModel

            model = PeftModel.from_pretrained(model, args.adapter_dir)
        return model

    if args.mode == "lora":
        from peft import LoraConfig, get_peft_model, prepare_model_for_kbit_training

        if args.qlora:
            model = prepare_model_for_kbit_training(model)
        model = get_peft_model(
            model,
            LoraConfig(
                task_type="CAUSAL_LM",
                r=args.lora_r,
                lora_alpha=args.lora_alpha,
                lora_dropout=args.lora_dropout,
                target_modules="all-linear",
            ),
        )
        model.print_trainable_parameters()
    return model


def write_metrics(output_dir, metrics):
    Path(output_dir).mkdir(parents=True, exist_ok=True)
    if "eval_loss" in metrics:
        metrics["eval_perplexity"] = math.exp(min(metrics["eval_loss"], 20))
    with open(Path(output_dir) / "metrics.json", "w") as f:
        json.dump(metrics, f, indent=2)
    print(json.dumps(metrics))


def main():
    args = parse_args()

    tokenizer = AutoTokenizer.from_pretrained(args.base_model_dir)
    if tokenizer.pad_token is None:
        tokenizer.pad_token = tokenizer.eos_token

    model = load_model(args)
    eval_ds = load_split(args.eval_file, tokenizer, args.max_length) if args.eval_file else None
    train_ds = None if args.eval_only else load_split(args.train_file, tokenizer, args.max_length)

    lr = args.learning_rate or (2e-4 if args.mode == "lora" else 1e-5)
    trainer = Trainer(
        model=model,
        args=TrainingArguments(
            output_dir=args.checkpoint_dir,
            num_train_epochs=args.epochs,
            learning_rate=lr,
            lr_scheduler_type="cosine",
            warmup_ratio=0.03,
            per_device_train_batch_size=args.batch_size,
            per_device_eval_batch_size=args.batch_size,
            gradient_accumulation_steps=args.grad_accum,
            bf16=True,
            gradient_checkpointing=args.mode == "full",
            logging_steps=10,
            save_strategy="steps",
            save_steps=args.save_steps,
            save_total_limit=args.keep_checkpoints,
            ddp_find_unused_parameters=False,
            report_to="none",
        ),
        train_dataset=train_ds,
        eval_dataset=eval_ds,
        data_collator=DataCollatorForLanguageModeling(tokenizer, mlm=False),
    )

    if args.eval_only:
        write_metrics(args.output_dir, trainer.evaluate())
        return

    resume = latest_complete_checkpoint(args.checkpoint_dir)
    if resume:
        print(f"Resuming from {resume}")
    result = trainer.train(resume_from_checkpoint=resume)

    metrics = dict(result.metrics)
    if eval_ds is not None:
        metrics.update(trainer.evaluate())

    # Under DDP every rank reaches this point; only rank 0 writes the result.
    if trainer.is_world_process_zero():
        trainer.save_model(args.output_dir)
        tokenizer.save_pretrained(args.output_dir)
        if args.mode == "lora":
            cfg_path = Path(args.output_dir) / "adapter_config.json"
            cfg = json.loads(cfg_path.read_text())
            cfg["base_model_name_or_path"] = args.base_model_name
            cfg_path.write_text(json.dumps(cfg, indent=2))
        write_metrics(args.output_dir, metrics)


if __name__ == "__main__":
    main()
