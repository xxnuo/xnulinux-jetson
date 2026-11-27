#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Interactive terminal on XNU's /dev/console.
# - On the Mac host (CONSOLE_MODE=vm, or Darwin/serial-cap.log): reads serial-cap.log and forwards lines via vm.sh.
# - On the Linux host running XNU locally (e.g. Jetson Orin): reads kernel journal ("fki: darwin console:") and appends to CONSOLE_IN.
P=$(cd "$(dirname "$0")/.." && pwd)
[ -f /etc/xnulinux.conf ] && . /etc/xnulinux.conf
MODE=${CONSOLE_MODE:-}
if [ -z "$MODE" ]; then
  if [ "$(uname -s)" = Darwin ] || [ -n "${LOG:-}" ] || [ -f "$P/../serial-cap.log" ]; then
    MODE=vm
  else
    MODE=local
  fi
fi

if [ "$MODE" = vm ]; then
  LOG=${LOG:-$P/../serial-cap.log}
  tail -n 0 -F "$LOG" | sed -un 's/\r//g; s/^\[ *[0-9.]*\] fki: darwin console: //p' &
  TP=$!; trap 'kill $TP 2>/dev/null' EXIT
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
