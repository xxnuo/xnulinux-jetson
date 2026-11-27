#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Receive UDP PCM audio from XnuAudio.driver and play via PipeWire (pw-play) or ALSA (aplay)."""
import argparse
import shutil
import signal
import socket
import subprocess
import sys


def open_player(choice, rate, channels):
    candidates = []
    if choice in ('auto', 'pw-play') and shutil.which('pw-play'):
        candidates.append([
            'pw-play', f'--rate={rate}', f'--channels={channels}', '--format=s16', '-'
        ])
    if choice in ('auto', 'aplay') and shutil.which('aplay'):
        candidates.append([
            'aplay', '-q', '-t', 'raw', '-r', str(rate), '-c', str(channels), '-f', 'S16_LE', '-'
        ])
    if not candidates:
        sys.exit('neither pw-play nor aplay found in PATH')

    for cmd in candidates:
        proc = subprocess.Popen(cmd, stdin=subprocess.PIPE)
        if proc.poll() is None:
            print(f'audio output: {" ".join(cmd)}', file=sys.stderr)
            return proc, cmd
    sys.exit('failed to start audio player')


def main():
    ap = argparse.ArgumentParser(description='Receive UDP s16le PCM from hosted macOS XnuAudio.driver')
    ap.add_argument('--bind', default='0.0.0.0', help='Local IP to bind (default: 0.0.0.0)')
    ap.add_argument('--port', type=int, default=47130, help='UDP port to listen on (default: 47130)')
    ap.add_argument('--rate', type=int, default=48000, help='Sample rate in Hz (default: 48000)')
    ap.add_argument('--channels', type=int, default=2, help='Channel count (default: 2)')
    ap.add_argument('--player', choices=('auto', 'pw-play', 'aplay'), default='auto',
                    help='Audio playback backend (default: auto)')
    args = ap.parse_args()

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((args.bind, args.port))
    sock.settimeout(0.5)
    print(f'listening on udp://{args.bind}:{args.port} ({args.rate} Hz, {args.channels}ch s16le)', file=sys.stderr)

    proc, cmd = open_player(args.player, args.rate, args.channels)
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
                if proc.poll() is not None and args.player == 'auto' and cmd[0] == 'pw-play' and shutil.which('aplay'):
                    proc, cmd = open_player('aplay', args.rate, args.channels)
                continue
            if not data:
                continue
            try:
                proc.stdin.write(data)
                proc.stdin.flush()
            except (BrokenPipeError, OSError):
                if args.player == 'auto' and cmd[0] == 'pw-play' and shutil.which('aplay'):
                    proc, cmd = open_player('aplay', args.rate, args.channels)
                else:
                    proc, cmd = open_player(args.player, args.rate, args.channels)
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
