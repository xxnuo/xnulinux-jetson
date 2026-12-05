#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# In the VM, after fki.ko is loaded: the host side of the hosted macOS's en0. fki.ko's netdev xnu0 carries en0's
# frames; Linux routes and NATs 192.168.77.0/24 out of its own uplink, and dnsmasq (when installed) answers DHCP and
# DNS on xnu0. The hosted system: en0 192.168.77.2/24, router and DNS 192.168.77.1.
set -u
DNSMASQ_PID_FILE=${DNSMASQ_PID_FILE:-/run/dnsmasq-xnu0.pid}
XNU_IPTABLES_CHAINS=${XNU_IPTABLES_CHAINS:-0}

cleanup_iptables_chains() {
  sudo iptables -t nat -D POSTROUTING -j XNULINUX_NAT 2>/dev/null || true
  sudo iptables -t nat -F XNULINUX_NAT 2>/dev/null || true
  sudo iptables -t nat -X XNULINUX_NAT 2>/dev/null || true
  sudo iptables -t nat -D PREROUTING -j XNULINUX_PREROUTING 2>/dev/null || true
  sudo iptables -t nat -F XNULINUX_PREROUTING 2>/dev/null || true
  sudo iptables -t nat -X XNULINUX_PREROUTING 2>/dev/null || true
  sudo iptables -D FORWARD -j XNULINUX_FWD 2>/dev/null || true
  sudo iptables -F XNULINUX_FWD 2>/dev/null || true
  sudo iptables -X XNULINUX_FWD 2>/dev/null || true
  sudo iptables -t mangle -D FORWARD -j XNULINUX_MANGLE 2>/dev/null || true
  sudo iptables -t mangle -F XNULINUX_MANGLE 2>/dev/null || true
  sudo iptables -t mangle -X XNULINUX_MANGLE 2>/dev/null || true
}

if [ "${1:-}" = down ]; then
  if [ -r "$DNSMASQ_PID_FILE" ]; then
    dpid=$(cat "$DNSMASQ_PID_FILE" 2>/dev/null || true)
    [ -n "$dpid" ] && sudo kill "$dpid" 2>/dev/null || true
    sudo rm -f "$DNSMASQ_PID_FILE" 2>/dev/null || rm -f "$DNSMASQ_PID_FILE" 2>/dev/null || true
  fi
  sudo pkill -f 'dnsmasq.*xnu0' 2>/dev/null || true
  cleanup_iptables_chains
  if ip link show xnu0 >/dev/null 2>&1; then
    sudo ip addr del 192.168.77.1/24 dev xnu0 2>/dev/null || true
  fi
  echo "vm-net-up: down"
  exit 0
fi

ip link show xnu0 >/dev/null 2>&1 || { echo "vm-net-up: no xnu0 (fki.ko without the link)"; exit 0; }
# Keep NetworkManager from running DHCP on xnu0 and flushing 192.168.77.1/24 after timeout
if command -v nmcli >/dev/null 2>&1; then
  sudo nmcli dev set xnu0 managed no >/dev/null 2>&1 || true
fi
sudo ip addr replace 192.168.77.1/24 dev xnu0
sudo ip link set xnu0 up
if [ -n "${XNU_MTU:-}" ]; then
  sudo ip link set xnu0 mtu "$XNU_MTU"
fi
sudo sysctl -q -w net.ipv4.ip_forward=1
# the default route's interface: the word after "dev", wherever it is ("default dev wg0 scope link" has no gateway before
# it, and a multipath route names its interfaces on the next-hop lines)
up=$(ip route show default | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')
if [ "$XNU_IPTABLES_CHAINS" = 1 ]; then
  sudo iptables -t nat -N XNULINUX_NAT 2>/dev/null || true
  sudo iptables -t nat -F XNULINUX_NAT
  sudo iptables -t nat -C POSTROUTING -j XNULINUX_NAT 2>/dev/null ||
    sudo iptables -t nat -A POSTROUTING -j XNULINUX_NAT
  sudo iptables -t nat -N XNULINUX_PREROUTING 2>/dev/null || true
  sudo iptables -t nat -F XNULINUX_PREROUTING
  sudo iptables -t nat -C PREROUTING -j XNULINUX_PREROUTING 2>/dev/null ||
    sudo iptables -t nat -A PREROUTING -j XNULINUX_PREROUTING
  sudo iptables -N XNULINUX_FWD 2>/dev/null || true
  sudo iptables -F XNULINUX_FWD
  sudo iptables -C FORWARD -j XNULINUX_FWD 2>/dev/null ||
    sudo iptables -I FORWARD -j XNULINUX_FWD
  sudo iptables -t mangle -N XNULINUX_MANGLE 2>/dev/null || true
  sudo iptables -t mangle -F XNULINUX_MANGLE
  sudo iptables -t mangle -C FORWARD -j XNULINUX_MANGLE 2>/dev/null ||
    sudo iptables -t mangle -A FORWARD -j XNULINUX_MANGLE
  NAT_CHAIN=XNULINUX_NAT
  PRE_CHAIN=XNULINUX_PREROUTING
  FWD_CHAIN=XNULINUX_FWD
  MANGLE_CHAIN=XNULINUX_MANGLE
else
  NAT_CHAIN=POSTROUTING
  PRE_CHAIN=PREROUTING
  FWD_CHAIN=FORWARD
  MANGLE_CHAIN=FORWARD
fi
if [ -n "$up" ]; then
  sudo iptables -t nat -C "$NAT_CHAIN" -s 192.168.77.0/24 -o "$up" -j MASQUERADE 2>/dev/null ||
    sudo iptables -t nat -A "$NAT_CHAIN" -s 192.168.77.0/24 -o "$up" -j MASQUERADE
fi
sudo iptables -C "$FWD_CHAIN" -i xnu0 -j ACCEPT 2>/dev/null || sudo iptables -I "$FWD_CHAIN" -i xnu0 -j ACCEPT
sudo iptables -C "$FWD_CHAIN" -o xnu0 -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null ||
  sudo iptables -I "$FWD_CHAIN" -o xnu0 -m state --state RELATED,ESTABLISHED -j ACCEPT
# The way out can have a smaller MTU than en0's 1500 (Google Cloud: 1460). Without this the hosted system announces an MSS
# of 1460, the far end's full-size segments do not fit, and a TLS handshake with a large reply (github.com, npm) never ends.
# Some kernels (e.g. stock Jetson Tegra without CONFIG_NETFILTER_XT_TARGET_TCPMSS) lack xt_TCPMSS: skip quietly there.
if ! sudo iptables -t mangle -C "$MANGLE_CHAIN" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; then
  sudo iptables -t mangle -A "$MANGLE_CHAIN" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
fi
# An uplink with hardware GRO (gVNIC on Google Cloud) hands Linux packets it has marked for segmentation. xnu0 takes one
# frame at a time, so Linux segments them again on the way to it, and for some of them __skb_gso_segment returns -EINVAL:
# validate_xmit_skb drops the packet (xnu0's tx_dropped) and every retransmission of it, and a download into the hosted
# system stalls after its first packets. With hardware GRO off on the uplink they arrive as they were sent.
if [ -n "$up" ] && command -v ethtool >/dev/null && ethtool -k "$up" 2>/dev/null | grep -q '^rx-gro-hw: on'; then
  sudo ethtool -K "$up" rx-gro-hw off && echo "vm-net-up: hardware GRO off on $up (its packets cannot be forwarded to xnu0)"
fi
GUEST_IP=${GUEST_IP:-192.168.77.2}
IDENTITY_FILE=${IDENTITY_FILE:-/var/tmp/xnu-identity.conf}
XNU_MAC=${XNU_MAC:-}
if [ -z "$XNU_MAC" ] && [ -r "$IDENTITY_FILE" ]; then
  XNU_MAC=$(sed -n "s/^XNU_MAC=[\"']*\([0-9a-fA-F:]*\)[\"']*$/\1/p" "$IDENTITY_FILE" | head -n1)
fi
if [ -n "$XNU_MAC" ] && ! [[ "$XNU_MAC" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]]; then
  XNU_MAC=""
fi
# Optional host-to-guest SSH and dev port forwarding (e.g. XNU_SSH_PORT=2222, XNU_PORT_FORWARDS="2222:22,3000:3000")
FWD_SPECS=()
if [[ "${XNU_SSH_PORT:-}" =~ ^[0-9]+$ ]] && [ "$XNU_SSH_PORT" -ge 1 ] && [ "$XNU_SSH_PORT" -le 65535 ]; then
  FWD_SPECS+=("${XNU_SSH_PORT}:22/tcp")
fi
if [ -n "${XNU_PORT_FORWARDS:-}" ]; then
  for spec in ${XNU_PORT_FORWARDS//,/ }; do
    [ -n "$spec" ] && FWD_SPECS+=("$spec")
  done
fi
FWD_APPLIED=()
for spec in "${FWD_SPECS[@]}"; do
  proto="tcp"
  ports="$spec"
  case "$spec" in
    */tcp) proto="tcp"; ports="${spec%/tcp}" ;;
    */udp) proto="udp"; ports="${spec%/udp}" ;;
  esac
  hport="${ports%%:*}"
  gport="${ports#*:}"
  if [[ "$hport" =~ ^[0-9]+$ ]] && [[ "$gport" =~ ^[0-9]+$ ]] &&
     [ "$hport" -ge 1 ] && [ "$hport" -le 65535 ] && [ "$gport" -ge 1 ] && [ "$gport" -le 65535 ]; then
    sudo iptables -t nat -C "$PRE_CHAIN" ! -i xnu0 -p "$proto" --dport "$hport" -j DNAT --to-destination "${GUEST_IP}:${gport}" 2>/dev/null ||
      sudo iptables -t nat -A "$PRE_CHAIN" ! -i xnu0 -p "$proto" --dport "$hport" -j DNAT --to-destination "${GUEST_IP}:${gport}"
    sudo iptables -C "$FWD_CHAIN" -o xnu0 -d "$GUEST_IP" -p "$proto" --dport "$gport" -j ACCEPT 2>/dev/null ||
      sudo iptables -I "$FWD_CHAIN" -o xnu0 -d "$GUEST_IP" -p "$proto" --dport "$gport" -j ACCEPT
    FWD_APPLIED+=("${hport}->${gport}/${proto}")
  fi
done
command -v dnsmasq >/dev/null || sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q dnsmasq-base >/dev/null 2>&1
D=no
if command -v dnsmasq >/dev/null; then
  # pkill does not wait for the one it ended, which holds 192.168.77.1's ports a moment longer. A dnsmasq started in that
  # moment fails ("Address already in use") and then there is none: every second start of the hosted system had no DHCP
  # and no DNS. Waited for by process id, taken before the kill: a process that is ending has no command line to be
  # found by any more while it still has its sockets.
  OLD=$(pgrep -f 'dnsmasq.*xnu0' || true)
  sudo pkill -f 'dnsmasq.*xnu0' 2>/dev/null
  for _ in $(seq 1 50); do
    left=; for p in $OLD; do ! sudo kill -0 "$p" 2>/dev/null || left=1; done
    [ -n "$left" ] || break; sleep 0.1
  done
  DNSMASQ_ARGS=(
    --interface=xnu0 --bind-interfaces --except-interface=lo
    --dhcp-option=3,192.168.77.1 --dhcp-option=6,192.168.77.1
    --pid-file="$DNSMASQ_PID_FILE"
  )
  if [ -n "$XNU_MAC" ]; then
    # Pin hosted macOS MAC to deterministic GUEST_IP and reserve .2-.9 outside dynamic range.
    DNSMASQ_ARGS+=(
      --dhcp-range=192.168.77.10,192.168.77.50,12h
      --dhcp-host="${XNU_MAC},${GUEST_IP},macos,12h"
      --host-record="macos.xnu.local,${GUEST_IP}"
    )
  else
    DNSMASQ_ARGS+=(--dhcp-range=192.168.77.2,192.168.77.50,12h)
  fi
  if sudo dnsmasq "${DNSMASQ_ARGS[@]}"
  then D=yes; else D="DID NOT START (the hosted system gets no address and no DNS)"; fi
fi
[ -n "$up" ] && N="via $up" || N="none (this host has no default route)"
echo "vm-net-up: xnu0 192.168.77.1/24 up, NAT $N, dnsmasq: $D"
if [ -n "$XNU_MAC" ]; then
  echo "vm-net-up: static lease $XNU_MAC -> $GUEST_IP (macos.xnu.local)"
fi
if [ "${#FWD_APPLIED[@]}" -gt 0 ]; then
  echo "vm-net-up: port-forward -> $GUEST_IP (${FWD_APPLIED[*]})"
fi
