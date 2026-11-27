#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# On a Mac: build universal (arm64 + arm64e) XnuAudio.driver AudioServerPlugIn bundle.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ARCHS=${ARCHS:-arm64 arm64e}
AUDIO_MARCH=${AUDIO_MARCH:-armv8.2-a+aes+sha2+pauth}
OUT=${OUT:-$HERE/dist}
DRV="$OUT/XnuAudio.driver"

rm -rf "$DRV"
mkdir -p "$DRV/Contents/MacOS"

SLICES=()
for ARCH in $ARCHS; do
  SLICE="$OUT/XnuAudio-$ARCH"
  clang -arch "$ARCH" -march="$AUDIO_MARCH" -O2 -Wall -Wextra -Werror \
    -bundle -Wl,-exported_symbol,_XnuAudioPlugInCreate \
    -framework CoreAudio -framework CoreFoundation \
    "$HERE/XnuAudioPlugIn.c" -o "$SLICE"
  SLICES+=("$SLICE")
done

lipo -create "${SLICES[@]}" -output "$DRV/Contents/MacOS/XnuAudio"
rm -f "${SLICES[@]}"
cp "$HERE/Info.plist" "$DRV/Contents/Info.plist"

for ARCH in $ARCHS; do
  BAD=$(otool -arch "$ARCH" -tv "$DRV/Contents/MacOS/XnuAudio" | grep -E '\b(eor3|bcax|rax1|xar)\b' || true)
  [ -z "$BAD" ] || { echo "SHA3 instruction emitted in $ARCH:" >&2; echo "$BAD" >&2; exit 1; }
done

codesign -s - --force "$DRV"
lipo -info "$DRV/Contents/MacOS/XnuAudio"
codesign -dvv "$DRV" 2>&1 | grep -E "Identifier|Format|Signature|Authority" || true
