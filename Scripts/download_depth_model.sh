#!/usr/bin/env bash
set -euo pipefail

# Downloads Apple's official Core ML Depth Anything V2 Small (FP16) model
# into IINAVision/Resources/Models/ so Xcode bundles it for Neural Engine inference.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODELS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)/IINAVision/Resources/Models"
mkdir -p "$MODELS_DIR"

echo "==> Downloading Apple Core ML DepthAnythingV2SmallF16.mlpackage from Hugging Face..."
if ! command -v git >/dev/null 2>&1; then
  echo "ERROR: git is required" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

git clone --depth 1 https://huggingface.co/apple/coreml-depth-anything-v2-small "$TMP_DIR/repo"
if [ -d "$TMP_DIR/repo/DepthAnythingV2SmallF16.mlpackage" ]; then
  rm -rf "$MODELS_DIR/DepthAnythingV2SmallF16.mlpackage"
  cp -R "$TMP_DIR/repo/DepthAnythingV2SmallF16.mlpackage" "$MODELS_DIR/"
  echo "✅ Installed DepthAnythingV2SmallF16.mlpackage into $MODELS_DIR"
  echo "Re-run 'xcodegen generate' in visionos/ so Xcode includes the Core ML model in the app bundle."
else
  echo "ERROR: DepthAnythingV2SmallF16.mlpackage not found in repository." >&2
  exit 1
fi
