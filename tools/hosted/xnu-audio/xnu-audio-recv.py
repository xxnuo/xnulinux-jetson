#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Receive UDP PCM audio from XnuAudio.driver and play via PipeWire (pw-play) or ALSA (aplay)."""
import argparse
import os
import select
import shutil
import signal
import socket
import subprocess
import sys
import time


def probe_help(exe):
    try:
        r = subprocess.run([exe, '--help'], capture_output=True, text=True, timeout=2)
        return (r.stdout or '') + '\n' + (r.stderr or '')
    except (OSError, subprocess.SubprocessError):
        return ''


def build_candidates(choice, rate, channels, latency_ms):
    candidates = []
    if choice in ('auto', 'pw-play') and shutil.which('pw-play'):
        help_txt = probe_help('pw-play')
        base = ['pw-play', f'--rate={rate}', f'--channels={channels}', '--format=s16']
        if '--latency' in help_txt:
            candidates.append(base + [f'--latency={latency_ms}ms', '-'])
        candidates.append(base + ['-'])
    if choice in ('auto', 'aplay') and shutil.which('aplay'):
        help_txt = probe_help('aplay')
        base = ['aplay', '-q', '-t', 'raw', '-r', str(rate), '-c', str(channels), '-f', 'S16_LE']
        if '--buffer-time' in help_txt and '--period-time' in help_txt:
            buf_us = max(4000, latency_ms * 1000)
            per_us = max(2000, buf_us // 3)
            candidates.append(base + [f'--buffer-time={buf_us}', f'--period-time={per_us}', '-'])
        candidates.append(base + ['-'])
    return candidates


def close_player(proc):
    if proc is None:
        return
    if proc.stdin:
        try:
            proc.stdin.close()
        except OSError:
            pass
    if proc.poll() is None:
        try:
            proc.terminate()
            proc.wait(timeout=1.5)
        except (OSError, subprocess.TimeoutExpired):
            try:
                proc.kill()
                proc.wait(timeout=1.0)
            except (OSError, subprocess.TimeoutExpired):
                pass
    else:
        try:
            proc.wait(timeout=0.5)
        except (OSError, subprocess.TimeoutExpired):
            pass


def start_candidate(cmd):
    try:
        proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, bufsize=0)
    except OSError:
        return None
    time.sleep(0.03)
    if proc.poll() is None:
        print(f'audio output: {" ".join(cmd)}', file=sys.stderr, flush=True)
        return proc
    close_player(proc)
    return None


def try_open_player(candidates, start_idx=0):
    """Attempt to start an audio playback candidate without exiting on transient failure."""
    if not candidates:
        return None, 0
    order = list(range(start_idx, len(candidates))) + list(range(0, start_idx))
    for idx in order:
        proc = start_candidate(candidates[idx])
        if proc is not None:
            return proc, idx
    return None, 0


def write_bounded(proc, data, timeout_s=0.05):
    """Write PCM bytes to player stdin with bounded wait so a wedged sink cannot stall UDP drain."""
    if proc is None or proc.stdin is None or proc.poll() is not None:
        return False
    fd = proc.stdin.fileno()
    view = memoryview(data)
    written = 0
    deadline = time.monotonic() + timeout_s
    while written < len(view):
        rem = deadline - time.monotonic()
        if rem <= 0:
            return False
        try:
            _, wlist, _ = select.select([], [fd], [], rem)
        except (OSError, ValueError):
            return False
        if not wlist:
            return False
        try:
            n = os.write(fd, view[written:])
        except BlockingIOError:
            continue
        except (BrokenPipeError, OSError):
            return False
        if n <= 0:
            return False
        written += n
    return True


def drain_stale_udp(sock, max_packets=64):
    """Drop queued stale UDP packets after a player restart or stall to keep latency bounded."""
    sock.setblocking(False)
    dropped = 0
    try:
        while dropped < max_packets:
            try:
                sock.recv(65536)
                dropped += 1
            except BlockingIOError:
                break
            except OSError:
                break
    finally:
        sock.settimeout(0.05)
    return dropped


def main():
    ap = argparse.ArgumentParser(description='Receive UDP s16le PCM from hosted macOS XnuAudio.driver')
    ap.add_argument('--bind', default='0.0.0.0', help='Local IP to bind (default: 0.0.0.0)')
    ap.add_argument('--port', type=int, default=47130, help='UDP port to listen on (default: 47130)')
    ap.add_argument('--rate', type=int, default=48000, help='Sample rate in Hz (default: 48000)')
    ap.add_argument('--channels', type=int, default=2, help='Channel count (default: 2)')
    ap.add_argument('--latency', type=int, default=30, help='Target output latency in ms (default: 30)')
    ap.add_argument('--rcvbuf', type=int, default=262144, help='UDP SO_RCVBUF size in bytes (default: 262144)')
    ap.add_argument('--player', choices=('auto', 'pw-play', 'aplay'), default='auto',
                    help='Audio playback backend (default: auto)')
    args = ap.parse_args()

    frame_bytes = max(1, args.channels * 2)  # s16le
    silence_tail_bytes = int(args.rate * 0.02) * frame_bytes  # 20 ms zero tail on stream pause
    silence_tail = b'\x00' * silence_tail_bytes

    candidates = build_candidates(args.player, args.rate, args.channels, args.latency)
    if not candidates:
        sys.exit('neither pw-play nor aplay found in PATH')

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, args.rcvbuf)
    except OSError as exc:
        print(f'warning: SO_RCVBUF({args.rcvbuf}) failed: {exc}', file=sys.stderr)
    sock.bind((args.bind, args.port))
    sock.settimeout(0.05)
    print(f'listening on udp://{args.bind}:{args.port} ({args.rate} Hz, {args.channels}ch s16le, latency={args.latency}ms)',
          file=sys.stderr, flush=True)

    proc, cand_idx = try_open_player(candidates, 0)
    backoff_s = 0.25
    next_retry = 0.0 if proc is not None else time.monotonic() + backoff_s
    consecutive_stalls = 0
    stream_active = False
    last_pkt_ts = 0.0
    stop = False

    def handle_sig(_sig, _frame):
        nonlocal stop
        stop = True

    signal.signal(signal.SIGINT, handle_sig)
    signal.signal(signal.SIGTERM, handle_sig)

    try:
        while not stop:
            now = time.monotonic()

            if proc is not None and proc.poll() is not None:
                close_player(proc)
                proc = None
                stream_active = False
                next_retry = now + backoff_s
                print('audio output exited; scheduling reconnect', file=sys.stderr, flush=True)

            if proc is None and now >= next_retry:
                # Always prefer primary candidate (index 0, e.g. pw-play) on reconnect so PipeWire restarts recover cleanly.
                proc, cand_idx = try_open_player(candidates, 0)
                if proc is not None:
                    backoff_s = 0.25
                    consecutive_stalls = 0
                    drain_stale_udp(sock)
                else:
                    next_retry = now + backoff_s
                    backoff_s = min(2.0, backoff_s * 2.0)

            try:
                data = sock.recv(65536)
            except socket.timeout:
                if stream_active and proc is not None and (time.monotonic() - last_pkt_ts) >= 0.04:
                    # Feed a short zero-PCM tail so PipeWire fades cleanly instead of popping on underrun.
                    write_bounded(proc, silence_tail, timeout_s=0.03)
                    stream_active = False
                continue
            except OSError:
                if stop:
                    break
                continue

            if not data:
                continue

            # Guard frame alignment so a truncated datagram never swaps stereo channels.
            usable = len(data) - (len(data) % frame_bytes)
            if usable <= 0:
                continue
            if usable != len(data):
                data = data[:usable]

            if proc is None:
                # Drain incoming packets while player is reconnecting so stale audio never builds up.
                continue

            if write_bounded(proc, data, timeout_s=0.05):
                consecutive_stalls = 0
                stream_active = True
                last_pkt_ts = time.monotonic()
            else:
                consecutive_stalls += 1
                if proc.poll() is not None or consecutive_stalls >= 10:
                    close_player(proc)
                    proc = None
                    stream_active = False
                    consecutive_stalls = 0
                    # Try fallback candidate immediately if primary stalled/died, else reconnect with backoff.
                    fallback_idx = (cand_idx + 1) % len(candidates)
                    proc, cand_idx = try_open_player(candidates, fallback_idx)
                    if proc is not None:
                        drain_stale_udp(sock)
                        write_bounded(proc, data, timeout_s=0.05)
                    else:
                        next_retry = time.monotonic() + backoff_s
                        backoff_s = min(2.0, backoff_s * 2.0)
    finally:
        sock.close()
        close_player(proc)


if __name__ == '__main__':
    main()
