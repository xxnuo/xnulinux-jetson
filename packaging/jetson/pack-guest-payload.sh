#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Assemble /opt/xnulinux/guest-payload (files/ + manifest.json) for silent guest hot-update.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)

VERSION=""
STAGING_DIR=""
OUT_DIR=""
MOCK=0

usage() {
  cat <<'EOF'
Usage: pack-guest-payload.sh --version <ver> [--staging-dir <dir>] --output-dir <dir> [--mock]

Staging directory layout (optional; repo scripts are always included):
  <staging-dir>/XnuCpuMetal.bundle/...
  <staging-dir>/libxnu_m2v.dylib
  <staging-dir>/libxnu_m2v_local.dylib
  <staging-dir>/libvulkan_virtio.dylib
  <staging-dir>/XnuVideoDecoder.bundle/...
  <staging-dir>/XnuAudio.driver/...
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --version) VERSION=${2:-}; shift 2 ;;
    --staging-dir) STAGING_DIR=${2:-}; shift 2 ;;
    --output-dir) OUT_DIR=${2:-}; shift 2 ;;
    --mock) MOCK=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "pack-guest-payload.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done

[ -n "$VERSION" ] || { echo "pack-guest-payload.sh: --version is required" >&2; exit 2; }
[ -n "$OUT_DIR" ] || { echo "pack-guest-payload.sh: --output-dir is required" >&2; exit 2; }

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR/files"

if [ "$MOCK" = 1 ]; then
  mkdir -p "$OUT_DIR/files/Library/GPUBundles/XnuCpuMetal.bundle/Contents/MacOS"
  printf 'mock-metal-%s\n' "$VERSION" > "$OUT_DIR/files/Library/GPUBundles/XnuCpuMetal.bundle/Contents/MacOS/XnuCpuMetal"
fi

if [ -n "$STAGING_DIR" ] && [ -d "$STAGING_DIR" ]; then
  if [ -d "$STAGING_DIR/XnuCpuMetal.bundle" ]; then
    mkdir -p "$OUT_DIR/files/Library/GPUBundles"
    cp -a "$STAGING_DIR/XnuCpuMetal.bundle" "$OUT_DIR/files/Library/GPUBundles/"
  fi
  for lib in libxnu_m2v.dylib libxnu_m2v_local.dylib libvulkan_virtio.dylib; do
    if [ -f "$STAGING_DIR/$lib" ]; then
      mkdir -p "$OUT_DIR/files/usr/local/lib"
      cp -a "$STAGING_DIR/$lib" "$OUT_DIR/files/usr/local/lib/"
    fi
  done
  if [ -d "$STAGING_DIR/XnuVideoDecoder.bundle" ]; then
    mkdir -p "$OUT_DIR/files/Library/Video/Plug-Ins"
    cp -a "$STAGING_DIR/XnuVideoDecoder.bundle" "$OUT_DIR/files/Library/Video/Plug-Ins/"
  fi
  if [ -d "$STAGING_DIR/XnuAudio.driver" ]; then
    mkdir -p "$OUT_DIR/files/Library/Audio/Plug-Ins/HAL"
    cp -a "$STAGING_DIR/XnuAudio.driver" "$OUT_DIR/files/Library/Audio/Plug-Ins/HAL/"
  fi
fi

mkdir -p "$OUT_DIR/files/usr/local/bin"
cp -f "$REPO_ROOT/tools/hosted/xnu-clip-guest.pl" "$OUT_DIR/files/usr/local/bin/xnu-clip-guest.pl"
cp -f "$REPO_ROOT/tools/hosted/install-clip-guest.sh" "$OUT_DIR/files/usr/local/bin/install-clip-guest.sh"
cp -f "$REPO_ROOT/tools/hosted/xnu-guest-agent.pl" "$OUT_DIR/files/usr/local/bin/xnu-guest-agent.pl"
cp -f "$REPO_ROOT/tools/hosted/install-guest-agent.sh" "$OUT_DIR/files/usr/local/bin/install-guest-agent.sh"
cp -f "$REPO_ROOT/tools/hosted/display-srgb.sh" "$OUT_DIR/files/usr/local/bin/display-srgb.sh"
cp -f "$REPO_ROOT/scripts/macos-dev-tune.sh" "$OUT_DIR/files/usr/local/bin/macos-dev-tune.sh"
chmod 0755 "$OUT_DIR/files/usr/local/bin/"*.pl "$OUT_DIR/files/usr/local/bin/"*.sh

python3 - "$VERSION" "$OUT_DIR" <<'PY'
import hashlib
import json
import os
import sys

version, out_dir = sys.argv[1], sys.argv[2]
files_root = os.path.join(out_dir, "files")
entries = []

def classify_action(target: str) -> str:
    if target.startswith(("/Library/GPUBundles/", "/Library/Video/Plug-Ins/", "/usr/local/lib/")):
        return "reboot-required"
    if target.startswith("/Library/Audio/Plug-Ins/HAL/"):
        return "audio-restart"
    if target in ("/usr/local/bin/xnu-clip-guest.pl", "/usr/local/bin/install-clip-guest.sh"):
        return "clip-restart"
    return "none"

for dirpath, _, filenames in os.walk(files_root):
    for name in sorted(filenames):
        full = os.path.join(dirpath, name)
        if os.path.islink(full):
            continue
        rel = os.path.relpath(full, files_root).replace(os.sep, "/")
        target = "/" + rel
        h = hashlib.sha256()
        with open(full, "rb") as f:
            while True:
                chunk = f.read(65536)
                if not chunk:
                    break
                h.update(chunk)
        mode = "0755" if os.access(full, os.X_OK) else "0644"
        entries.append({
            "src": rel,
            "target": target,
            "sha256": h.hexdigest(),
            "mode": mode,
            "owner": "root:wheel",
            "action": classify_action(target),
        })

entries.sort(key=lambda e: e["target"])
manifest = {
    "schema": 1,
    "version": version,
    "files": entries,
}
with open(os.path.join(out_dir, "manifest.json"), "w", encoding="utf-8") as mf:
    json.dump(manifest, mf, indent=2)
    mf.write("\n")
print(f"pack-guest-payload: version={version} files={len(entries)}")
PY
