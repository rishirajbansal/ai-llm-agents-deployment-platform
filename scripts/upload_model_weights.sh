#!/usr/bin/env bash
# Download a model from Hugging Face on your machine and upload it to the gpu-inference weights bucket.
# The GPU tasks have no internet route, so weights always come from S3.
#
#   scripts/upload_model_weights.sh Qwen/Qwen3-8B s3://<bucket>/models/qwen3-8b/
#   (or: make gpu-weights ENV=dev HF_MODEL=Qwen/Qwen3-8B)
#
# Needs: pip install -U "huggingface_hub[cli]" ; aws CLI. Gated models need `hf auth login` first.
# Only safetensors, configs and tokenizer files are uploaded (no .bin/.pth duplicates, no README images).
set -euo pipefail

HF_MODEL="${1:?usage: $0 <hf-repo-id> <s3://bucket/prefix/>}"
S3_URI="${2:?usage: $0 <hf-repo-id> <s3://bucket/prefix/>}"
REVISION="${REVISION:-main}"
WORKDIR="${WORKDIR:-$HOME/.cache/llm-platform/weights/${HF_MODEL//\//--}}"

echo ">> downloading $HF_MODEL@$REVISION to $WORKDIR"
hf download "$HF_MODEL" --revision "$REVISION" --local-dir "$WORKDIR" \
  --include "*.safetensors" "*.json" "*.txt" "*.model" "*.tiktoken" "*.jinja"

test -f "$WORKDIR/config.json" || { echo "no config.json in $WORKDIR: not a Hugging Face model folder" >&2; exit 1; }

echo ">> uploading to $S3_URI"
aws s3 sync "$WORKDIR" "$S3_URI" --delete --only-show-errors \
  --exclude ".cache/*" --exclude ".gitattributes"

echo ">> done: $(aws s3 ls "$S3_URI" --recursive --summarize | tail -2 | tr '\n' ' ')"
echo "   revision: $REVISION (record it in docs/ when you change models)"
