#!/bin/bash
# SPDX-License-Identifier: MIT
# On a Mac: build universal (arm64 + arm64e) XnuVideoDecoder.bundle and vt-probe.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ARCHS=${ARCHS:-arm64 arm64e}
VDEC_MARCH=${VDEC_MARCH:-armv8.2-a+aes+sha2+pauth}
OUT=${OUT:-$HERE/dist}
BND="$OUT/XnuVideoDecoder.bundle"

rm -rf "$BND" "$OUT/vt-probe"
mkdir -p "$BND/Contents/MacOS"

SLICES=()
PROBE_SLICES=()
for ARCH in $ARCHS; do
  SLICE="$OUT/XnuVideoDecoder-$ARCH"
  clang -arch "$ARCH" -march="$VDEC_MARCH" -O2 -Wall -Wextra -Werror \
    -bundle \
    -Wl,-exported_symbol,_XnuNVDECH264Decoder_CreateInstance \
    -Wl,-exported_symbol,_XnuNVDECHEVCDecoder_CreateInstance \
    -Wl,-exported_symbol,_XnuNVDECVP9Decoder_CreateInstance \
    -Wl,-exported_symbol,_XnuNVDECAV1Decoder_CreateInstance \
    -framework VideoToolbox -framework CoreMedia -framework CoreVideo \
    -framework CoreFoundation -framework IOKit \
    "$HERE/XnuVideoDecoder.c" -o "$SLICE"
  SLICES+=("$SLICE")

  PSLICE="$OUT/vt-probe-$ARCH"
  clang -arch "$ARCH" -march="$VDEC_MARCH" -O2 -Wall -Wextra -Werror -fobjc-arc \
    -framework AVFoundation -framework CoreMedia -framework CoreVideo \
    -framework Foundation -framework VideoToolbox \
    "$HERE/vt-probe.m" -o "$PSLICE"
  PROBE_SLICES+=("$PSLICE")
done

lipo -create "${SLICES[@]}" -output "$BND/Contents/MacOS/XnuVideoDecoder"
lipo -create "${PROBE_SLICES[@]}" -output "$OUT/vt-probe"
rm -f "${SLICES[@]}" "${PROBE_SLICES[@]}"
cp "$HERE/Info.plist" "$BND/Contents/Info.plist"

for ARCH in $ARCHS; do
  BAD=$(otool -arch "$ARCH" -tv "$BND/Contents/MacOS/XnuVideoDecoder" | grep -E '\b(eor3|bcax|rax1|xar)\b' || true)
  [ -z "$BAD" ] || { echo "SHA3 instruction emitted in $ARCH:" >&2; echo "$BAD" >&2; exit 1; }
  BADP=$(otool -arch "$ARCH" -tv "$OUT/vt-probe" | grep -E '\b(eor3|bcax|rax1|xar)\b' || true)
  [ -z "$BADP" ] || { echo "SHA3 instruction emitted in vt-probe $ARCH:" >&2; echo "$BADP" >&2; exit 1; }
done

codesign -s - --force "$BND"
codesign -s - --force "$OUT/vt-probe"

echo "=== dyld_info arm64e fixups (vtable PAC check) ==="
FIXUPS=$(dyld_info -arch arm64e -fixups "$BND/Contents/MacOS/XnuVideoDecoder" | grep "auth-rebase")
echo "$FIXUPS"
echo "$FIXUPS" | grep -q "div=0xB911 ad=1 key=DA" || { echo "missing key=DA baseClass PAC" >&2; exit 1; }
echo "$FIXUPS" | grep -q "div=0x2356 ad=1 key=DA" || { echo "missing key=DA decoderClass PAC" >&2; exit 1; }
lipo -info "$BND/Contents/MacOS/XnuVideoDecoder" "$OUT/vt-probe"
codesign -dvv "$BND" 2>&1 | grep -E "Identifier|Format|Signature|Authority" || true
