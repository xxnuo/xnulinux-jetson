#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Interactive terminal on XNU's /dev/console.
# - On the Mac host (CONSOLE_MODE=vm, or Darwin): follows the VM's kernel journal via vm.sh and forwards lines to console-in.
# - On the Linux host running XNU locally (e.g. Jetson Orin/Thor): reads kernel journal ("fki: darwin console:") and appends to CONSOLE_IN.
P=$(cd "$(dirname "$0")/.." && pwd)
[ -f /etc/xnulinux.conf ] && . /etc/xnulinux.conf
MODE=${CONSOLE_MODE:-}
if [ -z "$MODE" ]; then
  if [ "$(uname -s)" = Darwin ] || { [ ! -d /sys/module/xnu ] && [ -f "$P/../vm.ip" ]; }; then
    MODE=vm
  else
    MODE=local
  fi
fi

if [ "$MODE" = vm ]; then
  # (the reader's ssh gets no input of its own: the first command of a background pipeline has the script's, the lines typed)
  bash "$P/scripts/vm.sh" 'sudo journalctl -k -f -n 0 -q -o cat' < /dev/null | sed -un 's/\r//g; s/^.*fki: darwin console: //p' &
  trap 'pkill -P $$' EXIT	# the reader: its ssh as well as its sed ($! is only the sed)
  while IFS= read -r line; do
    printf '%s\n' "$line" | bash "$P/scripts/vm.sh" 'cat >> /var/tmp/console-in'
  done
else
  CONSOLE_IN=${CONSOLE_IN:-/var/tmp/console-in}
  if journalctl -k -n 0 --no-pager >/dev/null 2>&1; then
    JCMD=(journalctl -k -f -n 0 -q -o short-monotonic --no-pager)
  else
    JCMD=(sudo journalctl -k -f -n 0 -q -o short-monotonic --no-pager)
  fi
  if command -v stdbuf >/dev/null 2>&1; then
    stdbuf -oL "${JCMD[@]}" | sed -un 's/\r//g; s/^.*fki: darwin console: //p' &
  else
    "${JCMD[@]}" | sed -un 's/\r//g; s/^.*fki: darwin console: //p' &
  fi
  TP=$!; trap 'kill $TP 2>/dev/null' EXIT
  while IFS= read -r line; do
    printf '%s\n' "$line" >> "$CONSOLE_IN"
  done
fi
