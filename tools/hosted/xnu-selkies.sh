#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Manage Selkies (Scheme A) streaming attached to existing bare Xorg DISPLAY=:0
# (xnu-display.service / xnu-sdl-viewer), pinned to isolated HOSTCPUS (0,1).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HOSTCPUS="${HOSTCPUS:-0,1}"
SELKIES_USER="${SELKIES_USER:-nvidia}"
SELKIES_VENV="${SELKIES_VENV:-/home/$SELKIES_USER/venvs/selkies}"
SELKIES_BIN="${SELKIES_BIN:-$SELKIES_VENV/bin/selkies}"
DISPLAY_NUM="${DISPLAY_NUM:-:0}"
PORT="${PORT:-8080}"
MODE="${MODE:-websockets}"
ENCODER="${ENCODER:-h264enc}"
USE_CPU="${USE_CPU:-auto}"
FPS="${FPS:-60}"
BITRATE="${BITRATE:-8000}"
HEADLESS_WIDTH="${HEADLESS_WIDTH:-1920}"
HEADLESS_HEIGHT="${HEADLESS_HEIGHT:-1080}"
AUDIO_ENABLED="${AUDIO_ENABLED:-true}"
AUDIO_BRIDGE="${AUDIO_BRIDGE:-1}"
AUDIO_PORT="${AUDIO_PORT:-47130}"
AUDIO_RECV="${AUDIO_RECV:-$SCRIPT_DIR/xnu-audio/xnu-audio-recv.py}"
UI_TITLE="${UI_TITLE:-xnulinux ($(hostname -s))}"
RUN_SCRIPT="/run/xnu-selkies-run.sh"

usage() {
	cat <<EOF
Usage: $(basename "$0") <start|stop|restart|status>
  start     Attach Selkies to existing DISPLAY=$DISPLAY_NUM on port $PORT (CPUs $HOSTCPUS)
  stop      Stop xnu-selkies.service (keeps xnu-display/hosted macOS running)
  restart   Restart xnu-selkies.service
  status    Show xnu-selkies, display, CPU affinity, and xnu-display/xnudrmd status

Environment overrides:
  HOSTCPUS=$HOSTCPUS  PORT=$PORT  MODE=$MODE  ENCODER=$ENCODER  USE_CPU=$USE_CPU  FPS=$FPS  BITRATE=$BITRATE
  HEADLESS_WIDTH=$HEADLESS_WIDTH  HEADLESS_HEIGHT=$HEADLESS_HEIGHT  AUDIO_BRIDGE=$AUDIO_BRIDGE
EOF
}

resolve_use_cpu() {
	if [ "$USE_CPU" = "true" ] || [ "$USE_CPU" = "false" ]; then
		echo "$USE_CPU"
		return 0
	fi
	local codec="h264"
	case "$ENCODER" in
		h265enc|hevc) codec="h265" ;;
		av1enc)       codec="av1" ;;
		vp8enc)       codec="vp8" ;;
		vp9enc)       codec="vp9" ;;
	esac
	local res
	res=$(DISPLAY="$DISPLAY_NUM" "$SELKIES_VENV/bin/python" - "$codec" <<'PY' 2>/dev/null || true
import os, sys, time, pixelflux
out_fd = os.dup(1)
devnull = os.open(os.devnull, os.O_WRONLY)
os.dup2(devnull, 1)
os.close(devnull)
codec = sys.argv[1]
got = [0]
cs = pixelflux.CaptureSettings()
cs.capture_width = 1920
cs.capture_height = 1080
cs.auto_adjust_screen_capture_size = True
cs.target_fps = 30
cs.codec = codec
cs.use_cpu = False
cs.encode_node_index = -2
cs.auto_gpu = "true"
cs.video_fullframe = True
cap = pixelflux.ScreenCapture()
cap.start_capture(lambda _r: got.__setitem__(0, got[0] + 1), cs)
deadline = time.monotonic() + 0.6
while time.monotonic() < deadline and got[0] == 0:
    time.sleep(0.05)
cap.stop_capture()
os.write(out_fd, b"false\n" if got[0] > 0 else b"true\n")
os.close(out_fd)
PY
)
	case "$res" in
		true|false) echo "$res" ;;
		*) echo "true" ;;
	esac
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

	local use_cpu_resolved
	use_cpu_resolved=$(resolve_use_cpu)

	local run_tmp
	run_tmp=$(sudo mktemp /run/xnu-selkies-run.XXXXXX)
	sudo tee "$run_tmp" >/dev/null <<EOF
#!/bin/bash
set -euo pipefail
export DISPLAY=$(printf '%q' "$DISPLAY_NUM")
export XDG_RUNTIME_DIR=$(printf '%q' "/run/user/$selkies_uid")
export PULSE_SERVER=$(printf '%q' "unix:/run/user/$selkies_uid/pulse/native")
export DBUS_SESSION_BUS_ADDRESS=$(printf '%q' "unix:path=/run/user/$selkies_uid/bus")
SELKIES_BIN=$(printf '%q' "$SELKIES_BIN")
PORT=$(printf '%q' "$PORT")
MODE=$(printf '%q' "$MODE")
ENCODER=$(printf '%q' "$ENCODER")
USE_CPU_FLAG=$(printf '%q' "$use_cpu_resolved")
FPS=$(printf '%q' "$FPS")
BITRATE=$(printf '%q' "$BITRATE")
AUDIO_ENABLED=$(printf '%q' "$AUDIO_ENABLED")
AUDIO_BRIDGE=$(printf '%q' "$AUDIO_BRIDGE")
AUDIO_PORT=$(printf '%q' "$AUDIO_PORT")
AUDIO_RECV=$(printf '%q' "$AUDIO_RECV")
UI_TITLE=$(printf '%q' "$UI_TITLE")
EOF
	sudo tee -a "$run_tmp" >/dev/null <<'EOF'
audio_pid=""
cleanup() {
	if [ -n "$audio_pid" ] && kill -0 "$audio_pid" 2>/dev/null; then
		kill "$audio_pid" 2>/dev/null || true
		wait "$audio_pid" 2>/dev/null || true
	fi
}
trap cleanup EXIT INT TERM

if [ "$AUDIO_BRIDGE" = "1" ] && [ "$AUDIO_ENABLED" = "true" ] && [ -f "$AUDIO_RECV" ]; then
	if ! ss -uln 2>/dev/null | grep -qE ":${AUDIO_PORT}[[:space:]]"; then
		python3 "$AUDIO_RECV" --port "$AUDIO_PORT" >/dev/null 2>&1 &
		audio_pid=$!
	fi
fi

"$SELKIES_BIN" \
	--public \
	--port "$PORT" \
	--enable-basic-auth=false \
	--enable-resize=false \
	--mode "$MODE" \
	--encoder "$ENCODER" \
	--use-cpu="$USE_CPU_FLAG" \
	--cpu-encode-threading=false \
	--framerate "$FPS" \
	--video-bitrate "$BITRATE" \
	--rate-control-mode cbr \
	--enable-clipboard=true \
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
		-p CPUAffinity="$HOSTCPUS" \
		-p User="$SELKIES_USER" \
		-p Group="$SELKIES_USER" \
		-p Restart=no \
		/bin/bash "$RUN_SCRIPT"

	local ok=0
	for _ in $(seq 1 50); do
		if [ "$(systemctl is-active xnu-selkies 2>/dev/null || true)" = "active" ] &&
		   ss -tln 2>/dev/null | grep -qE ":${PORT}[[:space:]]"; then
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
	ps -e -o pid,psr,pcpu,pmem,comm | awk 'NR==1 || /selkies|xnu-audio|pw-play|xnu-sdl-viewer/' | sed 's/^/  /'
	echo "listen:"
	ss -tln 2>/dev/null | grep -E ":${PORT}[[:space:]]" | sed 's/^/  /' || echo "  (not listening on :$PORT)"
	echo "display:"
	DISPLAY="$DISPLAY_NUM" xrandr --query 2>/dev/null | grep -E 'Screen 0| connected' | sed 's/^/  /' || echo "  (DISPLAY=$DISPLAY_NUM unavailable)"
	echo "modules:"
	lsmod | grep -E '^(fki|xnu)[[:space:]]' | sed 's/^/  /' || echo "  (none)"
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
