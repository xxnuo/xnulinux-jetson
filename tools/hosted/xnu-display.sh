#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Replace the host Ubuntu desktop (gdm3) with direct fullscreen macOS output
# rendered by xnu-sdl-viewer over bare Xorg :0 vt1, and restore gdm3 on stop.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
VIEWER="${VIEWER:-$SCRIPT_DIR/xnu-sdl-viewer}"
FB_PATH="${FB_PATH:-/dev/xnu-fb}"
INPUT_PATH="${INPUT_PATH:-/var/tmp/xnu-input}"
FPS="${FPS:-60}"
HEADLESS_WIDTH="${HEADLESS_WIDTH:-1920}"
HEADLESS_HEIGHT="${HEADLESS_HEIGHT:-1080}"
SWAP_ALT_CMD="${SWAP_ALT_CMD:-0}"
NATURAL_SCROLL="${NATURAL_SCROLL:-0}"
SCROLL_SCALE="${SCROLL_SCALE:-1.0}"
SCALE_QUALITY="${SCALE_QUALITY:-1}"
if [ -z "${HOSTCPUS:-}" ]; then
	HOSTCPUS=$(systemctl show -p AllowedCPUs --value user.slice 2>/dev/null || true)
	HOSTCPUS=${HOSTCPUS:-0,1}
fi
DISPLAY_CPUS="${DISPLAY_CPUS:-$HOSTCPUS}"
DISPLAY_NICE="${DISPLAY_NICE:--2}"
DISPLAY_CPU_WEIGHT="${DISPLAY_CPU_WEIGHT:-150}"
VIEWER_USER="${VIEWER_USER:-nvidia}"
XINITRC="${XINITRC:-/run/xnu-display-xinitrc}"
XNU_BOOT_SH="${XNU_BOOT_SH:-$SCRIPT_DIR/../../scripts/xnulinux-boot.sh}"

usage() {
	cat <<EOF
Usage: $(basename "$0") <start|stop|restart|status|stop-all>
  start     Stop gdm3/xnu-stream and output macOS fullscreen on Xorg :0 (vt1)
  stop      Stop xnu-display and restore Ubuntu gdm3 (keeps hosted macOS running)
  restart   Restart xnu-display
  status    Show display, viewer, xnu/fki module, and DRM connector status
  stop-all  Stop xnu-display/xnu-stream, stop hosted macOS, and restore gdm3

Environment overrides:
  FPS=$FPS  HOSTCPUS=$HOSTCPUS  DISPLAY_CPUS=$DISPLAY_CPUS  DISPLAY_NICE=$DISPLAY_NICE  DISPLAY_CPU_WEIGHT=$DISPLAY_CPU_WEIGHT
  HEADLESS_WIDTH=$HEADLESS_WIDTH  HEADLESS_HEIGHT=$HEADLESS_HEIGHT
  SWAP_ALT_CMD=$SWAP_ALT_CMD  NATURAL_SCROLL=$NATURAL_SCROLL  SCROLL_SCALE=$SCROLL_SCALE  SCALE_QUALITY=$SCALE_QUALITY
EOF
}

drm_summary() {
	local found=0
	for f in /sys/class/drm/card*-*/status; do
		[ -e "$f" ] || continue
		found=1
		local name st mode
		name=$(basename "$(dirname "$f")")
		st=$(tr -d '\n' < "$f")
		mode=$(head -n1 "${f%status}modes" 2>/dev/null || true)
		echo "  $name: $st${mode:+ ($mode)}"
	done
	[ "$found" = 1 ] || echo "  (none)"
}

cmd_start() {
	if [ ! -x "$VIEWER" ]; then
		make -s -C "$SCRIPT_DIR" xnu-sdl-viewer
	fi
	if [ ! -e "$FB_PATH" ]; then
		echo "error: framebuffer $FB_PATH does not exist (is hosted macOS running?)" >&2
		exit 1
	fi

	sudo systemctl stop xnu-stream 2>/dev/null || true
	sudo systemctl stop xnu-display 2>/dev/null || true
	sudo systemctl reset-failed xnu-display 2>/dev/null || true
	sudo systemctl stop gdm3 2>/dev/null || true

	if [ "$FB_PATH" = "/dev/xnu-fb" ]; then
		sudo chmod 644 /dev/xnu-fb
	fi
	if [ ! -e "$INPUT_PATH" ]; then
		sudo -u "$VIEWER_USER" touch "$INPUT_PATH"
	else
		sudo chown "$VIEWER_USER:$VIEWER_USER" "$INPUT_PATH"
		sudo chmod 664 "$INPUT_PATH"
	fi

	local xinitrc_tmp
	xinitrc_tmp=$(sudo mktemp /run/xnu-display-xinitrc.XXXXXX)
	sudo tee "$xinitrc_tmp" >/dev/null <<EOF
#!/bin/bash
set -u
VIEWER=$(printf '%q' "$VIEWER")
FB_PATH=$(printf '%q' "$FB_PATH")
INPUT_PATH=$(printf '%q' "$INPUT_PATH")
FPS=$(printf '%q' "$FPS")
HEADLESS_WIDTH=$(printf '%q' "$HEADLESS_WIDTH")
HEADLESS_HEIGHT=$(printf '%q' "$HEADLESS_HEIGHT")
SWAP_ALT_CMD=$(printf '%q' "$SWAP_ALT_CMD")
NATURAL_SCROLL=$(printf '%q' "$NATURAL_SCROLL")
SCROLL_SCALE=$(printf '%q' "$SCROLL_SCALE")
SCALE_QUALITY=$(printf '%q' "$SCALE_QUALITY")
VIEWER_USER=$(printf '%q' "$VIEWER_USER")
EOF
	sudo tee -a "$xinitrc_tmp" >/dev/null <<'EOF'
export DISPLAY=:0
xset s off -dpms s noblank 2>/dev/null || true
xsetroot -cursor_name left_ptr 2>/dev/null || true
xrandr --auto 2>/dev/null || true
# On NVIDIA Xorg (Orin HDMI), enable ForceCompositionPipeline for tear-free scanout & XShm capture.
if command -v nvidia-settings >/dev/null 2>&1; then
	OUT=$(xrandr --query 2>/dev/null | awk '/ connected/{print $1; exit}')
	if [ -n "$OUT" ]; then
		nvidia-settings --assign CurrentMetaMode="${OUT}: nvidia-auto-select +0+0 {ForceCompositionPipeline=On}" >/dev/null 2>&1 || true
	fi
fi
# On headless boards (e.g. Thor), configure a full-size virtual framebuffer before
# starting xnu-sdl-viewer so Xorg does not stay stuck at 8x8.
if ! xrandr --query 2>/dev/null | grep -q ' connected'; then
	xrandr --fb "${HEADLESS_WIDTH}x${HEADLESS_HEIGHT}" 2>/dev/null || true
fi
xhost +SI:localuser:"$VIEWER_USER" >/dev/null 2>&1 || true

drm_state() {
	for f in /sys/class/drm/card*-*/status; do
		[ -e "$f" ] || continue
		printf '%s=%s;' "$(basename "$(dirname "$f")")" "$(cat "$f")"
	done
}

viewer_pid=""
udev_pid=""
sleep_pid=""
stop_req=0
hotplug_req=0
cleanup() {
	stop_req=1
	if [ -n "$sleep_pid" ] && kill -0 "$sleep_pid" 2>/dev/null; then
		kill "$sleep_pid" 2>/dev/null || true
	fi
	if [ -n "$udev_pid" ]; then
		pkill -TERM -P "$udev_pid" 2>/dev/null || true
		kill "$udev_pid" 2>/dev/null || true
		wait "$udev_pid" 2>/dev/null || true
		udev_pid=""
	fi
	if [ -n "$viewer_pid" ] && kill -0 "$viewer_pid" 2>/dev/null; then
		kill "$viewer_pid" 2>/dev/null || true
		wait "$viewer_pid" 2>/dev/null || true
	fi
}
trap cleanup TERM INT EXIT
trap 'hotplug_req=1' USR1

if command -v udevadm >/dev/null 2>&1; then
	parent_pid=$$
	(
		udevadm monitor --udev --subsystem-match=drm 2>/dev/null | while IFS= read -r line; do
			case "$line" in
			*change*) kill -USR1 "$parent_pid" 2>/dev/null || exit 0 ;;
			esac
		done
	) &
	udev_pid=$!
fi

last_state="$(drm_state)"
while [ "$stop_req" -eq 0 ]; do
	sudo -u "$VIEWER_USER" env \
		DISPLAY=:0 \
		SDL_VIDEO_MINIMIZE_ON_FOCUS_LOSS=0 \
		SDL_VIDEO_ALLOW_SCREENSAVER=1 \
		XNU_SWAP_ALT_CMD="$SWAP_ALT_CMD" \
		XNU_NATURAL_SCROLL="$NATURAL_SCROLL" \
		XNU_SCROLL_SCALE="$SCROLL_SCALE" \
		XNU_SCALE_QUALITY="$SCALE_QUALITY" \
		"$VIEWER" --fullscreen --fb "$FB_PATH" --input "$INPUT_PATH" --fps "$FPS" &
	viewer_pid=$!

	while [ "$stop_req" -eq 0 ] && kill -0 "$viewer_pid" 2>/dev/null; do
		if [ -n "$udev_pid" ]; then
			wait "$viewer_pid" 2>/dev/null || true
		else
			sleep 30 &
			sleep_pid=$!
			wait "$sleep_pid" 2>/dev/null || true
			sleep_pid=""
			hotplug_req=1
		fi
		if [ "$stop_req" -eq 0 ] && [ "$hotplug_req" -eq 1 ]; then
			hotplug_req=0
			cur_state="$(drm_state)"
			if [ "$cur_state" != "$last_state" ]; then
				last_state="$cur_state"
				xrandr --auto 2>/dev/null || true
				if ! xrandr --query 2>/dev/null | grep -q ' connected'; then
					xrandr --fb "${HEADLESS_WIDTH}x${HEADLESS_HEIGHT}" 2>/dev/null || true
				fi
				kill "$viewer_pid" 2>/dev/null || true
				break
			fi
		fi
	done

	wait "$viewer_pid" 2>/dev/null || true
	viewer_pid=""
	[ "$stop_req" -eq 0 ] && sleep 0.5
done
EOF
	sudo chmod 0755 "$xinitrc_tmp"
	sudo mv -f "$xinitrc_tmp" "$XINITRC"

	sudo systemd-run --unit xnu-display --collect \
		-p CPUAffinity="$DISPLAY_CPUS" \
		-p Nice="$DISPLAY_NICE" \
		-p CPUWeight="$DISPLAY_CPU_WEIGHT" \
		-p Restart=no \
		/usr/bin/xinit "$XINITRC" -- /usr/bin/Xorg :0 vt1 -nolisten tcp -keeptty

	local ok=0
	for _ in $(seq 1 40); do
		if [ "$(systemctl is-active xnu-display 2>/dev/null || true)" = "active" ] &&
		   pgrep -u "$VIEWER_USER" -x xnu-sdl-viewer >/dev/null 2>&1; then
			ok=1
			break
		fi
		sleep 0.2
	done

	if [ "$ok" != 1 ]; then
		echo "error: xnu-display failed to start cleanly" >&2
		sudo journalctl -u xnu-display -n 30 --no-pager >&2 || true
		exit 1
	fi
	cmd_status
}

cmd_stop() {
	sudo systemctl stop xnu-display 2>/dev/null || true
	sudo rm -f "$XINITRC"
	sudo systemctl start gdm3 2>/dev/null || true
	echo "xnu-display stopped; gdm3 restored"
}

cmd_stop_all() {
	sudo systemctl stop xnu-display 2>/dev/null || true
	sudo systemctl stop xnu-stream 2>/dev/null || true
	sudo rm -f "$XINITRC"
	bash "$XNU_BOOT_SH" stop
	sudo systemctl start gdm3 2>/dev/null || true
	echo "xnu-display stopped, hosted macOS stopped, gdm3 restored"
}

cmd_status() {
	echo "services:"
	for u in xnu-display gdm3 xnu-stream xnudrmd; do
		printf '  %-12s %s\n' "$u:" "$(systemctl is-active "$u" 2>/dev/null || true)"
	done
	echo "modules:"
	lsmod | grep -E '^(fki|xnu)[[:space:]]' | sed 's/^/  /' || echo "  (none)"
	echo "fb:"
	ls -la "$FB_PATH" 2>/dev/null | sed 's/^/  /' || echo "  missing: $FB_PATH"
	echo "viewer:"
	ps -o pid,psr,pcpu,user,args -C xnu-sdl-viewer 2>/dev/null | sed 's/^/  /' || echo "  (not running)"
	echo "drm:"
	drm_summary
}

case "${1:-}" in
	start)    cmd_start ;;
	stop)     cmd_stop ;;
	restart)  cmd_stop; cmd_start ;;
	status)   cmd_status ;;
	stop-all) cmd_stop_all ;;
	-h|--help|"") usage; exit 0 ;;
	*) echo "unknown subcommand: $1" >&2; usage >&2; exit 2 ;;
esac
