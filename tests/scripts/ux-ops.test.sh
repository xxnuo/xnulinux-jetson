#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Tests for ux-ops improvements:
# - vm-net-up.sh: static DHCP lease from identity file, safe TCPMSS fallback, SSH/dev port forwarding
# - xnulinux-boot.sh / xnu-tune-host.sh / install-service.sh --with-stack / xnu-stack.sh
# - macos-dev-tune.sh: --dry-run and idempotent --dev ~/.zprofile update
# - peripherals: xnu-audio-recv.py reconnect resilience, xnu-clip-sync.py preemption/UTF-8/oversize safety,
#                xnu-share.sh WebDAV atomic PUT + ETag + RO protection
. "$(dirname "$0")/lib.sh"
[ "$(uname -s)" = Linux ] || { echo "skipped: ux-ops tests require Linux"; exit 0; }
sandbox_repo tools/hosted

# ---- 1. vm-net-up.sh: static DHCP lease, quiet TCPMSS failure, SSH & dev port forwards
stub sudo <<'EOF'
while [ $# -gt 0 ]; do case $1 in -n|-E|-k) shift;; *=*) export "$1"; shift;; *) break;; esac; done
exec "$@"
EOF
stub ip <<'EOF'
case "$*" in "route show default") echo "default via 192.168.1.1 dev eth0";; esac
exit 0
EOF
stub iptables <<'EOF'
case " $* " in
  *" -C "*) exit 1;;
  *" TCPMSS "*) echo "Warning: Extension TCPMSS revision 0 not supported" >&2; exit 2;;
esac
exit 0
EOF
stub sysctl < /dev/null
stub ethtool < /dev/null
stub dnsmasq <<'EOF'
echo "$*" > "$T/dnsmasq.args"
exit 0
EOF

cat > "$T/id.conf" <<'EOF'
XNU_MAC="02:58:4e:aa:bb:cc"
EOF

IDENTITY_FILE="$T/id.conf" GUEST_IP=192.168.77.2 XNU_SSH_PORT=2222 XNU_PORT_FORWARDS="3000:3000,5353:5353/udp" \
  /bin/bash "$T/repo/scripts/vm-net-up.sh" > "$T/net.out" 2>&1; s=$?
check 'vm-net-up.sh exits 0 even when kernel lacks xt_TCPMSS' [ "$s" = 0 ]
check '... without leaking the noisy TCPMSS warning' not grep -q 'Extension TCPMSS' "$T/net.out"
check '... pins static DHCP lease for XNU_MAC from IDENTITY_FILE' \
  grep -q -- '--dhcp-host=02:58:4e:aa:bb:cc,192.168.77.2,macos,12h' "$T/dnsmasq.args"
check '... reserves .2-.9 outside the dynamic DHCP range' \
  grep -q -- '--dhcp-range=192.168.77.10,192.168.77.50,12h' "$T/dnsmasq.args"
check '... adds host-record for macos.xnu.local' \
  grep -q -- '--host-record=macos.xnu.local,192.168.77.2' "$T/dnsmasq.args"
check '... installs DNAT + FORWARD rules for XNU_SSH_PORT and XNU_PORT_FORWARDS' \
  eval 'called "^iptables -t nat -A PREROUTING ! -i xnu0 -p tcp --dport 2222 -j DNAT --to-destination 192.168.77.2:22$" && called "^iptables -t nat -A PREROUTING ! -i xnu0 -p udp --dport 5353 -j DNAT --to-destination 192.168.77.2:5353$"'

# ---- 2. install-service.sh --with-stack & remove
R=$T/root; export R
mkdir -p "$R/etc/systemd/system" "$R/var/tmp" "$R/sys/module"
printf 'ROOT_UUID=11111111-2222-3333-4444-555555555555\nBOOT_UUID=66666666-7777-8888-9999-000000000000\n' > "$R/var/tmp/mac.conf"
sed -e "s|/sys/module|$R/sys/module|g" -e "s|/etc/|$R/etc/|g" -e "s|/var/tmp|$R/var/tmp|g" \
  "$REPO/scripts/install-service.sh" > "$T/repo/scripts/install-service.sh"
stub systemctl < /dev/null
/bin/bash "$T/repo/scripts/install-service.sh" --with-stack > "$T/inst.out" 2>&1; s=$?
check 'install-service.sh --with-stack installs xnulinux.service and xnu-stack.service' \
  [ "$s" = 0 -a -s "$R/etc/systemd/system/xnulinux.service" -a -s "$R/etc/systemd/system/xnu-stack.service" ]
/bin/bash "$T/repo/scripts/install-service.sh" remove > "$T/rem.out" 2>&1; s=$?
check 'install-service.sh remove removes both xnulinux.service and xnu-stack.service' \
  [ "$s" = 0 -a ! -e "$R/etc/systemd/system/xnulinux.service" -a ! -e "$R/etc/systemd/system/xnu-stack.service" ]

# ---- 3. xnu-tune-host.sh thermal-safe jetson_clocks backoff & status
stub jetson_clocks <<'EOF'
case "${1:-}" in
  --store) echo "saved" > "$2" ;;
  --restore) echo "restored:$2" >> "$T/jc.log" ;;
  *) echo "applied" >> "$T/jc.log" ;;
esac
EOF
mkdir -p "$R/sys/module/fki/parameters" "$R/sys/module/xnu/parameters" "$R/sys/devices/virtual/thermal/thermal_zone0" "$R/sys/devices/system/cpu/cpu0/cpufreq"
echo 100 > "$R/sys/module/fki/parameters/hc_poll_us"
echo 82000 > "$R/sys/devices/virtual/thermal/thermal_zone0/temp"
echo performance > "$R/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor"
echo saved > "$T/jc-state.conf"
sed -e "s|/sys/module|$R/sys/module|g" -e "s|/sys/devices/virtual/thermal|$R/sys/devices/virtual/thermal|g" \
    -e "s|/sys/devices/system/cpu|$R/sys/devices/system/cpu|g" \
  "$REPO/scripts/xnu-tune-host.sh" > "$T/repo/scripts/xnu-tune-host.sh"
JETSON_CLOCKS_STATE="$T/jc-state.conf" /bin/bash "$T/repo/scripts/xnu-tune-host.sh" --once > "$T/tune.out" 2>&1; s=$?
check 'xnu-tune-host.sh thermal backoff sets hc_poll_us=0 and restores jetson_clocks' \
  eval '[ "$s" = 0 ] && grep -q "state=thermal_backoff" "$T/tune.out" && [ "$(cat "$R/sys/module/fki/parameters/hc_poll_us")" = 0 ] && grep -q "restored:$T/jc-state.conf" "$T/jc.log"'
check 'xnu-tune-host.sh reports cpu_gov and jetson_clocks state' \
  grep -q 'cpu_gov=performance jetson_clocks=backed_off' "$T/tune.out"

# xnu-tune-host.sh tracks virgl_render_server / virgl-*-gpu workers and defaults to 200us active / 50us idle
mkdir -p "$T/vproc/4242"
printf '1 2 3 4 5 6 7 8 9 10 11 12 13 (virgl-1-gpu_ren) S 1 1 1 0 -1 0 0 0 0 0 500 500 0 0\n' > "$T/vproc/4242/stat"
echo 50000 > "$R/sys/devices/virtual/thermal/thermal_zone0/temp"
echo 50 > "$R/sys/module/fki/parameters/hc_poll_us"
mkdir -p "$R/sys/module/xnu"
stub pgrep <<'EOF'
printf '%s\n' "$*" > "$T/pgrep.args"
echo 4242
EOF
sed -e "s|/sys/module|$R/sys/module|g" -e "s|/sys/devices/virtual/thermal|$R/sys/devices/virtual/thermal|g" \
    -e "s|/sys/devices/system/cpu|$R/sys/devices/system/cpu|g" -e "s|/proc/\\\$pid/stat|$T/vproc/\\\$pid/stat|g" \
  "$REPO/scripts/xnu-tune-host.sh" > "$T/repo/scripts/xnu-tune-host-virgl.sh"
ACTIVITY_SAMPLE_S=0.01 JETSON_CLOCKS_STATE="$T/jc-state.conf" /bin/bash "$T/repo/scripts/xnu-tune-host-virgl.sh" --once > "$T/tune-virgl-idle.out" 2>&1; s=$?
check 'xnu-tune-host.sh uses 50us idle poll when virgl workers have zero delta and queries virgl patterns' \
  eval '[ "$s" = 0 ] && grep -q "state=idle .*drm_cpu_pct=0 target_hc_poll_us=50 hc_poll_us=50" "$T/tune-virgl-idle.out" && grep -qF "virgl_render_se" "$T/pgrep.args" && grep -qF "virgl-[0-9]+-gpu" "$T/pgrep.args"'
# Verify active state raises hc_poll_us to 200 when virgl worker ticks advance
stub pgrep <<'EOF'
if [ ! -e "$T/virgl-ticked" ]; then
  : > "$T/virgl-ticked"
else
  printf '1 2 3 4 5 6 7 8 9 10 11 12 13 (virgl-1-gpu_ren) S 1 1 1 0 -1 0 0 0 0 0 550 550 0 0\n' > "$T/vproc/4242/stat"
fi
echo 4242
EOF
ACTIVITY_SAMPLE_S=0.05 JETSON_CLOCKS_STATE="$T/jc-state.conf" /bin/bash "$T/repo/scripts/xnu-tune-host-virgl.sh" --once > "$T/tune-virgl-active.out" 2>&1; s=$?
check 'xnu-tune-host.sh promotes to state=active and hc_poll_us=200 on virgl worker CPU activity' \
  eval '[ "$s" = 0 ] && grep -q "state=active .*target_hc_poll_us=200 hc_poll_us=200" "$T/tune-virgl-active.out"'
rm -rf "$R/sys/module/xnu"
stub pgrep < /dev/null

# ---- 4. macos-dev-tune.sh --dry-run, --srgb, --audio-fix, --status, --revert, and idempotent --dev
stub defaults <<'EOF'
case "$*" in
  "-currentHost write -g com.apple.ColorSync.Devices -dict-add "*)
    shift 5
    printf '{\n    "%s" = {\n        CustomProfiles = {\n            1 = "%s";\n        };\n    };\n}\n' \
      "$1" "$(printf '%s' "$2" | sed -n 's|.*<string>\(.*\)</string>.*|\1|p')" > "$T/colorsync.plist"
    ;;
  "-currentHost read -g com.apple.ColorSync.Devices")
    if [ -f "$T/colorsync.plist" ]; then
      cat "$T/colorsync.plist"
    else
      exit 1
    fi
    ;;
  "-currentHost delete -g com.apple.ColorSync.Devices")
    rm -f "$T/colorsync.plist"
    ;;
esac
exit 0
EOF
stub mdutil < /dev/null
stub launchctl < /dev/null
stub sysctl <<'EOF'
if [ "$*" = "-n kern.bootargs" ]; then echo "amfi_get_out_of_my_way=1 bt-transport-override=10"; fi
EOF
/bin/bash "$T/repo/scripts/macos-dev-tune.sh" --apply --all --ssh --dry-run > "$T/macos-dry.out" 2>&1; s=$?
check 'macos-dev-tune.sh --dry-run --apply --all --ssh succeeds cleanly' \
  eval '[ "$s" = 0 ] && grep -q "reduceTransparency" "$T/macos-dry.out" && grep -q "display-srgb.sh srgb" "$T/macos-dry.out" && grep -q "mdutil" "$T/macos-dry.out" && grep -q "sshd" "$T/macos-dry.out"'
check '... never disables com.apple.bluetoothd in telemetry (avoids BTAudioHALPlugin/launchd spin)' \
  not grep -q 'launchctl disable system/com.apple.bluetoothd' "$T/macos-dry.out"
check '... re-enables com.apple.bluetoothd in --audio-fix when bt-transport-override=10 is set' \
  grep -q 'launchctl enable system/com.apple.bluetoothd' "$T/macos-dry.out"

# display-srgb.sh syntax, apply/status/reset, root-to-desktop-user targeting, and macos-dev-tune --srgb
sh -n "$T/repo/tools/hosted/display-srgb.sh"
check 'display-srgb.sh passes POSIX sh -n syntax check' [ $? = 0 ]

/bin/bash "$T/repo/scripts/macos-dev-tune.sh" --status > "$T/macos-st0.out" 2>&1
check 'macos-dev-tune.sh --status reports unset ColorSync sRGB profile before apply' \
  grep -q 'colorSyncSRGB:.*default (unset for Device.mntr.44726F69-6456-4D00-0000-000000000001)' "$T/macos-st0.out"

/bin/bash "$T/repo/scripts/macos-dev-tune.sh" --apply --srgb > "$T/macos-srgb.out" 2>&1; s=$?
/bin/bash "$T/repo/scripts/macos-dev-tune.sh" --status > "$T/macos-st1.out" 2>&1
check 'macos-dev-tune.sh --apply --srgb binds XnuDisplay to sRGB Profile.icc and shows up in --status' \
  eval '[ "$s" = 0 ] && grep -q "srgb (Device.mntr.44726F69-6456-4D00-0000-000000000001 -> /System/Library/ColorSync/Profiles/sRGB Profile.icc)" "$T/macos-st1.out"'

/bin/bash "$T/repo/scripts/macos-dev-tune.sh" --revert --srgb > "$T/macos-srgb-rev.out" 2>&1; s=$?
/bin/bash "$T/repo/scripts/macos-dev-tune.sh" --status > "$T/macos-st2.out" 2>&1
check 'macos-dev-tune.sh --revert --srgb clears ColorSync profile binding' \
  eval '[ "$s" = 0 ] && grep -q "default (unset for Device.mntr.44726F69-6456-4D00-0000-000000000001)" "$T/macos-st2.out"'

# Standalone macos-dev-tune.sh fallback (when tools/hosted/display-srgb.sh is absent)
SRGB_SCRIPT="$T/nonexistent-display-srgb.sh" /bin/bash "$T/repo/scripts/macos-dev-tune.sh" --apply --srgb > "$T/macos-srgb-fb.out" 2>&1; s=$?
SRGB_SCRIPT="$T/nonexistent-display-srgb.sh" /bin/bash "$T/repo/scripts/macos-dev-tune.sh" --status > "$T/macos-st3.out" 2>&1
check 'macos-dev-tune.sh --srgb works standalone when display-srgb.sh is not beside it' \
  eval '[ "$s" = 0 ] && grep -q "srgb (Device.mntr.44726F69-6456-4D00-0000-000000000001 -> /System/Library/ColorSync/Profiles/sRGB Profile.icc)" "$T/macos-st3.out"'

# display-srgb.sh direct root invocation resolves logged-in desktop user via SUDO_USER and /dev/console
mkdir -p "$T/rootbin"
stub id "$T/rootbin" <<'EOF'
if [ "${1:-}" = "-u" ] && [ "${2:-}" = "xnu" ]; then echo 501; else echo 0; fi
EOF
stub stat "$T/rootbin" <<'EOF'
if [ "${1:-}" = "-f" ] && [ "${2:-}" = "%Su" ]; then echo xnu; else /usr/bin/stat "$@"; fi
EOF
stub sudo "$T/rootbin" <<'EOF'
while [ $# -gt 0 ]; do case $1 in -u) shift 2;; -H|-n|-E|-k) shift;; *=*) export "$1"; shift;; *) break;; esac; done
exec "$@"
EOF
stub launchctl "$T/rootbin" <<'EOF'
if [ "${1:-}" = "print" ] && [ "${2:-}" = "gui/501" ]; then exit 0; fi
if [ "${1:-}" = "asuser" ]; then shift 2; exec "$@"; fi
exit 0
EOF
PATH="$T/rootbin:$PATH" SUDO_USER=xnu sh "$T/repo/tools/hosted/display-srgb.sh" srgb > "$T/srgb-root-sudo.out" 2>&1; s=$?
check 'display-srgb.sh run as root under SUDO_USER targets desktop user via launchctl asuser + sudo -u -H' \
  eval '[ "$s" = 0 ] && grep -q "(user: xnu)" "$T/srgb-root-sudo.out" && called "^launchctl asuser 501 sudo -u xnu -H defaults -currentHost write -g com.apple.ColorSync.Devices"'
PATH="$T/rootbin:$PATH" env -u SUDO_USER sh "$T/repo/tools/hosted/display-srgb.sh" reset > "$T/srgb-root-cons.out" 2>&1; s=$?
check 'display-srgb.sh run as root from serial console resolves /dev/console owner (xnu)' \
  eval '[ "$s" = 0 ] && grep -q "(user: xnu)" "$T/srgb-root-cons.out" && called "^launchctl asuser 501 sudo -u xnu -H defaults -currentHost delete -g com.apple.ColorSync.Devices"'
sh "$T/repo/tools/hosted/display-srgb.sh" invalid-arg > "$T/srgb-bad.out" 2>&1; s=$?
check 'display-srgb.sh rejects unknown action with exit 2' [ "$s" = 2 ]

/bin/bash "$T/repo/scripts/macos-dev-tune.sh" --apply --dev > "$T/macos-dev.out" 2>&1
/bin/bash "$T/repo/scripts/macos-dev-tune.sh" --apply --dev >> "$T/macos-dev.out" 2>&1
check 'macos-dev-tune.sh --apply --dev updates ~/.zprofile idempotently' \
  [ "$(grep -c 'xnulinux-dev-env' "$HOME/.zprofile")" = 2 ]

# enable-audio.sh syntax + bluetoothd companion check
bash -n "$T/repo/tools/hosted/xnu-audio/enable-audio.sh"
check 'enable-audio.sh passes bash -n and re-enables com.apple.bluetoothd with bt-transport-override' \
  eval '[ $? = 0 ] && grep -q "launchctl enable system/com.apple.bluetoothd" "$T/repo/tools/hosted/xnu-audio/enable-audio.sh"'

# ---- 5. xnu-audio-recv.py reconnect resilience & frame alignment
stub pw-play <<'EOF'
if [ "${1:-}" = "--help" ]; then echo "pw-play --latency"; exit 0; fi
n=$(cat "$T/pw.count" 2>/dev/null || echo 0)
n=$((n + 1)); echo "$n" > "$T/pw.count"
if [ "$n" = 1 ]; then
  # First invocation accepts initial bytes then simulates PipeWire restart exit.
  head -c 16 > "$T/pw.out1"
  exit 1
fi
cat >> "$T/pw.out2"
EOF
python3 - "$T/repo/tools/hosted/xnu-audio/xnu-audio-recv.py" "$T" <<'PY'
import os, socket, subprocess, sys, time
script, tdir = sys.argv[1], sys.argv[2]
s_probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s_probe.bind(('127.0.0.1', 0))
port = s_probe.getsockname()[1]
s_probe.close()

p = subprocess.Popen(
    [sys.executable, script, '--bind', '127.0.0.1', '--port', str(port), '--player', 'pw-play', '--latency', '30'],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE,
)
try:
    time.sleep(0.25)
    tx = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    tx.sendto(b'\x01\x02\x03\x04' * 8, ('127.0.0.1', port))
    time.sleep(0.5)
    # Trigger reconnect after simulated PipeWire crash and send misaligned + aligned frames
    tx.sendto(b'\x11\x22\x33\x44\x55\x66', ('127.0.0.1', port))  # 6 bytes -> truncated to 4
    time.sleep(0.25)
    tx.close()
    assert p.poll() is None, 'xnu-audio-recv.py exited instead of reconnecting'
finally:
    p.terminate()
    p.wait(timeout=3)

cnt = int(open(os.path.join(tdir, 'pw.count')).read().strip())
assert cnt >= 2, f'expected pw-play respawn >= 2, got {cnt}'
out2 = open(os.path.join(tdir, 'pw.out2'), 'rb').read()
assert len(out2) >= 4 and len(out2) % 4 == 0, f'expected frame-aligned output, got len={len(out2)}'
assert out2[:4] == b'\x11\x22\x33\x44', f'unexpected pcm: {out2[:8]!r}'
PY
check 'xnu-audio-recv.py survives pw-play exit, reconnects, and keeps PCM frame-aligned' [ $? = 0 ]

# ---- 6. xnu-clip-sync.py: UTF-8 sync, oversize skip, and stale-guest preemption
python3 - "$T/repo/tools/hosted/xnu-clip-sync.py" "$T" <<'PY'
import json, os, socket, struct, subprocess, sys, time
script, tdir = sys.argv[1], sys.argv[2]
clip_file = os.path.join(tdir, 'clip.txt')
open(clip_file, 'w', encoding='utf-8').write('hello-你好')

probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
probe.bind(('127.0.0.1', 0))
port = probe.getsockname()[1]
probe.close()

srv = subprocess.Popen(
    [sys.executable, script, '--host', '--bind', '127.0.0.1', '--port', str(port),
     '--backend', 'none', '--clip-file', clip_file, '--token', 'secret',
     '--interval', '0.05', '--idle-interval', '0.1', '--max-bytes', '256'],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE,
)

def send_msg(sock, obj):
    raw = json.dumps(obj, ensure_ascii=False).encode('utf-8')
    sock.sendall(struct.pack('>I', len(raw)) + raw)

def recv_msg(sock):
    hdr = b''
    while len(hdr) < 4:
        c = sock.recv(4 - len(hdr))
        assert c, 'unexpected EOF'
        hdr += c
    (n,) = struct.unpack('>I', hdr)
    body = b''
    while len(body) < n:
        c = sock.recv(n - len(body))
        assert c, 'unexpected EOF body'
        body += c
    return json.loads(body.decode('utf-8'))

c1 = c2 = None
try:
    time.sleep(0.25)
    # Connect guest #1 and leave it half-open (simulating ungraceful macOS reboot)
    c1 = socket.create_connection(('127.0.0.1', port), timeout=2.0)
    send_msg(c1, {'type': 'auth', 'token': 'secret'})
    assert recv_msg(c1)['type'] == 'ok'
    init = recv_msg(c1)
    assert init == {'type': 'clip', 'text': 'hello-你好'}, init

    # Write oversized payload to host clip_file: daemon must skip it without dropping session
    open(clip_file, 'w', encoding='utf-8').write('A' * 500)
    time.sleep(0.2)
    assert srv.poll() is None, 'host daemon died on oversized clip file'

    # Connect guest #2 while c1 is still open: host must immediately preempt c1!
    c2 = socket.create_connection(('127.0.0.1', port), timeout=2.0)
    send_msg(c2, {'type': 'auth', 'token': 'secret'})
    assert recv_msg(c2)['type'] == 'ok'
    send_msg(c2, {'type': 'clip', 'text': 'from-mac-中文'})
    time.sleep(0.2)
    assert open(clip_file, 'r', encoding='utf-8').read() == 'from-mac-中文'
finally:
    for s in (c1, c2):
        if s:
            try: s.close()
            except OSError: pass
    srv.terminate()
    srv.wait(timeout=3)
PY
check 'xnu-clip-sync.py handles UTF-8, skips oversized payload, and preempts stale guest sessions' [ $? = 0 ]

# ---- 7. xnu-share.sh: --print-mount-cmd + WebDAV atomic PUT, ETag, PROPFIND, LOCK/UNLOCK, --ro
check 'xnu-share.sh --print-mount-cmd prints mount_webdav command' \
  eval '/bin/bash "$T/repo/tools/hosted/xnu-share.sh" --print-mount-cmd | grep -q "mount_webdav http://192.168.77.1:8088"'

mkdir -p "$T/share"
python3 - "$T/repo/tools/hosted/xnu-share.sh" "$T/share" <<'PY'
import http.client, os, socket, subprocess, sys, time
script, sdir = sys.argv[1], sys.argv[2]

probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
probe.bind(('127.0.0.1', 0))
port = probe.getsockname()[1]
probe.close()

p = subprocess.Popen(
    ['/bin/bash', script, '--bind', '127.0.0.1', '--port', str(port), '--no-wsgidav', '--quiet', sdir],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE,
)
try:
    time.sleep(0.35)
    conn = http.client.HTTPConnection('127.0.0.1', port, timeout=3)
    conn.request('OPTIONS', '/')
    r = conn.getresponse(); r.read()
    assert r.status == 200 and '1, 2' in r.getheader('DAV', '')

    conn.request('PUT', '/hello.txt', body=b'webdav-ok-123')
    r = conn.getresponse(); r.read()
    assert r.status == 201, r.status
    assert open(os.path.join(sdir, 'hello.txt'), 'rb').read() == b'webdav-ok-123'
    assert not any(f.startswith('.xnu-share.') for f in os.listdir(sdir))

    conn.request('GET', '/hello.txt')
    r = conn.getresponse(); body = r.read()
    assert r.status == 200 and body == b'webdav-ok-123' and r.getheader('ETag')

    conn.request('LOCK', '/hello.txt')
    r = conn.getresponse(); r.read()
    tok = r.getheader('Lock-Token')
    assert r.status == 200 and tok

    conn.request('UNLOCK', '/hello.txt', headers={'Lock-Token': tok})
    r = conn.getresponse(); r.read()
    assert r.status == 204

    conn.request('PROPFIND', '/', headers={'Depth': '1'})
    r = conn.getresponse(); xml = r.read()
    assert r.status == 207 and b'hello.txt' in xml
    conn.close()
finally:
    p.terminate()
    p.wait(timeout=3)
PY
check 'xnu-share.sh serves atomic PUT, ETag GET, LOCK/UNLOCK, and PROPFIND cleanly' [ $? = 0 ]

# ---- 7. xnu-selkies.sh Orin (tegra234) encoder fallback & Restart=on-failure
mkdir -p "$T/selkies/bin" "$T/selkies-run"
printf '#!/bin/bash\nexit 0\n' > "$T/selkies/bin/selkies"
chmod +x "$T/selkies/bin/selkies"
printf '#!/bin/bash\necho "V4L2_PROBE_SHOULD_NOT_RUN" >&2\nexit 1\n' > "$T/selkies/bin/python"
chmod +x "$T/selkies/bin/python"
stub systemctl <<'EOF'
case "${1:-}" in
  is-active) echo "active" ;;
esac
exit 0
EOF
stub systemd-run <<'EOF'
printf '%s\n' "$*" > "$T/systemd-run.args"
exit 0
EOF
stub ss <<'EOF'
echo "LISTEN 0 128 0.0.0.0:8080 0.0.0.0:*"
EOF
stub xrandr <<'EOF'
echo "Screen 0: minimum 8 x 8, current 1920 x 1080, maximum 32767 x 32767"
echo "DP-1 connected primary 1920x1080+0+0"
EOF
stub xwininfo <<'EOF'
exit 1
EOF
printf 'nvidia,p3737-0000+p3701-0005\0nvidia,tegra234\0' > "$T/dt-orin"
SELKIES_USER="$(id -un)" SELKIES_VENV="$T/selkies" ENABLE_HTTPS=false \
  DT_COMPAT_FILE="$T/dt-orin" RUN_SCRIPT="$T/selkies-run/run.sh" HOSTCPUS="0,1" \
  /bin/bash "$T/repo/tools/hosted/xnu-selkies.sh" start > "$T/selkies-orin.out" 2>&1; s=$?
check 'xnu-selkies.sh selects CPU/CRF backend automatically on Orin (tegra234) with Restart=on-failure' \
  eval '[ "$s" = 0 ] && grep -q "^USE_CPU_FLAG=true$" "$T/selkies-run/run.sh" && grep -q "^RESOLVED_BACKEND=cpu$" "$T/selkies-run/run.sh" && grep -q "^RATE_CONTROL_MODE=crf$" "$T/selkies-run/run.sh" && grep -q "^VIDEO_FULLCOLOR=true$" "$T/selkies-run/run.sh" && grep -qE "^VIDEO_CRF=14\\\\?,5-40$" "$T/selkies-run/run.sh" && grep -q -- "-p Restart=on-failure" "$T/systemd-run.args" && grep -q -- "-p Nice=-2" "$T/systemd-run.args" && grep -q -- "-p CPUWeight=150" "$T/systemd-run.args" && ! grep -q "V4L2_PROBE_SHOULD_NOT_RUN" "$T/selkies-orin.out"'
SELKIES_USER="$(id -un)" SELKIES_VENV="$T/selkies" ENABLE_HTTPS=false USE_CPU=false \
  SELKIES_NICE="-12" SELKIES_CPU_WEIGHT="600" SELKIES_CPUS="0" \
  DT_COMPAT_FILE="$T/dt-orin" RUN_SCRIPT="$T/selkies-run/run-hw.sh" HOSTCPUS="0,1" \
  /bin/bash "$T/repo/tools/hosted/xnu-selkies.sh" start > "$T/selkies-orin-hw.out" 2>&1; s=$?
check 'xnu-selkies.sh respects explicit USE_CPU=false override on Orin (tegra234)' \
  eval '[ "$s" = 0 ] && grep -q "^USE_CPU_FLAG=false$" "$T/selkies-run/run-hw.sh" && grep -q "^RESOLVED_BACKEND=hw$" "$T/selkies-run/run-hw.sh" && grep -q -- "-p Nice=-12" "$T/systemd-run.args" && grep -q -- "-p CPUWeight=600" "$T/systemd-run.args" && grep -q -- "-p CPUAffinity=0" "$T/systemd-run.args"'
check 'host display, boot, and stack scripts wire QoS Nice/CPUWeight defaults' \
  eval 'grep -q "DISPLAY_NICE=.*-2" "$T/repo/tools/hosted/xnu-display.sh" && grep -q "DISPLAY_CPU_WEIGHT=.*150" "$T/repo/tools/hosted/xnu-display.sh" && grep -q "XNUDRMD_RENDER_SERVER_NICE=.*0" "$T/repo/scripts/xnulinux-boot.sh" && grep -q "XNUDRMD_NICE=.*-2" "$T/repo/scripts/xnulinux-boot.sh" && grep -q "TUNE_HOST_NICE:-10" "$T/repo/scripts/xnu-stack.sh"'

stub xrandr <<'EOF'
echo "Screen 0: minimum 8 x 8, current 3840 x 2160, maximum 32767 x 32767"
echo "HDMI-0 connected primary 3840x2160+0+0"
EOF
SELKIES_USER="$(id -un)" SELKIES_VENV="$T/selkies" ENABLE_HTTPS=false \
  DT_COMPAT_FILE="$T/dt-orin" RUN_SCRIPT="$T/selkies-run/run-4k.sh" HOSTCPUS="0,1" \
  /bin/bash "$T/repo/tools/hosted/xnu-selkies.sh" start > "$T/selkies-4k.out" 2>&1; s=$?
check 'xnu-selkies.sh selects hardware-decodable 4:2:0 and CRF 20,16-40 automatically at 4K' \
  eval '[ "$s" = 0 ] && grep -q "^VIDEO_FULLCOLOR=false$" "$T/selkies-run/run-4k.sh" && grep -qE "^VIDEO_CRF=20\\\\?,16-40$" "$T/selkies-run/run-4k.sh"'
SELKIES_USER="$(id -un)" SELKIES_VENV="$T/selkies" ENABLE_HTTPS=false \
  VIDEO_FULLCOLOR=true VIDEO_CRF="14,5-40" \
  DT_COMPAT_FILE="$T/dt-orin" RUN_SCRIPT="$T/selkies-run/run-4k-override.sh" HOSTCPUS="0,1" \
  /bin/bash "$T/repo/tools/hosted/xnu-selkies.sh" start > "$T/selkies-4k-override.out" 2>&1; s=$?
check 'xnu-selkies.sh respects explicit VIDEO_FULLCOLOR and VIDEO_CRF overrides at 4K' \
  eval '[ "$s" = 0 ] && grep -q "^VIDEO_FULLCOLOR=true$" "$T/selkies-run/run-4k-override.sh" && grep -qE "^VIDEO_CRF=14\\\\?,5-40$" "$T/selkies-run/run-4k-override.sh"'

check 'xnu-selkies.sh wires clipboard bridge defaults and --enable-binary-clipboard into run script' \
  eval 'grep -q "^CLIP_BRIDGE=1$" "$T/selkies-run/run.sh" && grep -q "^CLIP_PORT=5989$" "$T/selkies-run/run.sh" && grep -q "^CLIPBOARD_ENABLED=true$" "$T/selkies-run/run.sh" && grep -q "^BINARY_CLIPBOARD=true$" "$T/selkies-run/run.sh" && grep -q -- "--enable-binary-clipboard=" "$T/selkies-run/run.sh"'

# ---- 8. xnu-clip-guest.pl + install-clip-guest.sh + clip_bin protocol
check 'install-clip-guest.sh passes bash -n' bash -n "$T/repo/tools/hosted/install-clip-guest.sh"
check 'xnu-clip-guest.pl passes perl -c' perl -c "$T/repo/tools/hosted/xnu-clip-guest.pl" >/dev/null 2>&1
check 'xnu-clip-sync.py exposes --backend x11' \
  eval 'python3 "$T/repo/tools/hosted/xnu-clip-sync.py" --help | grep -q "x11"'

cat > "$T/mock-clip-helper.py" <<'PY'
#!/usr/bin/env python3
import base64, os, sys

state_dir = os.environ['MOCK_CLIP_DIR']
out_path = os.path.join(state_dir, 'helper_out.txt')
in_path = os.path.join(state_dir, 'helper_in.txt')
last_seen = None

for line in sys.stdin:
    line = line.rstrip('\r\n')
    if line == 'QUIT':
        break
    if line == 'POLL':
        if os.path.exists(in_path):
            val = open(in_path, 'r', encoding='utf-8').read().strip()
            if val and val != last_seen:
                last_seen = val
                sys.stdout.write(val + '\n')
                sys.stdout.flush()
                continue
        sys.stdout.write('U\n')
        sys.stdout.flush()
    elif line.startswith('SET_TEXT '):
        raw = base64.b64decode(line[9:]).decode('utf-8')
        open(out_path, 'w', encoding='utf-8').write('T:' + raw)
        sys.stdout.write('OK\n')
        sys.stdout.flush()
    elif line.startswith('SET_BIN '):
        _, mime, b64 = line.split(' ', 2)
        open(out_path, 'w', encoding='utf-8').write(f'B:{mime}:{b64}')
        sys.stdout.write('OK\n')
        sys.stdout.flush()
    else:
        sys.stdout.write('ERR\n')
        sys.stdout.flush()
PY
chmod +x "$T/mock-clip-helper.py"

python3 - "$T/repo/tools/hosted/xnu-clip-sync.py" "$T/repo/tools/hosted/xnu-clip-guest.pl" "$T" <<'PY'
import base64, json, os, socket, struct, subprocess, sys, time

host_py, guest_pl, tdir = sys.argv[1], sys.argv[2], sys.argv[3]
cdir = os.path.join(tdir, 'clip-e2e')
os.makedirs(cdir, exist_ok=True)
clip_file = os.path.join(cdir, 'host_clip.txt')
open(clip_file, 'w', encoding='utf-8').write('host-init-你好')

probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
probe.bind(('127.0.0.1', 0))
port = probe.getsockname()[1]
probe.close()

srv = subprocess.Popen(
    [sys.executable, host_py, '--host', '--bind', '127.0.0.1', '--port', str(port),
     '--backend', 'none', '--clip-file', clip_file, '--token', 'tok123',
     '--interval', '0.05', '--idle-interval', '0.1'],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE,
)
env = dict(os.environ)
env['MOCK_CLIP_DIR'] = cdir
env['XNU_CLIP_HELPER'] = os.path.join(tdir, 'mock-clip-helper.py')
gst = subprocess.Popen(
    ['perl', guest_pl, '--connect', '127.0.0.1', '--port', str(port),
     '--token', 'tok123', '--interval', '0.05', '--idle-interval', '0.1'],
    env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
)

out_path = os.path.join(cdir, 'helper_out.txt')
in_path = os.path.join(cdir, 'helper_in.txt')

try:
    deadline = time.monotonic() + 5.0
    while time.monotonic() < deadline:
        if os.path.exists(out_path) and open(out_path, encoding='utf-8').read() == 'T:host-init-你好':
            break
        time.sleep(0.05)
    assert open(out_path, encoding='utf-8').read() == 'T:host-init-你好'

    open(in_path, 'w', encoding='utf-8').write(
        'T ' + base64.b64encode('guest-reply-双向'.encode('utf-8')).decode('ascii')
    )
    deadline = time.monotonic() + 5.0
    while time.monotonic() < deadline:
        if open(clip_file, encoding='utf-8').read() == 'guest-reply-双向':
            break
        time.sleep(0.05)
    assert open(clip_file, encoding='utf-8').read() == 'guest-reply-双向'
finally:
    gst.terminate()
    srv.terminate()
    gst.wait(timeout=3)
    srv.wait(timeout=3)

# Verify clip_bin (image/png) bidirectional flow on xnu-clip-guest.pl
png_bytes = b'\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15c4'
png_b64 = base64.b64encode(png_bytes).decode('ascii')

def send_msg(sock, obj):
    raw = json.dumps(obj, ensure_ascii=False).encode('utf-8')
    sock.sendall(struct.pack('>I', len(raw)) + raw)

def recv_msg(sock):
    hdr = b''
    while len(hdr) < 4:
        c = sock.recv(4 - len(hdr))
        assert c
        hdr += c
    (n,) = struct.unpack('>I', hdr)
    body = b''
    while len(body) < n:
        c = sock.recv(n - len(body))
        assert c
        body += c
    return json.loads(body.decode('utf-8'))

cdir2 = os.path.join(tdir, 'clip-bin-e2e')
os.makedirs(cdir2, exist_ok=True)
env2 = dict(os.environ)
env2['MOCK_CLIP_DIR'] = cdir2
env2['XNU_CLIP_HELPER'] = os.path.join(tdir, 'mock-clip-helper.py')

lsock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
lsock.bind(('127.0.0.1', 0))
lsock.listen(1)
bport = lsock.getsockname()[1]

gst2 = subprocess.Popen(
    ['perl', guest_pl, '--connect', '127.0.0.1', '--port', str(bport),
     '--interval', '0.05', '--idle-interval', '0.1'],
    env=env2, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
)
try:
    lsock.settimeout(5.0)
    conn, _ = lsock.accept()
    conn.settimeout(5.0)
    auth = recv_msg(conn)
    assert auth['type'] == 'auth'
    send_msg(conn, {'type': 'ok'})
    send_msg(conn, {'type': 'clip_bin', 'mime': 'image/png', 'data_b64': png_b64})

    out2 = os.path.join(cdir2, 'helper_out.txt')
    deadline = time.monotonic() + 5.0
    while time.monotonic() < deadline:
        if os.path.exists(out2) and open(out2, encoding='utf-8').read() == f'B:image/png:{png_b64}':
            break
        time.sleep(0.05)
    assert open(out2, encoding='utf-8').read() == f'B:image/png:{png_b64}'

    png_bytes2 = png_bytes + b'\x00\x00\x00\x00IEND\xaeB`\x82'
    png_b64_2 = base64.b64encode(png_bytes2).decode('ascii')
    open(os.path.join(cdir2, 'helper_in.txt'), 'w', encoding='utf-8').write(f'B image/png {png_b64_2}')
    got = recv_msg(conn)
    while got.get('type') == 'ping':
        send_msg(conn, {'type': 'pong'})
        got = recv_msg(conn)
    assert got == {'type': 'clip_bin', 'mime': 'image/png', 'data_b64': png_b64_2}, got
    conn.close()
finally:
    gst2.terminate()
    gst2.wait(timeout=3)
    lsock.close()
PY
check 'xnu-clip-sync.py and xnu-clip-guest.pl sync UTF-8 text and PNG binary bidirectionally' [ $? = 0 ]

finish
