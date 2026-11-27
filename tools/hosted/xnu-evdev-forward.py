#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Forward physical Linux /dev/input/event* keyboard/mouse events to xnu.ko's input_in.

Unpacks 24-byte Linux input_event records ('llHHi') and writes 8-byte XnuInput
records ('<HHi') matching kexts/XnuInput/XnuInput.cpp. Grabs devices exclusively
while active and toggles grab safely with LeftCtrl+LeftAlt+G.
"""
import argparse
import fcntl
import glob
import os
import selectors
import signal
import struct
import sys

EV_SYN, EV_KEY, EV_REL, EV_ABS = 0, 1, 2, 3
SYN_REPORT = 0
REL_X, REL_Y, REL_WHEEL = 0, 1, 8
ABS_X, ABS_Y = 0, 1
BTN_CODES = {0x110, 0x111, 0x112}

EVIOCGRAB = 0x40044590
EVIOCGBIT_0 = 0x80084520      # _IOR('E', 0x20, 8)
EVIOCGABS_BASE = 0x80184540   # _IOR('E', 0x40 + axis, struct input_absinfo[24B])

KEY_LEFTCTRL, KEY_LEFTALT, KEY_G = 29, 56, 34
HOTKEY = {KEY_LEFTCTRL, KEY_LEFTALT, KEY_G}

EV_FMT_IN = 'llHHi'
EV_SIZE_IN = struct.calcsize(EV_FMT_IN)
EV_FMT_OUT = '<HHi'


def device_name(fd):
    buf = bytearray(128)
    # _IOC(_IOC_READ=2, 'E', 0x06, 128)
    req = (2 << 30) | (128 << 16) | (ord('E') << 8) | 0x06
    try:
        fcntl.ioctl(fd, req, buf)
        return buf.split(b'\x00', 1)[0].decode('utf-8', 'replace')
    except OSError:
        return ''


def abs_range(fd, axis):
    buf = bytearray(24)
    try:
        fcntl.ioctl(fd, EVIOCGABS_BASE + axis, buf)
        _, minimum, maximum, _, _, _ = struct.unpack('6i', buf)
        if maximum > minimum:
            return minimum, maximum
    except OSError:
        pass
    return 0, 32767


def discover_devices():
    found = []
    for path in sorted(glob.glob('/dev/input/event*')):
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
        except OSError:
            continue
        try:
            bits = bytearray(8)
            fcntl.ioctl(fd, EVIOCGBIT_0, bits)
            ev_mask = struct.unpack('<Q', bits)[0]
            if ev_mask & ((1 << EV_KEY) | (1 << EV_REL) | (1 << EV_ABS)):
                found.append(path)
        except OSError:
            pass
        finally:
            os.close(fd)
    return found


def set_grab(fds, grab):
    val = struct.pack('i', 1 if grab else 0)
    for fd in fds:
        try:
            fcntl.ioctl(fd, EVIOCGRAB, val)
        except OSError as exc:
            print(f'warning: EVIOCGRAB({int(grab)}) on fd {fd}: {exc}', file=sys.stderr)


def pack_ev(ev_type, code, value):
    return struct.pack(EV_FMT_OUT, ev_type, code, value)


def main():
    ap = argparse.ArgumentParser(description='Forward Linux evdev input to XnuInput')
    ap.add_argument('--input', '--file', dest='input_path',
                    default=os.environ.get('INPUT_IN', '/var/tmp/xnu-input'),
                    help='XnuInput file path (default: /var/tmp/xnu-input)')
    ap.add_argument('--screen', default='1280x800',
                    help='Screen WxH for relative pointer scaling (default: 1280x800)')
    ap.add_argument('--sensitivity', type=float, default=1.0,
                    help='Relative mouse sensitivity multiplier (default: 1.0)')
    ap.add_argument('--no-grab', action='store_true',
                    help='Do not exclusively grab input devices')
    ap.add_argument('devices', nargs='*',
                    help='Evdev device paths (/dev/input/event*); auto-detected if omitted')
    args = ap.parse_args()

    w, h = (int(v) for v in args.screen.split('x'))
    scale_x = 32767.0 / max(w - 1, 1) * args.sensitivity
    scale_y = 32767.0 / max(h - 1, 1) * args.sensitivity

    paths = args.devices or discover_devices()
    if not paths:
        sys.exit('no accessible /dev/input/event* devices found (run with sudo or pass paths)')

    devs = {}
    sel = selectors.DefaultSelector()
    for p in paths:
        fd = os.open(p, os.O_RDONLY | os.O_NONBLOCK)
        devs[fd] = {
            'path': p,
            'name': device_name(fd),
            'abs_x': abs_range(fd, ABS_X),
            'abs_y': abs_range(fd, ABS_Y),
        }
        sel.register(fd, selectors.EVENT_READ)
        print(f'listening: {p} ({devs[fd]["name"]})', file=sys.stderr)

    out_fd = os.open(args.input_path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o666)
    grabbed = not args.no_grab
    if grabbed:
        set_grab(list(devs.keys()), True)
        print('grab active (press LeftCtrl+LeftAlt+G to toggle grab, Ctrl+C to quit)', file=sys.stderr)

    stop = False

    def handle_sig(_sig, _frame):
        nonlocal stop
        stop = True

    signal.signal(signal.SIGINT, handle_sig)
    signal.signal(signal.SIGTERM, handle_sig)

    px, py = 16383.0, 16383.0
    held_keys = set()
    hotkey_latched = False
    pending = bytearray()

    try:
        while not stop:
            for key, _ in sel.select(timeout=0.25):
                fd = key.fd
                info = devs[fd]
                while True:
                    try:
                        chunk = os.read(fd, EV_SIZE_IN * 64)
                    except BlockingIOError:
                        break
                    except OSError:
                        chunk = b''
                    if not chunk:
                        break
                    for off in range(0, len(chunk) - (len(chunk) % EV_SIZE_IN), EV_SIZE_IN):
                        _, _, ev_type, code, value = struct.unpack_from(EV_FMT_IN, chunk, off)
                        if ev_type == EV_KEY:
                            if value == 1:
                                held_keys.add(code)
                            elif value == 0:
                                held_keys.discard(code)

                            if not args.no_grab:
                                if HOTKEY.issubset(held_keys):
                                    if not hotkey_latched:
                                        hotkey_latched = True
                                        if grabbed:
                                            rel_buf = bytearray()
                                            for k in sorted(held_keys):
                                                if k < 0x100 or k in BTN_CODES:
                                                    rel_buf += pack_ev(EV_KEY, k, 0)
                                            if rel_buf:
                                                rel_buf += pack_ev(EV_SYN, SYN_REPORT, 0)
                                                os.write(out_fd, rel_buf)
                                            set_grab(list(devs.keys()), False)
                                            grabbed = False
                                            pending.clear()
                                            print('ungrabbed (press LeftCtrl+LeftAlt+G to re-grab)', file=sys.stderr)
                                        else:
                                            set_grab(list(devs.keys()), True)
                                            grabbed = True
                                            pending.clear()
                                            print('grabbed', file=sys.stderr)
                                    continue
                                if hotkey_latched and not (HOTKEY & held_keys):
                                    hotkey_latched = False

                            if not grabbed and not args.no_grab:
                                continue
                            if code < 0x100 or code in BTN_CODES:
                                pending += pack_ev(EV_KEY, code, value)
                        elif not grabbed and not args.no_grab:
                            continue
                        elif ev_type == EV_REL:
                            if code == REL_X:
                                px = min(32767.0, max(0.0, px + value * scale_x))
                                pending += pack_ev(EV_ABS, ABS_X, int(px))
                            elif code == REL_Y:
                                py = min(32767.0, max(0.0, py + value * scale_y))
                                pending += pack_ev(EV_ABS, ABS_Y, int(py))
                            elif code == REL_WHEEL:
                                pending += pack_ev(EV_REL, REL_WHEEL, value)
                        elif ev_type == EV_ABS and code in (ABS_X, ABS_Y):
                            lo, hi = info['abs_x'] if code == ABS_X else info['abs_y']
                            norm = int((value - lo) * 32767 / max(hi - lo, 1))
                            norm = min(32767, max(0, norm))
                            pending += pack_ev(EV_ABS, code, norm)
                        elif ev_type == EV_SYN and code == SYN_REPORT:
                            if pending:
                                pending += pack_ev(EV_SYN, SYN_REPORT, 0)
                                os.write(out_fd, pending)
                                pending.clear()
    finally:
        if grabbed:
            set_grab(list(devs.keys()), False)
        sel.close()
        for fd in devs:
            os.close(fd)
        os.close(out_fd)


if __name__ == '__main__':
    main()
