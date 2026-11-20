#!/usr/bin/env bash
# Run every candidate through the reference runtime (transformers, fp16, MPS, greedy).
# Usage: run_reference.sh DATA_DIR MODELS_DIR OUT_DIR [model-dir-name ...]
# MODELS_DIR holds one Hugging Face snapshot per model (see README for the download commands).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
data="$1/prepared"; models="$2"; out="$3"; shift 3
names=("$@")
if [ ${#names[@]} -eq 0 ]; then
  names=(oai-large-v3 oai-large-v3-turbo fn-large-v3 fn-large-v2 fn-medium gaik-large-v3-fi-dialects mozilla-turbo-fi)
fi
for m in "${names[@]}"; do
  uv run --script "$here/transcribe_hf.py" --model "$models/$m" --name "$m" --out-dir "$out" \
    --manifest "$data/fleurs.jsonl" "$data/voxpopuli.jsonl" "$data/skn.jsonl" \
               "$data/longform.jsonl" "$data/silence.jsonl" "$data/pauses.jsonl" 2>&1 \
    | grep -v -E "logits processor|Warning|warn" || true
done
