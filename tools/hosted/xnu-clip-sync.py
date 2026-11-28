#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Bidirectional text clipboard sync daemon between Linux host and hosted macOS.

Host mode (default): listens on 192.168.77.1:5989 over xnu0 and syncs with
wl-paste/wl-copy, xclip, xsel, and/or an optional headless --clip-file.
Guest mode (--guest): runs inside hosted macOS, connects to 192.168.77.1:5989,
and syncs with pbpaste/pbcopy over a persistent TCP stream (<50 ms latency).
"""
import argparse
import hmac
import json
import os
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time

DEFAULT_PORT = 5989
DEFAULT_HOST_IP = '192.168.77.1'
MAX_PAYLOAD = 16 * 1024 * 1024


def detect_linux_backend(preferred):
    if preferred == 'none':
        return None
    if preferred in ('auto', 'wl') and os.environ.get('WAYLAND_DISPLAY'):
        if shutil.which('wl-paste') and shutil.which('wl-copy'):
            return 'wl'
    if preferred in ('auto', 'xclip') and os.environ.get('DISPLAY'):
        if shutil.which('xclip'):
            return 'xclip'
    if preferred in ('auto', 'xsel') and os.environ.get('DISPLAY'):
        if shutil.which('xsel'):
            return 'xsel'
    if preferred in ('wl', 'xclip', 'xsel'):
        sys.exit(f'requested clipboard backend {preferred!r} is unavailable')
    return None


def read_local_clipboard(backend, clip_file, guest_mode):
    if guest_mode:
        env = dict(os.environ)
        env.setdefault('LANG', 'en_US.UTF-8')
        env.setdefault('LC_ALL', 'en_US.UTF-8')
        try:
            r = subprocess.run(['pbpaste'], capture_output=True, timeout=1.5, env=env)
            if r.returncode == 0:
                return r.stdout.decode('utf-8', errors='replace')
        except (OSError, subprocess.SubprocessError):
            return None
        return None

    if backend == 'wl':
        try:
            r = subprocess.run(['wl-paste', '--no-newline'], capture_output=True, timeout=1.5)
            if r.returncode == 0:
                return r.stdout.decode('utf-8', errors='replace')
            return ''
        except (OSError, subprocess.SubprocessError):
            return None
    if backend == 'xclip':
        try:
            r = subprocess.run(['xclip', '-o', '-selection', 'clipboard'], capture_output=True, timeout=1.5)
            if r.returncode == 0:
                return r.stdout.decode('utf-8', errors='replace')
            return ''
        except (OSError, subprocess.SubprocessError):
            return None
    if backend == 'xsel':
        try:
            r = subprocess.run(['xsel', '-ob'], capture_output=True, timeout=1.5)
            if r.returncode == 0:
                return r.stdout.decode('utf-8', errors='replace')
            return ''
        except (OSError, subprocess.SubprocessError):
            return None

    if clip_file:
        try:
            with open(clip_file, 'r', encoding='utf-8', errors='replace') as f:
                return f.read()
        except FileNotFoundError:
            return None
        except OSError:
            return None
    return None


def write_clip_file(clip_file, text):
    if not clip_file:
        return
    parent = os.path.dirname(os.path.abspath(clip_file))
    os.makedirs(parent, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix='.xnu-clip.', dir=parent)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as f:
            f.write(text)
        os.replace(tmp_path, clip_file)
    except OSError:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass


def write_local_clipboard(backend, clip_file, guest_mode, text):
    raw = text.encode('utf-8')
    if guest_mode:
        env = dict(os.environ)
        env.setdefault('LANG', 'en_US.UTF-8')
        env.setdefault('LC_ALL', 'en_US.UTF-8')
        try:
            subprocess.run(['pbcopy'], input=raw, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=1.5, env=env)
        except (OSError, subprocess.SubprocessError):
            pass
        write_clip_file(clip_file, text)
        return

    if backend == 'wl':
        try:
            subprocess.run(['wl-copy'], input=raw, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=1.5)
        except (OSError, subprocess.SubprocessError):
            pass
    elif backend == 'xclip':
        try:
            subprocess.run(['xclip', '-i', '-selection', 'clipboard'], input=raw,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1.5)
        except (OSError, subprocess.SubprocessError):
            pass
    elif backend == 'xsel':
        try:
            subprocess.run(['xsel', '-ib'], input=raw, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=1.5)
        except (OSError, subprocess.SubprocessError):
            pass

    write_clip_file(clip_file, text)


def send_msg(sock, obj):
    payload = json.dumps(obj, ensure_ascii=False).encode('utf-8')
    if len(payload) > MAX_PAYLOAD:
        raise ValueError('clipboard payload exceeds limit')
    sock.sendall(struct.pack('>I', len(payload)) + payload)


def recv_exact(sock, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            return None
        buf.extend(chunk)
    return bytes(buf)


def recv_msg(sock):
    hdr = recv_exact(sock, 4)
    if hdr is None:
        return None
    (length,) = struct.unpack('>I', hdr)
    if length == 0 or length > MAX_PAYLOAD:
        raise ValueError(f'invalid frame length: {length}')
    data = recv_exact(sock, length)
    if data is None:
        return None
    return json.loads(data.decode('utf-8'))


def session_loop(conn, backend, clip_file, guest_mode, token, interval, stop_flag):
    conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

    if guest_mode:
        send_msg(conn, {'type': 'auth', 'token': token})
    else:
        auth = recv_msg(conn)
        if not auth or auth.get('type') != 'auth':
            return
        peer_token = str(auth.get('token', ''))
        if token and not hmac.compare_digest(peer_token, token):
            send_msg(conn, {'type': 'error', 'msg': 'bad token'})
            return
        send_msg(conn, {'type': 'ok'})

    if guest_mode:
        ack = recv_msg(conn)
        if not ack or ack.get('type') != 'ok':
            raise PermissionError('authentication failed')

    last_clip = read_local_clipboard(backend, clip_file, guest_mode)
    last_file_mtime = None
    if clip_file and not guest_mode:
        try:
            last_file_mtime = os.stat(clip_file).st_mtime_ns
        except OSError:
            pass

    if not guest_mode and last_clip:
        send_msg(conn, {'type': 'clip', 'text': last_clip})

    conn.setblocking(False)
    rx_buf = bytearray()

    while not stop_flag():
        rlist, _, _ = select.select([conn], [], [], interval)
        if rlist:
            while True:
                try:
                    chunk = conn.recv(65536)
                except BlockingIOError:
                    break
                if not chunk:
                    return
                rx_buf.extend(chunk)
            while len(rx_buf) >= 4:
                (length,) = struct.unpack_from('>I', rx_buf, 0)
                if length == 0 or length > MAX_PAYLOAD:
                    return
                if len(rx_buf) < 4 + length:
                    break
                raw = bytes(rx_buf[4:4 + length])
                del rx_buf[:4 + length]
                msg = json.loads(raw.decode('utf-8'))
                if msg.get('type') == 'clip':
                    text = msg.get('text', '')
                    if isinstance(text, str) and text != last_clip:
                        last_clip = text
                        write_local_clipboard(backend, clip_file, guest_mode, text)
                        if clip_file and not guest_mode:
                            try:
                                last_file_mtime = os.stat(clip_file).st_mtime_ns
                            except OSError:
                                pass

        cur = None
        if clip_file and not guest_mode:
            try:
                st = os.stat(clip_file)
                if st.st_mtime_ns != last_file_mtime:
                    last_file_mtime = st.st_mtime_ns
                    with open(clip_file, 'r', encoding='utf-8', errors='replace') as f:
                        file_text = f.read()
                    if file_text != last_clip:
                        cur = file_text
                        write_local_clipboard(backend, None, False, cur)
            except OSError:
                pass

        if cur is None:
            cur = read_local_clipboard(backend, clip_file if backend is None else None, guest_mode)

        if cur is not None and cur != last_clip:
            last_clip = cur
            conn.setblocking(True)
            send_msg(conn, {'type': 'clip', 'text': cur})
            conn.setblocking(False)


def run_host(args, backend, stop_flag):
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((args.bind, args.port))
    srv.listen(4)
    srv.settimeout(0.5)
    print(f'xnu-clip-sync host listening on {args.bind}:{args.port} '
          f'(backend={backend or "file-only"})', file=sys.stderr)
    try:
        while not stop_flag():
            try:
                conn, addr = srv.accept()
            except socket.timeout:
                continue
            print(f'xnu-clip-sync: guest connected from {addr[0]}:{addr[1]}', file=sys.stderr)
            try:
                session_loop(conn, backend, args.clip_file, False, args.token, args.interval, stop_flag)
            except (OSError, ValueError, json.JSONDecodeError) as exc:
                print(f'xnu-clip-sync: session ended ({exc})', file=sys.stderr)
            finally:
                conn.close()
    finally:
        srv.close()


def run_guest(args, stop_flag):
    print(f'xnu-clip-sync guest connecting to {args.connect}:{args.port}', file=sys.stderr)
    while not stop_flag():
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock.settimeout(3.0)
        try:
            sock.connect((args.connect, args.port))
            print(f'xnu-clip-sync: connected to {args.connect}:{args.port}', file=sys.stderr)
            session_loop(sock, None, args.clip_file, True, args.token, args.interval, stop_flag)
        except (OSError, ValueError, PermissionError, json.JSONDecodeError) as exc:
            if not stop_flag():
                time.sleep(1.0)
                _ = exc
        finally:
            sock.close()


def main():
    ap = argparse.ArgumentParser(description='Bidirectional clipboard sync between Linux host and hosted macOS')
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument('--host', action='store_true', help='Run on Linux host (default)')
    mode.add_argument('--guest', action='store_true', help='Run inside hosted macOS using pbpaste/pbcopy')
    ap.add_argument('--bind', default=DEFAULT_HOST_IP, help=f'Host bind address (default: {DEFAULT_HOST_IP})')
    ap.add_argument('--connect', default=DEFAULT_HOST_IP, help=f'Host address for --guest (default: {DEFAULT_HOST_IP})')
    ap.add_argument('--port', type=int, default=DEFAULT_PORT, help=f'TCP port (default: {DEFAULT_PORT})')
    ap.add_argument('--token', default=os.environ.get('XNU_CLIP_TOKEN', ''),
                    help='Shared secret token (default: $XNU_CLIP_TOKEN or empty)')
    ap.add_argument('--backend', choices=('auto', 'wl', 'xclip', 'xsel', 'none'), default='auto',
                    help='Linux clipboard backend (default: auto)')
    ap.add_argument('--clip-file', default=os.environ.get('XNU_CLIP_FILE', ''),
                    help='Optional file path for headless clipboard sync')
    ap.add_argument('--interval', type=float, default=0.04,
                    help='Clipboard poll interval in seconds (default: 0.04)')
    args = ap.parse_args()

    stop = False

    def on_sig(_sig, _frame):
        nonlocal stop
        stop = True

    signal.signal(signal.SIGINT, on_sig)
    signal.signal(signal.SIGTERM, on_sig)

    if args.guest:
        run_guest(args, lambda: stop)
    else:
        backend = detect_linux_backend(args.backend)
        if backend is None and not args.clip_file:
            sys.exit('no Linux clipboard tool found (install wl-clipboard/xclip/xsel or pass --clip-file)')
        run_host(args, backend, lambda: stop)


if __name__ == '__main__':
    main()
