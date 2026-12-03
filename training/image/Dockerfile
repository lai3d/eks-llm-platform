# Training image shared by LoRA, full fine-tune and eval jobs.
#
#   docker build -t <registry>/llm-train:<tag> training/image
#
# For the multi-node burst pool, build on an AWS Deep Learning Container for
# PyTorch training instead: those ship the EFA stack and the NCCL OFI plugin,
# which this default base does not.
#   docker build --build-arg BASE_IMAGE=<pytorch-training DLC URI> ...
ARG BASE_IMAGE=pytorch/pytorch:2.6.0-cuda12.4-cudnn9-runtime
FROM ${BASE_IMAGE}

# Pin these (or use a lock file) once you have a combination that works for you.
RUN pip install --no-cache-dir \
      transformers \
      peft \
      datasets \
      accelerate \
      bitsandbytes \
      awscli

WORKDIR /app
COPY train.py entrypoint.sh /app/
RUN chmod +x /app/entrypoint.sh

ENV HF_HUB_OFFLINE=1 \
    TOKENIZERS_PARALLELISM=false \
    PYTHONUNBUFFERED=1

ENTRYPOINT ["/app/entrypoint.sh"]
