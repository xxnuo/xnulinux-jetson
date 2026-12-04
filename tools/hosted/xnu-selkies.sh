#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Manage Selkies (Scheme A) streaming attached to existing bare Xorg DISPLAY=:0
# (xnu-display.service / xnu-sdl-viewer), pinned to isolated HOSTCPUS (0,1).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ -z "${HOSTCPUS:-}" ]; then
	HOSTCPUS=$(systemctl show -p AllowedCPUs --value user.slice 2>/dev/null || true)
	HOSTCPUS=${HOSTCPUS:-0,1}
fi
SELKIES_CPUS="${SELKIES_CPUS:-$HOSTCPUS}"
SELKIES_NICE="${SELKIES_NICE:--2}"
SELKIES_CPU_WEIGHT="${SELKIES_CPU_WEIGHT:-150}"
SELKIES_USER="${SELKIES_USER:-nvidia}"
SELKIES_VENV="${SELKIES_VENV:-/home/$SELKIES_USER/venvs/selkies}"
SELKIES_BIN="${SELKIES_BIN:-$SELKIES_VENV/bin/selkies}"
NVENC_SHIM="${NVENC_SHIM:-$SCRIPT_DIR/libxnu-thor-nvenc-shim.so}"
DISPLAY_NUM="${DISPLAY_NUM:-:0}"
PORT="${PORT:-8080}"
ENABLE_HTTPS="${ENABLE_HTTPS:-true}"
CERT_DIR="${CERT_DIR:-/home/$SELKIES_USER/.config/xnu-selkies}"
HTTPS_CERT="${HTTPS_CERT:-$CERT_DIR/cert.pem}"
HTTPS_KEY="${HTTPS_KEY:-$CERT_DIR/key.pem}"
CERT_REGEN="${CERT_REGEN:-0}"
MODE="${MODE:-websockets}"
ENCODER="${ENCODER:-h264enc}"
USE_CPU="${USE_CPU:-auto}"
DT_COMPAT_FILE="${DT_COMPAT_FILE:-/proc/device-tree/compatible}"
CPU_ENCODE_THREADING="${CPU_ENCODE_THREADING:-auto}"
ENCODE_DRI="${ENCODE_DRI:-auto}"
RENDER_DRI="${RENDER_DRI:-auto}"
AUTO_GPU="${AUTO_GPU:-auto}"
FPS="${FPS:-60}"
BITRATE="${BITRATE:-35000,2000-100000}"
VIDEO_CRF="${VIDEO_CRF:-auto}"
RATE_CONTROL_MODE="${RATE_CONTROL_MODE:-auto}"
VIDEO_MIN_QP="${VIDEO_MIN_QP:-8}"
VIDEO_MAX_QP="${VIDEO_MAX_QP:-20}"
VIDEO_FULLCOLOR="${VIDEO_FULLCOLOR:-auto}"
USE_PAINT_OVER="${USE_PAINT_OVER:-true}"
PAINT_OVER_JPEG_QUALITY="${PAINT_OVER_JPEG_QUALITY:-95}"
VIDEO_PAINTOVER_CRF="${VIDEO_PAINTOVER_CRF:-10}"
VIDEO_PAINTOVER_BURST="${VIDEO_PAINTOVER_BURST:-5}"
CONGESTION_CONTROL="${CONGESTION_CONTROL:-false}"
HEADLESS_WIDTH="${HEADLESS_WIDTH:-1920}"
HEADLESS_HEIGHT="${HEADLESS_HEIGHT:-1080}"
AUDIO_ENABLED="${AUDIO_ENABLED:-true}"
AUDIO_BRIDGE="${AUDIO_BRIDGE:-1}"
AUDIO_PORT="${AUDIO_PORT:-47130}"
AUDIO_RECV="${AUDIO_RECV:-$SCRIPT_DIR/xnu-audio/xnu-audio-recv.py}"
CLIPBOARD_ENABLED="${CLIPBOARD_ENABLED:-true}"
BINARY_CLIPBOARD="${BINARY_CLIPBOARD:-true}"
CLIP_BRIDGE="${CLIP_BRIDGE:-1}"
CLIP_BIND="${CLIP_BIND:-192.168.77.1}"
CLIP_PORT="${CLIP_PORT:-5989}"
CLIP_SYNC_BIN="${CLIP_SYNC_BIN:-$SCRIPT_DIR/xnu-clip-sync.py}"
UI_TITLE="${UI_TITLE:-xnulinux ($(hostname -s))}"
RUN_SCRIPT="${RUN_SCRIPT:-/run/xnu-selkies-run.sh}"

usage() {
	local proto="http"
	[ "$ENABLE_HTTPS" = "true" ] && proto="https"
	cat <<EOF
Usage: $(basename "$0") <start|stop|restart|status>
  start     Attach Selkies to existing DISPLAY=$DISPLAY_NUM on ${proto}://0.0.0.0:$PORT (CPUs $HOSTCPUS)
  stop      Stop xnu-selkies.service (keeps xnu-display/hosted macOS running)
  restart   Restart xnu-selkies.service
  status    Show xnu-selkies, URL, display, CPU affinity, and xnu-display/xnudrmd status

Environment overrides:
  HOSTCPUS=$HOSTCPUS  SELKIES_CPUS=$SELKIES_CPUS  SELKIES_NICE=$SELKIES_NICE  SELKIES_CPU_WEIGHT=$SELKIES_CPU_WEIGHT
  PORT=$PORT  ENABLE_HTTPS=$ENABLE_HTTPS  MODE=$MODE  ENCODER=$ENCODER  USE_CPU=$USE_CPU
  ENCODE_DRI=$ENCODE_DRI  RENDER_DRI=$RENDER_DRI  AUTO_GPU=$AUTO_GPU  CPU_ENCODE_THREADING=$CPU_ENCODE_THREADING
  FPS=$FPS  BITRATE=$BITRATE  VIDEO_CRF=$VIDEO_CRF  RATE_CONTROL_MODE=$RATE_CONTROL_MODE
  VIDEO_MIN_QP=$VIDEO_MIN_QP  VIDEO_MAX_QP=$VIDEO_MAX_QP  VIDEO_FULLCOLOR=$VIDEO_FULLCOLOR
  USE_PAINT_OVER=$USE_PAINT_OVER  PAINT_OVER_JPEG_QUALITY=$PAINT_OVER_JPEG_QUALITY
  VIDEO_PAINTOVER_CRF=$VIDEO_PAINTOVER_CRF  VIDEO_PAINTOVER_BURST=$VIDEO_PAINTOVER_BURST
  CONGESTION_CONTROL=$CONGESTION_CONTROL  HEADLESS_WIDTH=$HEADLESS_WIDTH  HEADLESS_HEIGHT=$HEADLESS_HEIGHT
  AUDIO_BRIDGE=$AUDIO_BRIDGE  CLIP_BRIDGE=$CLIP_BRIDGE  CLIP_PORT=$CLIP_PORT  CERT_REGEN=$CERT_REGEN
  CLIPBOARD_ENABLED=$CLIPBOARD_ENABLED  BINARY_CLIPBOARD=$BINARY_CLIPBOARD
EOF
}

ensure_https_cert() {
	[ "$ENABLE_HTTPS" = "true" ] || return 0
	if [ "$CERT_REGEN" != "1" ] && [ -s "$HTTPS_CERT" ] && [ -s "$HTTPS_KEY" ]; then
		return 0
	fi
	local host_short san ip
	host_short=$(hostname -s)
	san="DNS:${host_short},DNS:localhost,IP:127.0.0.1"
	for ip in $(hostname -I 2>/dev/null || true); do
		if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && [ "$ip" != "127.0.0.1" ]; then
			san="${san},IP:${ip}"
		fi
	done
	sudo mkdir -p "$CERT_DIR"
	sudo chown "$SELKIES_USER:$SELKIES_USER" "$CERT_DIR"
	sudo openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 \
		-subj "/CN=${host_short}" \
		-addext "subjectAltName=${san}" \
		-keyout "$HTTPS_KEY" -out "$HTTPS_CERT" >/dev/null 2>&1
	sudo chown "$SELKIES_USER:$SELKIES_USER" "$HTTPS_KEY" "$HTTPS_CERT"
	sudo chmod 0600 "$HTTPS_KEY"
	sudo chmod 0644 "$HTTPS_CERT"
}

find_pcie_nvidia_render_node() {
	local d drv node
	for d in /sys/class/drm/renderD*; do
		[ -e "$d/device/driver" ] || continue
		drv=$(basename "$(readlink -f "$d/device/driver" 2>/dev/null || true)")
		if [ "$drv" = "nvidia" ]; then
			node="/dev/dri/$(basename "$d")"
			if [ -c "$node" ]; then
				echo "$node"
				return 0
			fi
		fi
	done
	return 1
}

has_libnvidia_encode() {
	local ldcfg=""
	ldcfg=$(command -v ldconfig 2>/dev/null || true)
	if [ -z "$ldcfg" ] && [ -x /sbin/ldconfig ]; then
		ldcfg="/sbin/ldconfig"
	fi
	if [ -n "$ldcfg" ]; then
		# Drain full ldconfig output (no grep -q) to avoid SIGPIPE under set -o pipefail.
		if "$ldcfg" -p 2>/dev/null | grep 'libnvidia-encode\.so\.1' >/dev/null; then
			return 0
		fi
	fi
	[ -e /usr/lib/aarch64-linux-gnu/nvidia/libnvidia-encode.so.1 ] ||
	[ -e /usr/lib/aarch64-linux-gnu/libnvidia-encode.so.1 ] ||
	[ -e /usr/lib/x86_64-linux-gnu/libnvidia-encode.so.1 ]
}

probe_pixelflux_hw() {
	local codec="$1" preload="$2" dri_node="$3" auto_gpu_val="$4" fullcolor="$5"
	local env_args=("DISPLAY=$DISPLAY_NUM")
	[ -n "$preload" ] && env_args+=("LD_PRELOAD=$preload")
	local res
	res=$(env "${env_args[@]}" "$SELKIES_VENV/bin/python" - "$codec" "$dri_node" "$auto_gpu_val" "$fullcolor" <<'PY' 2>/dev/null || true
import os, sys, time, pixelflux
out_fd = os.dup(1)
devnull = os.open(os.devnull, os.O_WRONLY)
os.dup2(devnull, 1)
os.close(devnull)
codec, dri_node, auto_gpu_val, fullcolor = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == "true"
got = [0]
cs = pixelflux.CaptureSettings()
cs.capture_width = 1920
cs.capture_height = 1080
cs.auto_adjust_screen_capture_size = True
cs.target_fps = 30
cs.codec = codec
cs.use_cpu = False
cs.video_fullcolor = fullcolor
if dri_node:
    cs.encode_node_path = dri_node.encode("utf-8")
    cs.render_node_path = dri_node.encode("utf-8")
    try:
        cs.encode_node_index = int(os.path.basename(dri_node).replace("renderD", "")) - 128
    except ValueError:
        cs.encode_node_index = 0
else:
    cs.encode_node_index = -2
cs.auto_gpu = auto_gpu_val
cs.video_fullframe = True
cap = pixelflux.ScreenCapture()
cap.start_capture(lambda _r: got.__setitem__(0, got[0] + 1), cs)
deadline = time.monotonic() + 2.5
while time.monotonic() < deadline and got[0] == 0:
    time.sleep(0.05)
cap.stop_capture()
os.write(out_fd, b"ok\n" if got[0] > 0 else b"fail\n")
os.close(out_fd)
PY
)
	[ "$res" = "ok" ]
}

is_tegra234() {
	[ -r "$DT_COMPAT_FILE" ] && tr '\0' '\n' < "$DT_COMPAT_FILE" 2>/dev/null | grep -qx 'nvidia,tegra234'
}

resolve_quality_profile() {
	local cur_w="$HEADLESS_WIDTH" cur_h="$HEADLESS_HEIGHT" xrandr_out pixels
	xrandr_out=$(DISPLAY="$DISPLAY_NUM" xrandr --query 2>/dev/null || true)
	if [[ "$xrandr_out" =~ current[[:space:]]+([0-9]+)[[:space:]]*x[[:space:]]*([0-9]+) ]]; then
		cur_w="${BASH_REMATCH[1]}"
		cur_h="${BASH_REMATCH[2]}"
	fi
	pixels=$((cur_w * cur_h))

	if [ "$VIDEO_FULLCOLOR" = "auto" ]; then
		if [ "$pixels" -gt 3686400 ]; then
			RESOLVED_FULLCOLOR="false"
		else
			RESOLVED_FULLCOLOR="true"
		fi
	else
		RESOLVED_FULLCOLOR="$VIDEO_FULLCOLOR"
	fi

	if [ "$VIDEO_CRF" = "auto" ]; then
		if [ "$pixels" -gt 3686400 ]; then
			RESOLVED_VIDEO_CRF="20,16-40"
		else
			RESOLVED_VIDEO_CRF="14,5-40"
		fi
	else
		RESOLVED_VIDEO_CRF="$VIDEO_CRF"
	fi
}

# Resolves hardware vs CPU backend and sets:
#   RESOLVED_USE_CPU, RESOLVED_BACKEND, RESOLVED_PRELOAD,
#   RESOLVED_ENCODE_DRI, RESOLVED_RENDER_DRI, RESOLVED_AUTO_GPU,
#   RESOLVED_RC_MODE, RESOLVED_CPU_THREADING
resolve_encoder_backend() {
	RESOLVED_USE_CPU="true"
	RESOLVED_BACKEND="cpu"
	RESOLVED_PRELOAD=""
	RESOLVED_ENCODE_DRI=""
	RESOLVED_RENDER_DRI=""
	RESOLVED_AUTO_GPU=""
	RESOLVED_RC_MODE="cbr"
	RESOLVED_CPU_THREADING="true"

	local codec="h264"
	case "$ENCODER" in
		h265enc|hevc) codec="h265" ;;
		av1enc)       codec="av1" ;;
		vp8enc)       codec="vp8" ;;
		vp9enc)       codec="vp9" ;;
	esac

	if [ "$USE_CPU" = "true" ]; then
		RESOLVED_USE_CPU="true"
		RESOLVED_BACKEND="cpu"
	else
		local pcie_nv_node=""
		pcie_nv_node=$(find_pcie_nvidia_render_node 2>/dev/null || true)

		# On Jetson AGX Thor (T264 Blackwell), a PCIe NVIDIA GPU render node
		# (e.g. /dev/dri/renderD129) exposes full NVENC API 13.0 + 4:4:4 + zero-copy DRI3,
		# whereas pixelflux's Tegra V4L2 path fails with EINVAL (os error 22).
		if [ -n "$pcie_nv_node" ] && [ -e /etc/nv_tegra_release ] && has_libnvidia_encode; then
			if [ ! -f "$NVENC_SHIM" ] && [ -f "$SCRIPT_DIR/xnu-thor-nvenc-shim.c" ]; then
				make -s -C "$SCRIPT_DIR" libxnu-thor-nvenc-shim.so 2>/dev/null || true
			fi
			if [ -f "$NVENC_SHIM" ]; then
				local try_dri="$pcie_nv_node"
				[ "$ENCODE_DRI" != "auto" ] && try_dri="$ENCODE_DRI"
				if probe_pixelflux_hw "$codec" "$NVENC_SHIM" "$try_dri" "nvidia" "${RESOLVED_FULLCOLOR:-$VIDEO_FULLCOLOR}"; then
					RESOLVED_USE_CPU="false"
					RESOLVED_BACKEND="nvenc"
					RESOLVED_PRELOAD="$NVENC_SHIM"
					RESOLVED_ENCODE_DRI="$try_dri"
					RESOLVED_RENDER_DRI="$try_dri"
					[ "$RENDER_DRI" != "auto" ] && RESOLVED_RENDER_DRI="$RENDER_DRI"
					RESOLVED_AUTO_GPU="nvidia"
				fi
			fi
		fi

		# Standard Tegra V4L2 or desktop GPU probe when Thor NVENC path was not selected.
		# On Orin (nvidia,tegra234), pixelflux's Tegra V4L2 H264 encoder SIGSEGVs in
		# tegraH264EncoderDestroy on client STOP_VIDEO; keep software CRF/threading unless USE_CPU=false.
		if [ "$RESOLVED_USE_CPU" != "false" ]; then
			if [ "$USE_CPU" = "false" ]; then
				RESOLVED_USE_CPU="false"
				RESOLVED_BACKEND="hw"
			elif is_tegra234; then
				RESOLVED_USE_CPU="true"
				RESOLVED_BACKEND="cpu"
			else
				local try_dri="" try_auto="true"
				[ "$ENCODE_DRI" != "auto" ] && try_dri="$ENCODE_DRI"
				[ "$AUTO_GPU" != "auto" ] && try_auto="$AUTO_GPU"
				if probe_pixelflux_hw "$codec" "" "$try_dri" "$try_auto" "${RESOLVED_FULLCOLOR:-$VIDEO_FULLCOLOR}"; then
					RESOLVED_USE_CPU="false"
					RESOLVED_BACKEND="tegra"
					[ "$ENCODE_DRI" != "auto" ] && RESOLVED_ENCODE_DRI="$ENCODE_DRI"
					[ "$RENDER_DRI" != "auto" ] && RESOLVED_RENDER_DRI="$RENDER_DRI"
					[ "$AUTO_GPU" != "auto" ] && RESOLVED_AUTO_GPU="$AUTO_GPU"
				fi
			fi
		fi
	fi

	if [ "$RATE_CONTROL_MODE" = "auto" ]; then
		if [ "$RESOLVED_BACKEND" = "nvenc" ] || [ "$RESOLVED_BACKEND" = "cpu" ]; then
			RESOLVED_RC_MODE="crf"
		else
			RESOLVED_RC_MODE="cbr"
		fi
	else
		RESOLVED_RC_MODE="$RATE_CONTROL_MODE"
	fi

	if [ "$CPU_ENCODE_THREADING" = "auto" ]; then
		if [ "$RESOLVED_USE_CPU" = "true" ]; then
			RESOLVED_CPU_THREADING="true"
		else
			RESOLVED_CPU_THREADING="false"
		fi
	else
		RESOLVED_CPU_THREADING="$CPU_ENCODE_THREADING"
	fi
}

ensure_headless_display() {
	local xrandr_out
	if ! xrandr_out=$(DISPLAY="$DISPLAY_NUM" xrandr --query 2>&1); then
		echo "error: DISPLAY=$DISPLAY_NUM is not reachable (is xnu-display.service active?): $xrandr_out" >&2
		exit 1
	fi

	# Leave attached monitors (e.g. Orin DP-1 1920x1080) untouched.
	if echo "$xrandr_out" | grep -q ' connected'; then
		return 0
	fi

	local cur_w=0 cur_h=0
	if [[ "$xrandr_out" =~ current[[:space:]]+([0-9]+)[[:space:]]*x[[:space:]]*([0-9]+) ]]; then
		cur_w="${BASH_REMATCH[1]}"
		cur_h="${BASH_REMATCH[2]}"
	fi

	if [ "$cur_w" -lt "$HEADLESS_WIDTH" ] || [ "$cur_h" -lt "$HEADLESS_HEIGHT" ]; then
		DISPLAY="$DISPLAY_NUM" xrandr --fb "${HEADLESS_WIDTH}x${HEADLESS_HEIGHT}"
	fi

	# On headless boards (e.g. Thor), bare Xorg starts at 8x8 before --fb is set,
	# leaving xnu-sdl-viewer sized/positioned for 8x8. Expand the viewer window in place
	# without restarting xnu-display.service.
	DISPLAY="$DISPLAY_NUM" python3 - "$HEADLESS_WIDTH" "$HEADLESS_HEIGHT" <<'PY'
import ctypes
import ctypes.util
import re
import subprocess
import sys

target_w, target_h = int(sys.argv[1]), int(sys.argv[2])
out = subprocess.check_output(["xwininfo", "-root", "-tree"], text=True)
win_id = None
cur_geom = None
for line in out.splitlines():
    if '"xnu-sdl-viewer"' in line:
        m = re.search(r'(0x[0-9a-fA-F]+)', line)
        if m:
            win_id = int(m.group(1), 16)
        g = re.search(r'(\d+)x(\d+)\+(-?\d+)\+(-?\d+)', line)
        if g:
            cur_geom = tuple(int(x) for x in g.groups())
        break

if win_id and cur_geom != (target_w, target_h, 0, 0):
    x11 = ctypes.cdll.LoadLibrary(ctypes.util.find_library("X11"))
    x11.XOpenDisplay.restype = ctypes.c_void_p
    d = x11.XOpenDisplay(None)
    if d:
        x11.XMoveResizeWindow(d, win_id, 0, 0, target_w, target_h)
        x11.XFlush(d)
        x11.XSync(d, False)
        x11.XCloseDisplay(d)
PY
}

cmd_start() {
	if [ ! -x "$SELKIES_BIN" ]; then
		echo "error: selkies binary not found at $SELKIES_BIN" >&2
		exit 1
	fi

	local selkies_uid
	selkies_uid=$(id -u "$SELKIES_USER")

	sudo systemctl stop xnu-selkies 2>/dev/null || true
	sudo systemctl reset-failed xnu-selkies 2>/dev/null || true

	ensure_headless_display
	resolve_quality_profile
	ensure_https_cert
	resolve_encoder_backend

	local run_tmp
	run_tmp=$(sudo mktemp "${RUN_SCRIPT}.XXXXXX")
	sudo tee "$run_tmp" >/dev/null <<EOF
#!/bin/bash
set -euo pipefail
export DISPLAY=$(printf '%q' "$DISPLAY_NUM")
export XDG_RUNTIME_DIR=$(printf '%q' "/run/user/$selkies_uid")
export PULSE_SERVER=$(printf '%q' "unix:/run/user/$selkies_uid/pulse/native")
export DBUS_SESSION_BUS_ADDRESS=$(printf '%q' "unix:path=/run/user/$selkies_uid/bus")
SELKIES_BIN=$(printf '%q' "$SELKIES_BIN")
PORT=$(printf '%q' "$PORT")
ENABLE_HTTPS=$(printf '%q' "$ENABLE_HTTPS")
HTTPS_CERT=$(printf '%q' "$HTTPS_CERT")
HTTPS_KEY=$(printf '%q' "$HTTPS_KEY")
MODE=$(printf '%q' "$MODE")
ENCODER=$(printf '%q' "$ENCODER")
USE_CPU_FLAG=$(printf '%q' "$RESOLVED_USE_CPU")
CPU_ENCODE_THREADING=$(printf '%q' "$RESOLVED_CPU_THREADING")
RESOLVED_BACKEND=$(printf '%q' "$RESOLVED_BACKEND")
RESOLVED_PRELOAD=$(printf '%q' "$RESOLVED_PRELOAD")
RESOLVED_ENCODE_DRI=$(printf '%q' "$RESOLVED_ENCODE_DRI")
RESOLVED_RENDER_DRI=$(printf '%q' "$RESOLVED_RENDER_DRI")
RESOLVED_AUTO_GPU=$(printf '%q' "$RESOLVED_AUTO_GPU")
FPS=$(printf '%q' "$FPS")
BITRATE=$(printf '%q' "$BITRATE")
VIDEO_CRF=$(printf '%q' "$RESOLVED_VIDEO_CRF")
RATE_CONTROL_MODE=$(printf '%q' "$RESOLVED_RC_MODE")
VIDEO_MIN_QP=$(printf '%q' "$VIDEO_MIN_QP")
VIDEO_MAX_QP=$(printf '%q' "$VIDEO_MAX_QP")
VIDEO_FULLCOLOR=$(printf '%q' "$RESOLVED_FULLCOLOR")
USE_PAINT_OVER=$(printf '%q' "$USE_PAINT_OVER")
PAINT_OVER_JPEG_QUALITY=$(printf '%q' "$PAINT_OVER_JPEG_QUALITY")
VIDEO_PAINTOVER_CRF=$(printf '%q' "$VIDEO_PAINTOVER_CRF")
VIDEO_PAINTOVER_BURST=$(printf '%q' "$VIDEO_PAINTOVER_BURST")
CONGESTION_CONTROL=$(printf '%q' "$CONGESTION_CONTROL")
AUDIO_ENABLED=$(printf '%q' "$AUDIO_ENABLED")
AUDIO_BRIDGE=$(printf '%q' "$AUDIO_BRIDGE")
AUDIO_PORT=$(printf '%q' "$AUDIO_PORT")
AUDIO_RECV=$(printf '%q' "$AUDIO_RECV")
CLIPBOARD_ENABLED=$(printf '%q' "$CLIPBOARD_ENABLED")
BINARY_CLIPBOARD=$(printf '%q' "$BINARY_CLIPBOARD")
CLIP_BRIDGE=$(printf '%q' "$CLIP_BRIDGE")
CLIP_BIND=$(printf '%q' "$CLIP_BIND")
CLIP_PORT=$(printf '%q' "$CLIP_PORT")
CLIP_SYNC_BIN=$(printf '%q' "$CLIP_SYNC_BIN")
UI_TITLE=$(printf '%q' "$UI_TITLE")
EOF
	sudo tee -a "$run_tmp" >/dev/null <<'EOF'
audio_pid=""
clip_pid=""
cleanup() {
	if [ -n "$clip_pid" ] && kill -0 "$clip_pid" 2>/dev/null; then
		kill "$clip_pid" 2>/dev/null || true
		wait "$clip_pid" 2>/dev/null || true
	fi
	if [ -n "$audio_pid" ] && kill -0 "$audio_pid" 2>/dev/null; then
		kill "$audio_pid" 2>/dev/null || true
		wait "$audio_pid" 2>/dev/null || true
	fi
}
trap cleanup EXIT INT TERM

if [ "$AUDIO_BRIDGE" = "1" ] && [ "$AUDIO_ENABLED" = "true" ] && [ -f "$AUDIO_RECV" ]; then
	if ! ss -uln 2>/dev/null | grep -E ":${AUDIO_PORT}[[:space:]]" >/dev/null; then
		python3 "$AUDIO_RECV" --port "$AUDIO_PORT" >/dev/null 2>&1 &
		audio_pid=$!
	fi
fi

if [ "$CLIP_BRIDGE" = "1" ] && [ "$CLIPBOARD_ENABLED" != "false" ] && [ -f "$CLIP_SYNC_BIN" ]; then
	if ! ss -tln 2>/dev/null | grep -E ":${CLIP_PORT}[[:space:]]" >/dev/null; then
		python3 "$CLIP_SYNC_BIN" --host --bind "$CLIP_BIND" --port "$CLIP_PORT" &
		clip_pid=$!
	fi
fi

HTTPS_ARGS=(--enable-https=false)
if [ "$ENABLE_HTTPS" = "true" ]; then
	HTTPS_ARGS=(--enable-https=true --https-cert "$HTTPS_CERT" --https-key "$HTTPS_KEY")
fi

GPU_ARGS=()
[ -n "$RESOLVED_ENCODE_DRI" ] && GPU_ARGS+=(--encode-dri "$RESOLVED_ENCODE_DRI")
[ -n "$RESOLVED_RENDER_DRI" ] && GPU_ARGS+=(--render-dri "$RESOLVED_RENDER_DRI")
[ -n "$RESOLVED_AUTO_GPU" ] && GPU_ARGS+=(--auto-gpu "$RESOLVED_AUTO_GPU")

SELKIES_ENV=()
[ -n "$RESOLVED_PRELOAD" ] && SELKIES_ENV+=("LD_PRELOAD=$RESOLVED_PRELOAD")

echo "xnu-selkies: backend=$RESOLVED_BACKEND use_cpu=$USE_CPU_FLAG rc=$RATE_CONTROL_MODE fullcolor=$VIDEO_FULLCOLOR paintover=$USE_PAINT_OVER dri=${RESOLVED_ENCODE_DRI:-auto}"

env ${SELKIES_ENV[@]+"${SELKIES_ENV[@]}"} "$SELKIES_BIN" \
	--public \
	--port "$PORT" \
	"${HTTPS_ARGS[@]}" \
	${GPU_ARGS[@]+"${GPU_ARGS[@]}"} \
	--enable-basic-auth=false \
	--enable-resize=false \
	--mode "$MODE" \
	--encoder "$ENCODER" \
	--use-cpu="$USE_CPU_FLAG" \
	--cpu-encode-threading="$CPU_ENCODE_THREADING" \
	--framerate "$FPS" \
	--video-bitrate "$BITRATE" \
	--video-crf "$VIDEO_CRF" \
	--rate-control-mode "$RATE_CONTROL_MODE" \
	--video-min-qp "$VIDEO_MIN_QP" \
	--video-max-qp "$VIDEO_MAX_QP" \
	--video-fullcolor="$VIDEO_FULLCOLOR" \
	--use-paint-over-quality="$USE_PAINT_OVER" \
	--paint-over-jpeg-quality "$PAINT_OVER_JPEG_QUALITY" \
	--video-paintover-crf "$VIDEO_PAINTOVER_CRF" \
	--video-paintover-burst-frames "$VIDEO_PAINTOVER_BURST" \
	--congestion-control="$CONGESTION_CONTROL" \
	--enable-clipboard="$CLIPBOARD_ENABLED" \
	--enable-binary-clipboard="$BINARY_CLIPBOARD" \
	--audio-enabled="$AUDIO_ENABLED" \
	--audio-on-start="$AUDIO_ENABLED" \
	--gamepad-enabled=false \
	--webcam-enabled=false \
	--microphone-enabled=false \
	--printing-enabled=false \
	--ui-title "$UI_TITLE" &
selkies_pid=$!
wait "$selkies_pid"
EOF
	sudo chmod 0755 "$run_tmp"
	sudo mv -f "$run_tmp" "$RUN_SCRIPT"

	sudo systemd-run --unit xnu-selkies --collect \
		-p CPUAffinity="$SELKIES_CPUS" \
		-p Nice="$SELKIES_NICE" \
		-p CPUWeight="$SELKIES_CPU_WEIGHT" \
		-p User="$SELKIES_USER" \
		-p Group="$SELKIES_USER" \
		-p Restart=on-failure \
		-p RestartSec=2 \
		/bin/bash "$RUN_SCRIPT"

	local ok=0
	for _ in $(seq 1 50); do
		if [ "$(systemctl is-active xnu-selkies 2>/dev/null || true)" = "active" ] &&
		   ss -tln 2>/dev/null | grep -E ":${PORT}[[:space:]]" >/dev/null; then
			ok=1
			break
		fi
		sleep 0.2
	done

	if [ "$ok" != 1 ]; then
		echo "error: xnu-selkies failed to start cleanly" >&2
		sudo journalctl -u xnu-selkies -n 40 --no-pager >&2 || true
		exit 1
	fi
	cmd_status
}

cmd_stop() {
	sudo systemctl stop xnu-selkies 2>/dev/null || true
	sudo rm -f "$RUN_SCRIPT"
	echo "xnu-selkies stopped"
}

cmd_status() {
	echo "services:"
	for u in xnu-selkies xnu-display xnudrmd; do
		printf '  %-14s %s\n' "$u:" "$(systemctl is-active "$u" 2>/dev/null || true)"
	done
	echo "processes:"
	ps -e -o pid,psr,pcpu,pmem,comm | awk 'NR==1 || /selkies|xnu-audio|xnu-clip|pw-play|xnu-sdl-viewer/' | sed 's/^/  /'
	echo "listen:"
	ss -tln 2>/dev/null | grep -E ":(${PORT}|${CLIP_PORT})[[:space:]]" | sed 's/^/  /' || echo "  (not listening on :$PORT)"
	local proto="http" host_ip
	[ "$ENABLE_HTTPS" = "true" ] && proto="https"
	host_ip=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
	[ -n "$host_ip" ] && echo "url: ${proto}://${host_ip}:${PORT}/"
	echo "display:"
	DISPLAY="$DISPLAY_NUM" xrandr --query 2>/dev/null | grep -E 'Screen 0| connected' | sed 's/^/  /' || echo "  (DISPLAY=$DISPLAY_NUM unavailable)"
	echo "modules:"
	lsmod 2>/dev/null | grep -E '^(fki|xnu)[[:space:]]' | sed 's/^/  /' || echo "  (none)"
	ls -la /dev/xnu-fb 2>/dev/null | sed 's/^/  /' || echo "  missing: /dev/xnu-fb"
}

case "${1:-}" in
	start)   cmd_start ;;
	stop)    cmd_stop ;;
	restart) cmd_stop; cmd_start ;;
	status)  cmd_status ;;
	-h|--help|"") usage; exit 0 ;;
	*) echo "unknown subcommand: $1" >&2; usage >&2; exit 2 ;;
esac
