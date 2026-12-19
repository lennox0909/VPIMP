#!/usr/bin/env bash
set -euo pipefail

# Downloads Apple's official Core ML Depth Anything V2 Small (FP16) model
# directly from Hugging Face (no git-lfs required) into IINAVision/Resources/Models/.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VISIONOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
MODELS_DIR="$VISIONOS_DIR/IINAVision/Resources/Models"
TARGET_PKG="$MODELS_DIR/DepthAnythingV2SmallF16.mlpackage"

mkdir -p "$MODELS_DIR"

echo "==> Downloading Apple Core ML DepthAnythingV2SmallF16.mlpackage from Hugging Face..."

python3 - "$TARGET_PKG" << 'PYEOF'
import json, os, sys, urllib.request, urllib.parse

target_pkg = sys.argv[1]
repo = "apple/coreml-depth-anything-v2-small"
root_path = "DepthAnythingV2SmallF16.mlpackage"

def fetch_tree(path):
    url = f"https://huggingface.co/api/models/{repo}/tree/main/{urllib.parse.quote(path)}"
    req = urllib.request.Request(url, headers={"User-Agent": "IINA-Vision/1.0"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read().decode("utf-8"))

files = []
queue = [root_path]
while queue:
    cur = queue.pop(0)
    for item in fetch_tree(cur):
        if item["type"] == "directory":
            queue.append(item["path"])
        elif item["type"] == "file":
            files.append((item["path"], item.get("size", 0)))

if not files:
    raise RuntimeError("No files found in DepthAnythingV2SmallF16.mlpackage")

for rel_path, size in files:
    sub_rel = rel_path[len(root_path) + 1:]
    dest = os.path.join(target_pkg, sub_rel)
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    if os.path.exists(dest) and size > 0 and os.path.getsize(dest) == size:
        print(f"  [skip] {sub_rel} ({size} bytes)")
        continue
    dl_url = f"https://huggingface.co/{repo}/resolve/main/{urllib.parse.quote(rel_path)}"
    print(f"  [get]  {sub_rel} ({size / (1024*1024):.2f} MB)" if size > 1024*1024 else f"  [get]  {sub_rel} ({size} bytes)")
    req = urllib.request.Request(dl_url, headers={"User-Agent": "IINA-Vision/1.0"})
    with urllib.request.urlopen(req, timeout=180) as resp, open(dest, "wb") as out:
        while True:
            chunk = resp.read(256 * 1024)
            if not chunk:
                break
            out.write(chunk)

print(f"Downloaded {len(files)} files into {target_pkg}")
PYEOF

WEIGHT_FILE="$(find "$TARGET_PKG" -name "weight.bin" | head -n 1)"
if [ -z "$WEIGHT_FILE" ] || [ "$(stat -f%z "$WEIGHT_FILE")" -lt 10000000 ]; then
  echo "ERROR: Downloaded weight.bin is missing or unexpectedly small!" >&2
  exit 1
fi

echo "✅ Verified DepthAnythingV2SmallF16.mlpackage ($(du -sh "$TARGET_PKG" | awk '{print $1}'))"
