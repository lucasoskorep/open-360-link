#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CACHE_ROOT="${OPEN360_ML_CACHE:-/Volumes/1TB SSD/open-360-link-ml-cache}"
MODELS_DIR="$REPO_ROOT/macos/Open360LinkMenuBar/Models"
VENV_DIR="$CACHE_ROOT/.venv"
PYTHON_BIN="$VENV_DIR/bin/python"

VERIFY_ONLY=0
FORCE=0

for arg in "$@"; do
  case "$arg" in
    --verify) VERIFY_ONLY=1 ;;
    --force) FORCE=1 ;;
    -h|--help)
      echo "Usage: $0 [--verify] [--force]"
      echo "  --verify  Load compiled .mlmodelc bundles, verify manifest/hashes/finite outputs, benchmark M3 Max latency."
      echo "  --force   Re-convert and re-compile all models even if .mlmodelc bundles already exist."
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      echo "Usage: $0 [--verify] [--force]" >&2
      exit 1
      ;;
  esac
done

if [[ "$CACHE_ROOT" == /Volumes/1TB\ SSD* ]]; then
  if ! mount | grep -q "/Volumes/1TB SSD"; then
    echo "ERROR: /Volumes/1TB SSD is not mounted. Aborting to avoid writing ML caches to Macintosh HD." >&2
    exit 1
  fi
fi

mkdir -p "$CACHE_ROOT"/{uv-cache,hf-home,torch-home,tmp,mlpackages,weights,rvm_repo}
mkdir -p "$MODELS_DIR"

export UV_CACHE_DIR="$CACHE_ROOT/uv-cache"
export HF_HOME="$CACHE_ROOT/hf-home"
export TORCH_HOME="$CACHE_ROOT/torch-home"
export TMPDIR="$CACHE_ROOT/tmp"
export TOKENIZERS_PARALLELISM=false

if ! command -v uv >/dev/null 2>&1; then
  echo "ERROR: uv is required but was not found on PATH." >&2
  exit 1
fi

if ! command -v xcrun >/dev/null 2>&1 || ! xcrun --find coremlcompiler >/dev/null 2>&1; then
  echo "ERROR: xcrun coremlcompiler not found. Ensure Xcode Command Line Tools / Xcode are installed." >&2
  exit 1
fi

if [[ ! -x "$PYTHON_BIN" ]]; then
  echo "==> Creating uv virtualenv at $VENV_DIR..."
  if ! uv venv --python 3.11 "$VENV_DIR"; then
    echo "==> Python 3.11 venv creation failed; falling back to Python 3.12..."
    uv venv --python 3.12 "$VENV_DIR"
  fi
fi

if [[ "$VERIFY_ONLY" -eq 0 ]] || ! "$PYTHON_BIN" -c "import coremltools, numpy" >/dev/null 2>&1; then
  echo "==> Ensuring Python conversion dependencies in $VENV_DIR..."
  # coremltools 9.0's latest tested PyTorch release is 2.7.0; keep numpy<2 for compatibility.
  uv pip install --python "$PYTHON_BIN" \
    "numpy<2" \
    "torch==2.7.0" \
    "torchvision==0.22.0" \
    "coremltools>=8.0,<10.0" \
    "transformers" \
    "timm" \
    "huggingface_hub" \
    "pillow" \
    "requests"
fi

PY_ARGS=(
  --cache-dir "$CACHE_ROOT"
  --models-dir "$MODELS_DIR"
)
if [[ "$VERIFY_ONLY" -eq 1 ]]; then
  PY_ARGS+=(--verify)
fi
if [[ "$FORCE" -eq 1 ]]; then
  PY_ARGS+=(--force)
fi

exec "$PYTHON_BIN" "$REPO_ROOT/scripts/convert_coreml_models.py" "${PY_ARGS[@]}"
