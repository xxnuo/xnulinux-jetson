#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Build xnulinux-jetson_<version>_arm64.deb with everything centralized under /opt/xnulinux/.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)

VERSION=""
OUT_DIR="$REPO_ROOT/.tmp/deb-dist"
KREL=$(uname -r)
MODULE_DIR=""
FIRMWARE_DIR="/lib/firmware/xnu"
GUEST_STAGING=""
LIBVIRGL_SO=""
MOCK_ARTIFACTS=0

usage() {
  cat <<'EOF'
Usage: build-deb.sh [options]
  --version <ver>        Package version (default: git date/short-sha)
  --out-dir <dir>        Output directory for .deb and SHA256SUMS
  --krel <uname-r>       Kernel release directory for prebuilt .ko (default: uname -r)
  --module-dir <dir>     Directory containing prebuilt fki.ko and xnu.ko
  --firmware-dir <dir>   Directory containing kc.bin and trustcache-mac.bin (default: /lib/firmware/xnu)
  --guest-staging <dir>  Optional macOS guest artifact staging dir for pack-guest-payload.sh
  --libvirgl <path>      Path to private libvirglrenderer.so.1 (auto-detected via pkg-config/ldconfig)
  --mock-artifacts       Build package with placeholder binaries/modules for offline CI/testing
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --version) VERSION=${2:-}; shift 2 ;;
    --out-dir) OUT_DIR=${2:-}; shift 2 ;;
    --krel) KREL=${2:-}; shift 2 ;;
    --module-dir) MODULE_DIR=${2:-}; shift 2 ;;
    --firmware-dir) FIRMWARE_DIR=${2:-}; shift 2 ;;
    --guest-staging) GUEST_STAGING=${2:-}; shift 2 ;;
    --libvirgl) LIBVIRGL_SO=${2:-}; shift 2 ;;
    --mock-artifacts) MOCK_ARTIFACTS=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "build-deb.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [ -z "$VERSION" ]; then
  short_sha=$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo "dev")
  VERSION="$(date -u +%Y%m%d)+g${short_sha}"
fi

command -v dpkg-deb >/dev/null 2>&1 || { echo "build-deb.sh: dpkg-deb is required" >&2; exit 1; }

WORK_ROOT="$REPO_ROOT/.tmp/deb-work.$$"
PKG_ROOT="$WORK_ROOT/pkg"
XNU_ROOT="$PKG_ROOT/opt/xnulinux"
trap 'rm -rf "$WORK_ROOT"' EXIT

mkdir -p "$OUT_DIR" \
  "$PKG_ROOT/DEBIAN" \
  "$XNU_ROOT/bin" \
  "$XNU_ROOT/lib" \
  "$XNU_ROOT/scripts" \
  "$XNU_ROOT/modules/$KREL" \
  "$XNU_ROOT/src" \
  "$XNU_ROOT/firmware/xnu" \
  "$XNU_ROOT/etc/profiles" \
  "$XNU_ROOT/systemd" \
  "$XNU_ROOT/data" \
  "$XNU_ROOT/run" \
  "$XNU_ROOT/logs"

# 1. Core CLI, host scripts, and Python/Perl helpers
install -m 0755 "$SCRIPT_DIR/xnuctl" "$XNU_ROOT/bin/xnuctl"
for py in xnu-clip-sync.py xnu-guest-update-srv.py xnu-input.py xnu-evdev-forward.py fb2png.py; do
  install -m 0755 "$REPO_ROOT/tools/hosted/$py" "$XNU_ROOT/bin/$py"
done
install -m 0755 "$REPO_ROOT/tools/hosted/xnu-audio/xnu-audio-recv.py" "$XNU_ROOT/bin/xnu-audio-recv.py"

for s in xnulinux-boot.sh xnu-stack.sh vm-net-up.sh xnu-tune-host.sh xnu-console.sh vm-dmesg-shell.sh; do
  install -m 0755 "$REPO_ROOT/scripts/$s" "$XNU_ROOT/scripts/$s"
done
for s in xnu-display.sh xnu-selkies.sh xnu-share.sh xnu-disk.sh xnu-nvdec-bridge.sh; do
  install -m 0755 "$REPO_ROOT/tools/hosted/$s" "$XNU_ROOT/scripts/$s"
done

install -m 0644 "$SCRIPT_DIR/profiles/orin.conf" "$XNU_ROOT/etc/profiles/orin.conf"
install -m 0644 "$SCRIPT_DIR/profiles/thor.conf" "$XNU_ROOT/etc/profiles/thor.conf"
install -m 0644 "$SCRIPT_DIR/selkies-requirements.txt" "$XNU_ROOT/etc/selkies-requirements.txt"
install -m 0644 "$SCRIPT_DIR/systemd/xnulinux.service" "$XNU_ROOT/systemd/xnulinux.service"

# 2. Fallback kernel module sources
mkdir -p "$XNU_ROOT/src/fki-ko" "$XNU_ROOT/src/xnu-ko" "$XNU_ROOT/src/xnu-patches"
cp -a "$REPO_ROOT/fki-ko/." "$XNU_ROOT/src/fki-ko/"
cp -a "$REPO_ROOT/xnu-ko/." "$XNU_ROOT/src/xnu-ko/"
cp -a "$REPO_ROOT/xnu-patches/include" "$XNU_ROOT/src/xnu-patches/include"
find "$XNU_ROOT/src" \( -name '*.o' -o -name '*.ko' -o -name '*.mod*' -o -name '*.cmd' -o -name 'modules.order' -o -name 'Module.symvers' -o -name '.tmp_versions' \) -exec rm -rf {} +

# 3. Binaries, private libvirglrenderer, prebuilt modules, firmware
if [ "$MOCK_ARTIFACTS" = 1 ]; then
  for b in xnudrmd xnu-sdl-viewer xnu-stream-server xnu-disk-ctl; do
    printf '#!/bin/sh\necho "mock-%s"\n' "$b" > "$XNU_ROOT/bin/$b"
    chmod 0755 "$XNU_ROOT/bin/$b"
  done
  printf 'mock-shim\n' > "$XNU_ROOT/lib/libxnu-thor-nvenc-shim.so"
  printf 'mock-virgl\n' > "$XNU_ROOT/lib/libvirglrenderer.so.1.9.9"
  ln -sf libvirglrenderer.so.1.9.9 "$XNU_ROOT/lib/libvirglrenderer.so.1"
  printf 'mock-fki\n' > "$XNU_ROOT/modules/$KREL/fki.ko"
  printf 'mock-xnu\n' > "$XNU_ROOT/modules/$KREL/xnu.ko"
  printf 'mock-kc\n' > "$XNU_ROOT/firmware/xnu/kc.bin"
  printf 'mock-tc\n' > "$XNU_ROOT/firmware/xnu/trustcache-mac.bin"
else
  HOSTED_BUILD="$WORK_ROOT/tools/hosted"
  mkdir -p "$HOSTED_BUILD" "$WORK_ROOT/xnu-ko"
  cp -a "$REPO_ROOT/tools/hosted/." "$HOSTED_BUILD/"
  cp -f "$REPO_ROOT/xnu-ko/xnu_disk_ctl.h" "$WORK_ROOT/xnu-ko/xnu_disk_ctl.h"
  make -s -C "$HOSTED_BUILD" clean >/dev/null 2>&1 || true
  make -s -C "$HOSTED_BUILD" xnu-sdl-viewer xnu-stream-server xnu-disk-ctl libxnu-thor-nvenc-shim.so
  install -m 0755 "$HOSTED_BUILD/xnu-sdl-viewer" "$XNU_ROOT/bin/xnu-sdl-viewer"
  install -m 0755 "$HOSTED_BUILD/xnu-stream-server" "$XNU_ROOT/bin/xnu-stream-server"
  install -m 0755 "$HOSTED_BUILD/xnu-disk-ctl" "$XNU_ROOT/bin/xnu-disk-ctl"
  install -m 0644 "$HOSTED_BUILD/libxnu-thor-nvenc-shim.so" "$XNU_ROOT/lib/libxnu-thor-nvenc-shim.so"

  DRM_BUILD="$WORK_ROOT/xnu-drm"
  mkdir -p "$DRM_BUILD"
  cp -a "$REPO_ROOT/gpu/xnu-drm/." "$DRM_BUILD/"
  make -s -C "$DRM_BUILD" clean >/dev/null 2>&1 || true
  make -s -C "$DRM_BUILD" LDFLAGS='-Wl,-rpath,\$$ORIGIN/../lib' xnudrmd
  install -m 0755 "$DRM_BUILD/xnudrmd" "$XNU_ROOT/bin/xnudrmd"

  if [ -z "$LIBVIRGL_SO" ]; then
    for cand in \
      /usr/local/lib/aarch64-linux-gnu/libvirglrenderer.so.1 \
      /usr/local/lib/libvirglrenderer.so.1 \
      /usr/lib/aarch64-linux-gnu/libvirglrenderer.so.1; do
      if [ -e "$cand" ]; then
        LIBVIRGL_SO=$cand
        break
      fi
    done
  fi
  [ -n "$LIBVIRGL_SO" ] && [ -e "$LIBVIRGL_SO" ] || { echo "build-deb.sh: libvirglrenderer.so.1 not found" >&2; exit 1; }
  virgl_real=$(readlink -f "$LIBVIRGL_SO")
  virgl_real_base=$(basename "$virgl_real")
  install -m 0644 "$virgl_real" "$XNU_ROOT/lib/$virgl_real_base"
  if [ "$virgl_real_base" != "libvirglrenderer.so.1" ]; then
    ln -sf "$virgl_real_base" "$XNU_ROOT/lib/libvirglrenderer.so.1"
  fi
  if command -v readelf >/dev/null 2>&1; then
    readelf -d "$XNU_ROOT/bin/xnudrmd" | grep -q '\$ORIGIN/../lib' || {
      echo "build-deb.sh: xnudrmd missing \$ORIGIN/../lib RPATH" >&2
      exit 1
    }
  fi

  if [ -n "$MODULE_DIR" ]; then
    [ -r "$MODULE_DIR/fki.ko" ] && [ -r "$MODULE_DIR/xnu.ko" ] || {
      echo "build-deb.sh: --module-dir missing fki.ko or xnu.ko ($MODULE_DIR)" >&2
      exit 1
    }
    install -m 0644 "$MODULE_DIR/fki.ko" "$XNU_ROOT/modules/$KREL/fki.ko"
    install -m 0644 "$MODULE_DIR/xnu.ko" "$XNU_ROOT/modules/$KREL/xnu.ko"
  else
    KBUILD=${KDIR:-/lib/modules/$KREL/build}
    if [ ! -f "$KBUILD/Makefile" ]; then
      K_CAND=$(find /usr/src -maxdepth 5 -path "/usr/src/linux-headers-$KREL*/Makefile" -print -quit 2>/dev/null || true)
      [ -n "$K_CAND" ] && KBUILD=$(dirname "$K_CAND")
    fi
    [ -f "$KBUILD/Makefile" ] || { echo "build-deb.sh: missing kernel build tree ($KBUILD)" >&2; exit 1; }
    MOD_BUILD="$WORK_ROOT/mods"
    mkdir -p "$MOD_BUILD/fki-ko" "$MOD_BUILD/xnu-ko" "$MOD_BUILD/xnu-patches"
    cp -a "$REPO_ROOT/fki-ko/." "$MOD_BUILD/fki-ko/"
    cp -a "$REPO_ROOT/xnu-ko/." "$MOD_BUILD/xnu-ko/"
    cp -a "$REPO_ROOT/xnu-patches/include" "$MOD_BUILD/xnu-patches/include"
    make -s -C "$KBUILD" M="$MOD_BUILD/fki-ko" modules
    make -s -C "$KBUILD" M="$MOD_BUILD/xnu-ko" KBUILD_EXTRA_SYMBOLS="$MOD_BUILD/fki-ko/Module.symvers" modules
    install -m 0644 "$MOD_BUILD/fki-ko/fki.ko" "$XNU_ROOT/modules/$KREL/fki.ko"
    install -m 0644 "$MOD_BUILD/xnu-ko/xnu.ko" "$XNU_ROOT/modules/$KREL/xnu.ko"
  fi

  [ -r "$FIRMWARE_DIR/kc.bin" ] || { echo "build-deb.sh: missing $FIRMWARE_DIR/kc.bin" >&2; exit 1; }
  [ -r "$FIRMWARE_DIR/trustcache-mac.bin" ] || { echo "build-deb.sh: missing $FIRMWARE_DIR/trustcache-mac.bin" >&2; exit 1; }
  install -m 0644 "$FIRMWARE_DIR/kc.bin" "$XNU_ROOT/firmware/xnu/kc.bin"
  install -m 0644 "$FIRMWARE_DIR/trustcache-mac.bin" "$XNU_ROOT/firmware/xnu/trustcache-mac.bin"
fi

# 4. Guest silent hot-update payload
payload_args=(--version "$VERSION" --output-dir "$XNU_ROOT/guest-payload")
[ -n "$GUEST_STAGING" ] && payload_args+=(--staging-dir "$GUEST_STAGING")
[ "$MOCK_ARTIFACTS" = 1 ] && payload_args+=(--mock)
bash "$SCRIPT_DIR/pack-guest-payload.sh" "${payload_args[@]}"

# 5. Debian metadata & maintainer scripts
sed "s/@VERSION@/$VERSION/g" "$SCRIPT_DIR/debian/control.in" > "$PKG_ROOT/DEBIAN/control"
for m in postinst prerm postrm; do
  install -m 0755 "$SCRIPT_DIR/debian/$m" "$PKG_ROOT/DEBIAN/$m"
done

DEB_NAME="xnulinux-jetson_${VERSION}_arm64.deb"
DEB_PATH="$OUT_DIR/$DEB_NAME"
dpkg-deb --root-owner-group -Zzstd -b "$PKG_ROOT" "$DEB_PATH" >/dev/null
(cd "$OUT_DIR" && sha256sum "$DEB_NAME" > SHA256SUMS)
echo "build-deb: $DEB_PATH ($(du -sh "$DEB_PATH" | awk '{print $1}'))"
