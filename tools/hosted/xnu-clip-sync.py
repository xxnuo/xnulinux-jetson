#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Bidirectional text clipboard sync daemon between Linux host and hosted macOS.

Host mode (default): listens on 192.168.77.1:5989 over xnu0 and syncs with
wl-paste/wl-copy, xclip, xsel, and/or an optional headless --clip-file.
Guest mode (--guest): runs inside hosted macOS, connects to 192.168.77.1:5989,
and syncs with pbpaste/pbcopy over a persistent TCP stream with adaptive polling
and automatic reconnection across guest restarts.
"""
import argparse
import hashlib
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
PING_INTERVAL_S = 10.0
PEER_TIMEOUT_S = 30.0
SOCKET_IO_TIMEOUT_S = 5.0


def configure_tcp_socket(sock):
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
        if hasattr(socket, 'TCP_KEEPIDLE'):
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPIDLE, 10)
        if hasattr(socket, 'TCP_KEEPINTVL'):
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPINTVL, 5)
        if hasattr(socket, 'TCP_KEEPCNT'):
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPCNT, 3)
    except OSError:
        pass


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


def read_local_clipboard(backend, clip_file, guest_mode, max_bytes=MAX_PAYLOAD):
    """Read UTF-8 text from local clipboard.

    Returns:
      - str when text clipboard content is available and within max_bytes
      - ('oversized', digest) sentinel tuple when content exceeds max_bytes
      - None when unavailable or clipboard holds non-text data (e.g. image)
    """
    raw = None
    if guest_mode:
        env = dict(os.environ)
        env.setdefault('LANG', 'en_US.UTF-8')
        env.setdefault('LC_ALL', 'en_US.UTF-8')
        try:
            r = subprocess.run(['pbpaste'], capture_output=True, timeout=1.5, env=env)
            if r.returncode == 0:
                raw = r.stdout
        except (OSError, subprocess.SubprocessError):
            return None
    elif backend == 'wl':
        try:
            r = subprocess.run(
                ['wl-paste', '--no-newline', '--type', 'text/plain;charset=utf-8'],
                capture_output=True, timeout=1.5,
            )
            if r.returncode == 0:
                raw = r.stdout
            else:
                # Non-text clipboard (e.g. image/png) or empty: never wipe remote clipboard.
                return None
        except (OSError, subprocess.SubprocessError):
            return None
    elif backend == 'xclip':
        try:
            r = subprocess.run(
                ['xclip', '-o', '-selection', 'clipboard', '-target', 'UTF8_STRING'],
                capture_output=True, timeout=1.5,
            )
            if r.returncode != 0:
                r = subprocess.run(
                    ['xclip', '-o', '-selection', 'clipboard'],
                    capture_output=True, timeout=1.5,
                )
            if r.returncode == 0:
                raw = r.stdout
            else:
                return None
        except (OSError, subprocess.SubprocessError):
            return None
    elif backend == 'xsel':
        try:
            r = subprocess.run(['xsel', '-ob'], capture_output=True, timeout=1.5)
            if r.returncode == 0:
                raw = r.stdout
            else:
                return None
        except (OSError, subprocess.SubprocessError):
            return None
    elif clip_file:
        try:
            st = os.stat(clip_file)
            if st.st_size > max_bytes:
                return ('oversized', f'file:{st.st_mtime_ns}:{st.st_size}')
            with open(clip_file, 'rb') as f:
                raw = f.read(max_bytes + 1)
        except OSError:
            return None

    if raw is None:
        return None
    if len(raw) > max_bytes:
        digest = hashlib.sha256(raw[:65536]).hexdigest()[:16]
        return ('oversized', f'{len(raw)}:{digest}')
    # Reject obvious binary blobs accidentally exposed as text (e.g. NUL-heavy data).
    if b'\x00' in raw:
        return None
    return raw.decode('utf-8', errors='replace')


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
            if not raw:
                subprocess.run(['wl-copy', '--clear'], stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL, timeout=1.5)
            else:
                subprocess.run(['wl-copy', '--type', 'text/plain;charset=utf-8'], input=raw,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1.5)
        except (OSError, subprocess.SubprocessError):
            pass
    elif backend == 'xclip':
        try:
            subprocess.run(['xclip', '-i', '-selection', 'clipboard', '-target', 'UTF8_STRING'],
                           input=raw, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1.5)
        except (OSError, subprocess.SubprocessError):
            pass
    elif backend == 'xsel':
        try:
            subprocess.run(['xsel', '-ib'], input=raw, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=1.5)
        except (OSError, subprocess.SubprocessError):
            pass

    write_clip_file(clip_file, text)


def send_msg(sock, obj, max_payload=MAX_PAYLOAD):
    payload = json.dumps(obj, ensure_ascii=False).encode('utf-8')
    if len(payload) > max_payload:
        raise ValueError('clipboard payload exceeds limit')
    prev_timeout = sock.gettimeout()
    try:
        sock.settimeout(SOCKET_IO_TIMEOUT_S)
        sock.sendall(struct.pack('>I', len(payload)) + payload)
    finally:
        sock.settimeout(prev_timeout)


def recv_exact(sock, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            return None
        buf.extend(chunk)
    return bytes(buf)


def recv_msg(sock, max_payload=MAX_PAYLOAD):
    hdr = recv_exact(sock, 4)
    if hdr is None:
        return None
    (length,) = struct.unpack('>I', hdr)
    if length == 0 or length > max_payload:
        raise ValueError(f'invalid frame length: {length}')
    data = recv_exact(sock, length)
    if data is None:
        return None
    return json.loads(data.decode('utf-8'))


def session_loop(conn, backend, clip_file, guest_mode, token, interval, idle_interval,
                 max_bytes, stop_flag, listener_sock=None):
    """Run one authenticated clipboard sync session.

    If listener_sock is provided (host mode), incoming connections on listener_sock
    preempt a stale/half-open guest session immediately (e.g. after macOS restart).
    Returns a newly accepted (conn, addr) tuple if preempted, else None.
    """
    configure_tcp_socket(conn)
    conn.settimeout(SOCKET_IO_TIMEOUT_S)

    if guest_mode:
        send_msg(conn, {'type': 'auth', 'token': token}, max_bytes)
        ack = recv_msg(conn, max_bytes)
        if not ack or ack.get('type') != 'ok':
            raise PermissionError('authentication failed')
    else:
        auth = recv_msg(conn, max_bytes)
        if not auth or auth.get('type') != 'auth':
            return None
        peer_token = str(auth.get('token', ''))
        if token and not hmac.compare_digest(peer_token, token):
            send_msg(conn, {'type': 'error', 'msg': 'bad token'}, max_bytes)
            return None
        send_msg(conn, {'type': 'ok'}, max_bytes)

    last_clip = read_local_clipboard(backend, clip_file, guest_mode, max_bytes)
    last_oversized = None
    if isinstance(last_clip, tuple):
        last_oversized = last_clip[1]
        last_clip = None

    last_file_mtime = None
    if clip_file and not guest_mode:
        try:
            last_file_mtime = os.stat(clip_file).st_mtime_ns
        except OSError:
            pass

    if not guest_mode and isinstance(last_clip, str) and last_clip:
        send_msg(conn, {'type': 'clip', 'text': last_clip}, max_bytes)

    conn.setblocking(False)
    rx_buf = bytearray()
    now = time.monotonic()
    last_activity = now
    last_rx = now
    last_ping = now
    peer_supports_pong = False

    watch_list = [conn] if listener_sock is None else [conn, listener_sock]

    while not stop_flag():
        now = time.monotonic()
        since_act = now - last_activity
        if since_act < 3.0:
            poll_wait = min(interval, 0.05)
        elif since_act < 10.0:
            poll_wait = interval
        else:
            poll_wait = max(interval, idle_interval)

        rlist, _, _ = select.select(watch_list, [], [], poll_wait)

        # If a new guest connected (e.g. macOS rebooted while old TCP socket is half-open), hand off immediately.
        if listener_sock is not None and listener_sock in rlist:
            try:
                new_conn, new_addr = listener_sock.accept()
                print(f'xnu-clip-sync: preempting session with new guest {new_addr[0]}:{new_addr[1]}',
                      file=sys.stderr, flush=True)
                return (new_conn, new_addr)
            except OSError:
                pass

        if conn in rlist:
            while True:
                try:
                    chunk = conn.recv(65536)
                except BlockingIOError:
                    break
                if not chunk:
                    return None
                rx_buf.extend(chunk)
                last_rx = time.monotonic()
            while len(rx_buf) >= 4:
                (length,) = struct.unpack_from('>I', rx_buf, 0)
                if length == 0 or length > max_bytes:
                    return None
                if len(rx_buf) < 4 + length:
                    break
                raw = bytes(rx_buf[4:4 + length])
                del rx_buf[:4 + length]
                msg = json.loads(raw.decode('utf-8'))
                mtype = msg.get('type')
                if mtype == 'clip':
                    text = msg.get('text', '')
                    if isinstance(text, str) and text != last_clip:
                        last_clip = text
                        last_activity = time.monotonic()
                        write_local_clipboard(backend, clip_file, guest_mode, text)
                        if clip_file and not guest_mode:
                            try:
                                last_file_mtime = os.stat(clip_file).st_mtime_ns
                            except OSError:
                                pass
                elif mtype == 'ping':
                    send_msg(conn, {'type': 'pong'}, max_bytes)
                    conn.setblocking(False)
                elif mtype == 'pong':
                    peer_supports_pong = True

        now = time.monotonic()
        if (now - last_ping) >= PING_INTERVAL_S:
            send_msg(conn, {'type': 'ping'}, max_bytes)
            conn.setblocking(False)
            last_ping = now
        if peer_supports_pong and (now - last_rx) >= PEER_TIMEOUT_S:
            print('xnu-clip-sync: peer heartbeat timed out', file=sys.stderr, flush=True)
            return None

        cur = None
        if clip_file and not guest_mode:
            try:
                st = os.stat(clip_file)
                if st.st_mtime_ns != last_file_mtime:
                    last_file_mtime = st.st_mtime_ns
                    if st.st_size > max_bytes:
                        tag = f'file:{st.st_mtime_ns}:{st.st_size}'
                        if tag != last_oversized:
                            last_oversized = tag
                            print(f'xnu-clip-sync: skipping oversized clip file ({st.st_size} > {max_bytes})',
                                  file=sys.stderr, flush=True)
                    else:
                        with open(clip_file, 'r', encoding='utf-8', errors='replace') as f:
                            file_text = f.read()
                        if file_text != last_clip:
                            cur = file_text
                            write_local_clipboard(backend, None, False, cur)
            except OSError:
                pass

        if cur is None:
            cur = read_local_clipboard(backend, clip_file if backend is None else None, guest_mode, max_bytes)

        if isinstance(cur, tuple):
            if cur[1] != last_oversized:
                last_oversized = cur[1]
                print(f'xnu-clip-sync: skipping oversized clipboard payload (> {max_bytes} bytes)',
                      file=sys.stderr, flush=True)
            continue

        if cur is not None and cur != last_clip:
            encoded_len = len(cur.encode('utf-8'))
            if encoded_len > max_bytes - 64:
                tag = f'enc:{encoded_len}'
                if tag != last_oversized:
                    last_oversized = tag
                    print(f'xnu-clip-sync: skipping oversized encoded clipboard ({encoded_len} bytes)',
                          file=sys.stderr, flush=True)
                continue
            last_clip = cur
            last_oversized = None
            last_activity = time.monotonic()
            send_msg(conn, {'type': 'clip', 'text': cur}, max_bytes)
            conn.setblocking(False)

    return None


def run_host(args, backend, stop_flag):
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((args.bind, args.port))
    srv.listen(4)
    srv.settimeout(0.5)
    print(f'xnu-clip-sync host listening on {args.bind}:{args.port} '
          f'(backend={backend or "file-only"})', file=sys.stderr, flush=True)
    pending = None
    try:
        while not stop_flag():
            if pending is not None:
                conn, addr = pending
                pending = None
            else:
                try:
                    conn, addr = srv.accept()
                except socket.timeout:
                    continue
            print(f'xnu-clip-sync: guest connected from {addr[0]}:{addr[1]}', file=sys.stderr, flush=True)
            try:
                pending = session_loop(
                    conn, backend, args.clip_file, False, args.token,
                    args.interval, args.idle_interval, args.max_bytes,
                    stop_flag, listener_sock=srv,
                )
            except (OSError, ValueError, json.JSONDecodeError) as exc:
                print(f'xnu-clip-sync: session ended ({exc})', file=sys.stderr, flush=True)
            finally:
                conn.close()
    finally:
        if pending is not None:
            pending[0].close()
        srv.close()


def run_guest(args, stop_flag):
    print(f'xnu-clip-sync guest connecting to {args.connect}:{args.port}', file=sys.stderr, flush=True)
    backoff = 0.5
    last_err_log = 0.0
    while not stop_flag():
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock.settimeout(3.0)
        try:
            sock.connect((args.connect, args.port))
            backoff = 0.5
            print(f'xnu-clip-sync: connected to {args.connect}:{args.port}', file=sys.stderr, flush=True)
            session_loop(
                sock, None, args.clip_file, True, args.token,
                args.interval, args.idle_interval, args.max_bytes, stop_flag,
            )
        except (OSError, ValueError, PermissionError, json.JSONDecodeError) as exc:
            if not stop_flag():
                now = time.monotonic()
                if now - last_err_log >= 10.0:
                    print(f'xnu-clip-sync: reconnect pending ({exc})', file=sys.stderr, flush=True)
                    last_err_log = now
                time.sleep(backoff)
                backoff = min(5.0, backoff * 1.5)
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
    ap.add_argument('--interval', type=float, default=0.15,
                    help='Active clipboard poll interval in seconds (default: 0.15)')
    ap.add_argument('--idle-interval', type=float, default=0.40,
                    help='Idle clipboard poll interval in seconds (default: 0.40)')
    ap.add_argument('--max-bytes', type=int, default=MAX_PAYLOAD,
                    help=f'Maximum UTF-8 clipboard payload in bytes (default: {MAX_PAYLOAD})')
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
