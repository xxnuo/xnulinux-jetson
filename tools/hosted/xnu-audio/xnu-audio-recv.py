#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Receive UDP PCM audio from XnuAudio.driver and play via PipeWire (pw-play) or ALSA (aplay)."""
import argparse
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


def start_candidate(cmd):
    proc = subprocess.Popen(cmd, stdin=subprocess.PIPE)
    time.sleep(0.02)
    if proc.poll() is None:
        print(f'audio output: {" ".join(cmd)}', file=sys.stderr)
        return proc
    return None


def open_player(candidates, start_idx=0):
    if not candidates:
        sys.exit('neither pw-play nor aplay found in PATH')
    for idx in range(start_idx, len(candidates)):
        proc = start_candidate(candidates[idx])
        if proc is not None:
            return proc, idx
    for idx in range(0, start_idx):
        proc = start_candidate(candidates[idx])
        if proc is not None:
            return proc, idx
    sys.exit('failed to start audio player')


def main():
    ap = argparse.ArgumentParser(description='Receive UDP s16le PCM from hosted macOS XnuAudio.driver')
    ap.add_argument('--bind', default='0.0.0.0', help='Local IP to bind (default: 0.0.0.0)')
    ap.add_argument('--port', type=int, default=47130, help='UDP port to listen on (default: 47130)')
    ap.add_argument('--rate', type=int, default=48000, help='Sample rate in Hz (default: 48000)')
    ap.add_argument('--channels', type=int, default=2, help='Channel count (default: 2)')
    ap.add_argument('--latency', type=int, default=15, help='Target output latency in ms (default: 15)')
    ap.add_argument('--rcvbuf', type=int, default=262144, help='UDP SO_RCVBUF size in bytes (default: 262144)')
    ap.add_argument('--player', choices=('auto', 'pw-play', 'aplay'), default='auto',
                    help='Audio playback backend (default: auto)')
    args = ap.parse_args()

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, args.rcvbuf)
    except OSError as exc:
        print(f'warning: SO_RCVBUF({args.rcvbuf}) failed: {exc}', file=sys.stderr)
    sock.bind((args.bind, args.port))
    sock.settimeout(0.5)
    print(f'listening on udp://{args.bind}:{args.port} ({args.rate} Hz, {args.channels}ch s16le)', file=sys.stderr)

    candidates = build_candidates(args.player, args.rate, args.channels, args.latency)
    proc, cand_idx = open_player(candidates, 0)
    stop = False

    def handle_sig(_sig, _frame):
        nonlocal stop
        stop = True

    signal.signal(signal.SIGINT, handle_sig)
    signal.signal(signal.SIGTERM, handle_sig)

    try:
        while not stop:
            try:
                data = sock.recv(65536)
            except socket.timeout:
                if proc.poll() is not None:
                    next_idx = (cand_idx + 1) % len(candidates)
                    proc, cand_idx = open_player(candidates, next_idx)
                continue
            if not data:
                continue
            try:
                proc.stdin.write(data)
                proc.stdin.flush()
            except (BrokenPipeError, OSError):
                next_idx = (cand_idx + 1) % len(candidates)
                proc, cand_idx = open_player(candidates, next_idx)
                try:
                    proc.stdin.write(data)
                    proc.stdin.flush()
                except OSError:
                    pass
    finally:
        sock.close()
        if proc.stdin:
            try:
                proc.stdin.close()
            except OSError:
                pass
        proc.terminate()
        try:
            proc.wait(timeout=2)
        except subprocess.TimeoutExpired:
            proc.kill()


if __name__ == '__main__':
    main()
