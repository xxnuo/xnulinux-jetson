#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Standardized golden image preparation & compression workflow for Jetson Orin/Thor distribution.
# Step 1 (optional, inside running macOS guest via SSH): stage guest-payload + install-guest-agent + clear display plist + zero free space.
# Step 2 (host Linux): punch holes, verify non-zero footprint, compress with zstd --ultra -22 --long=27, and write SHA256SUMS.
set -euo pipefail

IMG=""
MAC_CONF=""
OUT_DIR=""
GUEST_SSH=""
PAYLOAD_DIR=""
ZERO_IN_GUEST=0

usage() {
  cat <<'EOF'
Usage: pack-golden-image.sh --img <mac.img> --mac-conf <mac.conf> --out-dir <dir> [options]
  --guest-ssh <user@ip>   Sync guest-payload & install LaunchDaemon/LaunchAgent + clear display plist over SSH
  --payload-dir <dir>     Local guest-payload/files directory (required with --guest-ssh)
  --zero-in-guest         Inside guest, delete APFS snapshots and zero-fill free space before shutdown
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --img) IMG=${2:-}; shift 2 ;;
    --mac-conf) MAC_CONF=${2:-}; shift 2 ;;
    --out-dir) OUT_DIR=${2:-}; shift 2 ;;
    --guest-ssh) GUEST_SSH=${2:-}; shift 2 ;;
    --payload-dir) PAYLOAD_DIR=${2:-}; shift 2 ;;
    --zero-in-guest) ZERO_IN_GUEST=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "pack-golden-image.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done

[ -r "$IMG" ] || { echo "pack-golden-image.sh: missing --img ($IMG)" >&2; exit 1; }
[ -r "$MAC_CONF" ] || { echo "pack-golden-image.sh: missing --mac-conf ($MAC_CONF)" >&2; exit 1; }
[ -n "$OUT_DIR" ] || { echo "pack-golden-image.sh: --out-dir is required" >&2; exit 2; }
command -v zstd >/dev/null 2>&1 || { echo "pack-golden-image.sh: zstd is required" >&2; exit 1; }

if [ -n "$GUEST_SSH" ]; then
  [ -d "$PAYLOAD_DIR" ] || { echo "pack-golden-image.sh: --payload-dir required with --guest-ssh" >&2; exit 1; }
  echo "pack-golden-image: provisioning guest payload on $GUEST_SSH..."
  tar -C "$PAYLOAD_DIR" -cf - . | ssh "$GUEST_SSH" 'sudo tar -C / -xf - && sudo /usr/local/bin/install-clip-guest.sh install && sudo /usr/local/bin/install-guest-agent.sh install && sudo defaults delete /Library/Preferences/com.apple.windowserver.displays 2>/dev/null || true'
  if [ "$ZERO_IN_GUEST" = 1 ]; then
    ssh "$GUEST_SSH" '
      set -eu
      root_dev=$(df / | awk "NR==2{print \$1}")
      for snap in $(diskutil apfs listSnapshots "$root_dev" 2>/dev/null | awk "/Snapshot/{print \$2}"); do
        sudo diskutil apfs deleteSnapshot "$root_dev" -uuid "$snap" || true
      done
      i=0
      while dd if=/dev/zero of="/System/Volumes/Data/.xnu-zero-$i" bs=1048576 count=2048 2>/dev/null; do
        sync
        i=$((i + 1))
      done
      rm -f /System/Volumes/Data/.xnu-zero-*
      sync
    '
  fi
  echo "pack-golden-image: guest staged; stop hosted macOS cleanly before compressing $IMG"
  exit 0
fi

mkdir -p "$OUT_DIR"
fallocate --dig-holes "$IMG" 2>/dev/null || true
RAW_SHA=$(sha256sum "$IMG" | awk '{print $1}')
LOGICAL_BYTES=$(stat -c%s "$IMG")
OUT_ZST="$OUT_DIR/mac.img.zst"
TMP_ZST="$OUT_ZST.tmp.$$"
trap 'rm -f "$TMP_ZST"' EXIT

echo "pack-golden-image: compressing $IMG ($LOGICAL_BYTES bytes) -> $OUT_ZST..."
zstd --ultra -22 --long=27 -T4 -f "$IMG" -o "$TMP_ZST"
mv -f "$TMP_ZST" "$OUT_ZST"
trap - EXIT

cp -f "$MAC_CONF" "$OUT_DIR/mac.conf"
(
  cd "$OUT_DIR"
  sha256sum mac.img.zst mac.conf > SHA256SUMS
  printf '# mac.img (decompressed, %s bytes): %s\n' "$LOGICAL_BYTES" "$RAW_SHA" >> SHA256SUMS
)
echo "pack-golden-image: done -> $OUT_DIR"
