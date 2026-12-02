#!/bin/bash
# Runs before every embeddings-worker start (see run-service.sh).
#   - Installs the release's embedder (a uv project) into EMBEDDER_PATH's venv.
#   - Downloads the model at EMBEDDING_MODEL_REVISION into EMBEDDING_MODEL_DIR when it isn't there.
set -euo pipefail

: "${EMBEDDER_PATH:?} ${EMBEDDING_MODEL_DIR:?} ${EMBEDDING_MODEL:?}"
: "${EMBEDDING_MODEL_REPO:?} ${EMBEDDING_MODEL_REVISION:?}"

# EMBEDDING_MODEL is what consumers compare to decide whether to re-embed, so it has to change
# whenever the revision does.
short_revision=$(echo "$EMBEDDING_MODEL_REVISION" | cut -c1-7)
case "$EMBEDDING_MODEL" in
  *"@$short_revision") ;;
  *) echo "embedder: EMBEDDING_MODEL ($EMBEDDING_MODEL) must end in @$short_revision" >&2 && exit 1 ;;
esac

release_embedder="$(dirname "$SERVICE_DATA")/current/embedder"
[ -d "$release_embedder" ] || { echo "embedder: the release has no embedder/" >&2 && exit 1; }
venv=${EMBEDDER_PATH%/bin/embedder}
[ "$venv" != "$EMBEDDER_PATH" ] || { echo "embedder: EMBEDDER_PATH must end in /bin/embedder" >&2 && exit 1; }

# A no-op unless the release's lockfile changed.
UV_PROJECT_ENVIRONMENT="$venv" uv sync --project "$release_embedder" \
  --frozen --no-dev --no-editable --compile-bytecode --quiet
# The first import after an install is slow (macOS checks the new native libraries), so pay it here
# rather than while the worker waits for the embedder. Its output is only shown if it fails.
if ! import_output=$("$venv/bin/python" -c 'import mlx.core, mlx_embeddings, tokenizers' 2>&1); then
  echo "embedder: importing mlx, mlx_embeddings and tokenizers failed:" >&2
  echo "$import_output" >&2
  exit 1
fi

if [ "$(cat "$EMBEDDING_MODEL_DIR/.revision" 2> /dev/null)" != "$EMBEDDING_MODEL_REVISION" ]; then
  echo "embedder: downloading $EMBEDDING_MODEL_REPO@$EMBEDDING_MODEL_REVISION"
  rm -rf "$EMBEDDING_MODEL_DIR.part"
  mkdir -p "$(dirname "$EMBEDDING_MODEL_DIR")"
  # Only what the embedder reads: the weights, their config and the tokenizer.
  "$venv/bin/hf" download "$EMBEDDING_MODEL_REPO" config.json model.safetensors tokenizer.json \
    --revision "$EMBEDDING_MODEL_REVISION" --local-dir "$EMBEDDING_MODEL_DIR.part" --quiet > /dev/null
  echo "$EMBEDDING_MODEL_REVISION" > "$EMBEDDING_MODEL_DIR.part/.revision"
  rm -rf "$EMBEDDING_MODEL_DIR"
  mv "$EMBEDDING_MODEL_DIR.part" "$EMBEDDING_MODEL_DIR"
fi
