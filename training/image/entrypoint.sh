#!/usr/bin/env bash
# Wraps the training command with S3 staging so jobs survive Spot interruption
# and Kueue preemption:
#   1. pull the base model, dataset and any earlier checkpoints
#   2. run the command, pushing checkpoints to S3 in the background
#   3. on success, push the final output
#
# Every *_S3 variable is optional; unset ones are skipped (the burst pool reads
# and writes FSx for Lustre directly instead).
#
#   BASE_S3        -> /work/base         base model (read)
#   DATASET_S3     -> /work/data         dataset prefix (read)
#   CHECKPOINT_S3 <-> $CHECKPOINT_DIR    checkpoints (read at start, written during the run)
#   OUTPUT_S3     <-  $OUTPUT_DIR        final adapter / weights / metrics (written on success)
set -euo pipefail

: "${CHECKPOINT_DIR:=/work/checkpoints}"
: "${OUTPUT_DIR:=/work/output}"
: "${CHECKPOINT_SYNC_SECONDS:=300}"
export CHECKPOINT_DIR OUTPUT_DIR

# In a multi-pod job only pod 0 uploads; the others just train.
is_leader() { [[ "${JOB_COMPLETION_INDEX:-0}" == "0" ]]; }

mkdir -p /work/base /work/data "$CHECKPOINT_DIR" "$OUTPUT_DIR"
aws configure set default.s3.max_concurrent_requests 64

[[ -n "${BASE_S3:-}" ]]       && aws s3 sync "$BASE_S3" /work/base --only-show-errors
[[ -n "${DATASET_S3:-}" ]]    && aws s3 sync "$DATASET_S3" /work/data --only-show-errors
[[ -n "${CHECKPOINT_S3:-}" ]] && aws s3 sync "$CHECKPOINT_S3" "$CHECKPOINT_DIR" --only-show-errors

push_checkpoints() {
  if [[ -n "${CHECKPOINT_S3:-}" ]] && is_leader; then
    aws s3 sync "$CHECKPOINT_DIR" "$CHECKPOINT_S3" --delete --only-show-errors || true
  fi
}

"$@" &
train_pid=$!

# Forward termination to the trainer, then save whatever checkpoints exist.
trap 'kill -TERM "$train_pid" 2>/dev/null || true' TERM INT

(
  while kill -0 "$train_pid" 2>/dev/null; do
    sleep "$CHECKPOINT_SYNC_SECONDS"
    push_checkpoints
  done
) &
sync_pid=$!

status=0
wait "$train_pid" || status=$?
# A trapped signal interrupts `wait`; wait again for the trainer to really exit.
if kill -0 "$train_pid" 2>/dev/null; then
  wait "$train_pid" || status=$?
fi
kill "$sync_pid" 2>/dev/null || true
push_checkpoints

if [[ "$status" -eq 0 && -n "${OUTPUT_S3:-}" ]] && is_leader; then
  aws s3 sync "$OUTPUT_DIR" "$OUTPUT_S3" --only-show-errors
fi

exit "$status"
