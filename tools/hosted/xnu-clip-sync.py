#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Bidirectional text and image clipboard sync daemon between Linux host and hosted macOS.

Host mode (default): listens on 192.168.77.1:5989 over xnu0 and syncs with
wl-paste/wl-copy, native X11/XFixes (libX11/libXfixes via ctypes), xclip, xsel,
and/or an optional headless --clip-file.
Guest mode (--guest): runs inside hosted macOS (or via xnu-clip-guest.pl),
connects to 192.168.77.1:5989, and syncs over a persistent TCP stream with
automatic reconnection across guest restarts.
"""
import argparse
import base64
import ctypes
import ctypes.util
import errno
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

# X11 / XFixes constants (LP64 Linux)
_X11_PROPERTY_NOTIFY = 28
_X11_SELECTION_CLEAR = 29
_X11_SELECTION_REQUEST = 30
_X11_SELECTION_NOTIFY = 31
_X11_PROPERTY_NEW_VALUE = 0
_X11_PROP_MODE_REPLACE = 0
_X11_PROP_MODE_APPEND = 2
_X11_CURRENT_TIME = 0
_X11_ANY_PROPERTY_TYPE = 0
_X11_PROPERTY_CHANGE_MASK = 1 << 22
_XFIXES_SELECTION_NOTIFY = 0
_XFIXES_SET_SELECTION_OWNER_NOTIFY_MASK = 1
_X11_WRITE_CHUNK = 128 * 1024


class _XAnyEvent(ctypes.Structure):
    _fields_ = [
        ('type', ctypes.c_int),
        ('serial', ctypes.c_ulong),
        ('send_event', ctypes.c_int),
        ('display', ctypes.c_void_p),
        ('window', ctypes.c_ulong),
    ]


class _XSelectionRequestEvent(ctypes.Structure):
    _fields_ = [
        ('type', ctypes.c_int),
        ('serial', ctypes.c_ulong),
        ('send_event', ctypes.c_int),
        ('display', ctypes.c_void_p),
        ('owner', ctypes.c_ulong),
        ('requestor', ctypes.c_ulong),
        ('selection', ctypes.c_ulong),
        ('target', ctypes.c_ulong),
        ('property', ctypes.c_ulong),
        ('time', ctypes.c_ulong),
    ]


class _XSelectionEvent(ctypes.Structure):
    _fields_ = [
        ('type', ctypes.c_int),
        ('serial', ctypes.c_ulong),
        ('send_event', ctypes.c_int),
        ('display', ctypes.c_void_p),
        ('requestor', ctypes.c_ulong),
        ('selection', ctypes.c_ulong),
        ('target', ctypes.c_ulong),
        ('property', ctypes.c_ulong),
        ('time', ctypes.c_ulong),
    ]


class _XSelectionClearEvent(ctypes.Structure):
    _fields_ = [
        ('type', ctypes.c_int),
        ('serial', ctypes.c_ulong),
        ('send_event', ctypes.c_int),
        ('display', ctypes.c_void_p),
        ('window', ctypes.c_ulong),
        ('selection', ctypes.c_ulong),
        ('time', ctypes.c_ulong),
    ]


class _XPropertyEvent(ctypes.Structure):
    _fields_ = [
        ('type', ctypes.c_int),
        ('serial', ctypes.c_ulong),
        ('send_event', ctypes.c_int),
        ('display', ctypes.c_void_p),
        ('window', ctypes.c_ulong),
        ('atom', ctypes.c_ulong),
        ('time', ctypes.c_ulong),
        ('state', ctypes.c_int),
    ]


class _XFixesSelectionNotifyEvent(ctypes.Structure):
    _fields_ = [
        ('type', ctypes.c_int),
        ('serial', ctypes.c_ulong),
        ('send_event', ctypes.c_int),
        ('display', ctypes.c_void_p),
        ('window', ctypes.c_ulong),
        ('subtype', ctypes.c_int),
        ('owner', ctypes.c_ulong),
        ('selection', ctypes.c_ulong),
        ('timestamp', ctypes.c_ulong),
        ('selection_timestamp', ctypes.c_ulong),
    ]


class _XEvent(ctypes.Union):
    _fields_ = [
        ('type', ctypes.c_int),
        ('xany', _XAnyEvent),
        ('xselectionrequest', _XSelectionRequestEvent),
        ('xselection', _XSelectionEvent),
        ('xselectionclear', _XSelectionClearEvent),
        ('xproperty', _XPropertyEvent),
        ('xfixesselection', _XFixesSelectionNotifyEvent),
        ('pad', ctypes.c_long * 24),
    ]


_X_ERROR_HANDLER_TYPE = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p)


def _noop_x_error_handler(_dpy, _err):
    return 0


_KEEPALIVE_X_ERROR_HANDLER = _X_ERROR_HANDLER_TYPE(_noop_x_error_handler)


def _load_x11_libs():
    x11_path = ctypes.util.find_library('X11') or 'libX11.so.6'
    x11 = ctypes.CDLL(x11_path)

    x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
    x11.XOpenDisplay.restype = ctypes.c_void_p
    x11.XCloseDisplay.argtypes = [ctypes.c_void_p]
    x11.XCloseDisplay.restype = ctypes.c_int
    x11.XDefaultRootWindow.argtypes = [ctypes.c_void_p]
    x11.XDefaultRootWindow.restype = ctypes.c_ulong
    x11.XCreateSimpleWindow.argtypes = [
        ctypes.c_void_p, ctypes.c_ulong, ctypes.c_int, ctypes.c_int,
        ctypes.c_uint, ctypes.c_uint, ctypes.c_uint, ctypes.c_ulong, ctypes.c_ulong,
    ]
    x11.XCreateSimpleWindow.restype = ctypes.c_ulong
    x11.XDestroyWindow.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
    x11.XDestroyWindow.restype = ctypes.c_int
    x11.XSelectInput.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_long]
    x11.XSelectInput.restype = ctypes.c_int
    x11.XInternAtom.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int]
    x11.XInternAtom.restype = ctypes.c_ulong
    x11.XConnectionNumber.argtypes = [ctypes.c_void_p]
    x11.XConnectionNumber.restype = ctypes.c_int
    x11.XPending.argtypes = [ctypes.c_void_p]
    x11.XPending.restype = ctypes.c_int
    x11.XNextEvent.argtypes = [ctypes.c_void_p, ctypes.POINTER(_XEvent)]
    x11.XNextEvent.restype = ctypes.c_int
    x11.XFlush.argtypes = [ctypes.c_void_p]
    x11.XFlush.restype = ctypes.c_int
    x11.XSync.argtypes = [ctypes.c_void_p, ctypes.c_int]
    x11.XSync.restype = ctypes.c_int
    x11.XSetSelectionOwner.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong]
    x11.XSetSelectionOwner.restype = ctypes.c_int
    x11.XGetSelectionOwner.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
    x11.XGetSelectionOwner.restype = ctypes.c_ulong
    x11.XConvertSelection.argtypes = [
        ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong,
        ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong,
    ]
    x11.XConvertSelection.restype = ctypes.c_int
    x11.XChangeProperty.argtypes = [
        ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong,
        ctypes.c_int, ctypes.c_int, ctypes.c_void_p, ctypes.c_int,
    ]
    x11.XChangeProperty.restype = ctypes.c_int
    x11.XGetWindowProperty.argtypes = [
        ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_long, ctypes.c_long,
        ctypes.c_int, ctypes.c_ulong, ctypes.POINTER(ctypes.c_ulong),
        ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_ulong),
        ctypes.POINTER(ctypes.c_ulong), ctypes.POINTER(ctypes.c_void_p),
    ]
    x11.XGetWindowProperty.restype = ctypes.c_int
    x11.XDeleteProperty.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong]
    x11.XDeleteProperty.restype = ctypes.c_int
    x11.XSendEvent.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_int, ctypes.c_long, ctypes.POINTER(_XEvent)]
    x11.XSendEvent.restype = ctypes.c_int
    x11.XFree.argtypes = [ctypes.c_void_p]
    x11.XFree.restype = ctypes.c_int
    x11.XSetErrorHandler.argtypes = [_X_ERROR_HANDLER_TYPE]
    x11.XSetErrorHandler.restype = ctypes.c_void_p

    xfixes = None
    try:
        xf_path = ctypes.util.find_library('Xfixes') or 'libXfixes.so.3'
        xf = ctypes.CDLL(xf_path)
        xf.XFixesQueryExtension.argtypes = [
            ctypes.c_void_p, ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int),
        ]
        xf.XFixesQueryExtension.restype = ctypes.c_int
        xf.XFixesSelectSelectionInput.argtypes = [
            ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong,
        ]
        xf.XFixesSelectSelectionInput.restype = None
        xfixes = xf
    except OSError:
        xfixes = None

    return x11, xfixes


class NativeX11Clipboard:
    """Zero-dependency native X11/XFixes CLIPBOARD client via ctypes."""

    def __init__(self, display_name=None, wait_seconds=5.0):
        self._x11, self._xfixes = _load_x11_libs()
        self._x11.XSetErrorHandler(_KEEPALIVE_X_ERROR_HANDLER)
        disp_bytes = display_name.encode('utf-8') if display_name else None
        deadline = time.monotonic() + max(0.0, wait_seconds)
        dpy = None
        while True:
            dpy = self._x11.XOpenDisplay(disp_bytes)
            if dpy or time.monotonic() >= deadline:
                break
            time.sleep(0.25)
        if not dpy:
            raise OSError(f'unable to open X11 display {display_name or os.environ.get("DISPLAY", "")!r}')

        self._dpy = dpy
        self._win = 0
        try:
            root = self._x11.XDefaultRootWindow(dpy)
            self._win = self._x11.XCreateSimpleWindow(dpy, root, 0, 0, 1, 1, 0, 0, 0)
            self._x11.XSelectInput(dpy, self._win, _X11_PROPERTY_CHANGE_MASK)

            self._clipboard = self._intern(b'CLIPBOARD')
            self._targets = self._intern(b'TARGETS')
            self._utf8 = self._intern(b'UTF8_STRING')
            self._text_plain_utf8 = self._intern(b'text/plain;charset=utf-8')
            self._string = self._intern(b'STRING')
            self._text_atom = self._intern(b'TEXT')
            self._text_plain = self._intern(b'text/plain')
            self._image_png = self._intern(b'image/png')
            self._atom_type = self._intern(b'ATOM')
            self._incr = self._intern(b'INCR')
            self._prop = self._intern(b'XNU_CLIP_PROP')

            self._text_read_order = [self._utf8, self._text_plain_utf8, self._string]
            self._text_offer_atoms = [
                self._utf8, self._text_plain_utf8, self._string, self._text_atom, self._text_plain,
            ]

            self._xfixes_event_base = None
            if self._xfixes is not None:
                ev_base = ctypes.c_int(0)
                err_base = ctypes.c_int(0)
                if self._xfixes.XFixesQueryExtension(dpy, ctypes.byref(ev_base), ctypes.byref(err_base)):
                    self._xfixes_event_base = ev_base.value
                    self._xfixes.XFixesSelectSelectionInput(
                        dpy, self._win, self._clipboard, _XFIXES_SET_SELECTION_OWNER_NOTIFY_MASK,
                    )
            self._x11.XFlush(dpy)

            self._offers = {}
            self._owns = False
            self._dirty = self._x11.XGetSelectionOwner(dpy, self._clipboard) not in (0, self._win)
            self._last_read = None
        except Exception:
            self.close()
            raise

    def _intern(self, name):
        return self._x11.XInternAtom(self._dpy, name, 0)

    def fileno(self):
        if not self._dpy:
            return -1
        return self._x11.XConnectionNumber(self._dpy)

    @property
    def has_xfixes(self):
        return self._xfixes_event_base is not None

    @property
    def owns(self):
        return self._owns

    @property
    def dirty(self):
        return self._dirty

    def close(self):
        if self._dpy:
            try:
                if self._win:
                    self._x11.XDestroyWindow(self._dpy, self._win)
                    self._win = 0
                self._x11.XCloseDisplay(self._dpy)
            finally:
                self._dpy = None

    def _serve_request(self, req):
        prop = req.property if req.property else req.target
        granted = 0
        if self._offers:
            if req.target == self._targets:
                atoms = [self._targets] + list(self._offers.keys())
                arr = (ctypes.c_ulong * len(atoms))(*atoms)
                self._x11.XChangeProperty(
                    self._dpy, req.requestor, prop, self._atom_type, 32,
                    _X11_PROP_MODE_REPLACE, ctypes.cast(arr, ctypes.c_void_p), len(atoms),
                )
                granted = prop
            elif req.target in self._offers:
                data = self._offers[req.target]
                if not data:
                    empty = (ctypes.c_ubyte * 1)(0)
                    self._x11.XChangeProperty(
                        self._dpy, req.requestor, prop, req.target, 8,
                        _X11_PROP_MODE_REPLACE, ctypes.cast(empty, ctypes.c_void_p), 0,
                    )
                else:
                    offset = 0
                    mode = _X11_PROP_MODE_REPLACE
                    while offset < len(data):
                        chunk = data[offset:offset + _X11_WRITE_CHUNK]
                        buf = (ctypes.c_ubyte * len(chunk)).from_buffer_copy(chunk)
                        self._x11.XChangeProperty(
                            self._dpy, req.requestor, prop, req.target, 8,
                            mode, ctypes.cast(buf, ctypes.c_void_p), len(chunk),
                        )
                        offset += len(chunk)
                        mode = _X11_PROP_MODE_APPEND
                granted = prop

        reply = _XEvent()
        reply.xselection.type = _X11_SELECTION_NOTIFY
        reply.xselection.serial = 0
        reply.xselection.send_event = 1
        reply.xselection.display = self._dpy
        reply.xselection.requestor = req.requestor
        reply.xselection.selection = req.selection
        reply.xselection.target = req.target
        reply.xselection.property = granted
        reply.xselection.time = req.time
        self._x11.XSendEvent(self._dpy, req.requestor, 0, 0, ctypes.byref(reply))
        self._x11.XFlush(self._dpy)

    def _dispatch_event(self, ev):
        etype = ev.type
        if etype == _X11_SELECTION_REQUEST:
            self._serve_request(ev.xselectionrequest)
        elif etype == _X11_SELECTION_CLEAR:
            if ev.xselectionclear.selection == self._clipboard:
                self._owns = False
                self._offers = {}
        elif self._xfixes_event_base is not None and etype == self._xfixes_event_base + _XFIXES_SELECTION_NOTIFY:
            xfev = ev.xfixesselection
            if xfev.selection == self._clipboard:
                if xfev.owner == self._win:
                    return
                self._owns = False
                self._dirty = True

    def process_events(self):
        if not self._dpy:
            return
        ev = _XEvent()
        while self._x11.XPending(self._dpy) > 0:
            self._x11.XNextEvent(self._dpy, ctypes.byref(ev))
            self._dispatch_event(ev)

    def offer_text(self, text):
        raw = text.encode('utf-8')
        self._offers = {atom: raw for atom in self._text_offer_atoms}
        self._x11.XSetSelectionOwner(self._dpy, self._clipboard, self._win, _X11_CURRENT_TIME)
        self._x11.XFlush(self._dpy)
        self._owns = True
        self._dirty = False

    def offer_binary(self, mime, raw):
        if mime == 'image/png':
            self._offers = {self._image_png: raw}
        else:
            atom = self._intern(mime.encode('utf-8'))
            self._offers = {atom: raw}
        self._x11.XSetSelectionOwner(self._dpy, self._clipboard, self._win, _X11_CURRENT_TIME)
        self._x11.XFlush(self._dpy)
        self._owns = True
        self._dirty = False

    def _read_property(self, max_bytes, delete=True):
        actual_type = ctypes.c_ulong(0)
        actual_format = ctypes.c_int(0)
        nitems = ctypes.c_ulong(0)
        bytes_after = ctypes.c_ulong(0)
        prop_ptr = ctypes.c_void_p(None)
        long_len = max(65536, (max_bytes + 3) // 4 + 1024)
        rc = self._x11.XGetWindowProperty(
            self._dpy, self._win, self._prop, 0, long_len,
            1 if delete else 0, _X11_ANY_PROPERTY_TYPE,
            ctypes.byref(actual_type), ctypes.byref(actual_format),
            ctypes.byref(nitems), ctypes.byref(bytes_after), ctypes.byref(prop_ptr),
        )
        if rc != 0:
            return None, 0, 0
        try:
            cnt = nitems.value
            fmt = actual_format.value
            atype = actual_type.value
            if atype == 0:
                return None, 0, 0
            if fmt == 32 and prop_ptr.value and cnt > 0:
                vals = (ctypes.c_ulong * cnt).from_address(prop_ptr.value)
                return list(vals), atype, fmt
            if fmt == 8 and prop_ptr.value:
                data = ctypes.string_at(prop_ptr.value, cnt)
                return data, atype, fmt
            return b'', atype, fmt
        finally:
            if prop_ptr.value:
                self._x11.XFree(prop_ptr)

    def _convert_target(self, target, max_bytes, timeout_s=2.0):
        self._x11.XDeleteProperty(self._dpy, self._win, self._prop)
        self._x11.XConvertSelection(
            self._dpy, self._clipboard, target, self._prop, self._win, _X11_CURRENT_TIME,
        )
        self._x11.XFlush(self._dpy)

        fd = self.fileno()
        deadline = time.monotonic() + timeout_s
        ev = _XEvent()
        notified = False
        prop_granted = 0

        while not notified:
            while self._x11.XPending(self._dpy) > 0:
                self._x11.XNextEvent(self._dpy, ctypes.byref(ev))
                if ev.type == _X11_SELECTION_NOTIFY and ev.xselection.selection == self._clipboard \
                        and ev.xselection.target == target:
                    notified = True
                    prop_granted = ev.xselection.property
                    break
                self._dispatch_event(ev)
            if notified:
                break
            rem = deadline - time.monotonic()
            if rem <= 0:
                return None, False
            select.select([fd], [], [], rem)

        if prop_granted == 0:
            return None, False

        val, atype, fmt = self._read_property(max_bytes, delete=True)
        if atype == 0:
            return None, False

        if atype == self._incr:
            chunks = []
            total = 0
            oversized = False
            incr_deadline = time.monotonic() + 5.0
            while True:
                got_part = False
                while self._x11.XPending(self._dpy) > 0:
                    self._x11.XNextEvent(self._dpy, ctypes.byref(ev))
                    if ev.type == _X11_PROPERTY_NOTIFY and ev.xproperty.window == self._win \
                            and ev.xproperty.atom == self._prop \
                            and ev.xproperty.state == _X11_PROPERTY_NEW_VALUE:
                        got_part = True
                        part, _pt, pfmt = self._read_property(max_bytes, delete=True)
                        incr_deadline = time.monotonic() + 5.0
                        if part is None or pfmt != 8 or len(part) == 0:
                            if oversized:
                                return ('oversized', f'x11-incr:{total}'), True
                            return b''.join(chunks), True
                        total += len(part)
                        if total > max_bytes:
                            oversized = True
                            chunks.clear()
                        elif not oversized:
                            chunks.append(part)
                    else:
                        self._dispatch_event(ev)
                if not got_part:
                    rem = incr_deadline - time.monotonic()
                    if rem <= 0:
                        return None, False
                    select.select([fd], [], [], rem)

        if fmt == 32:
            return val, True
        if isinstance(val, bytes) and len(val) > max_bytes:
            digest = hashlib.sha256(val[:65536]).hexdigest()[:16]
            return ('oversized', f'{len(val)}:{digest}'), True
        return val, True

    def read_clipboard(self, max_bytes=MAX_PAYLOAD):
        self.process_events()
        if self._owns:
            self._dirty = False
            return None

        owner = self._x11.XGetSelectionOwner(self._dpy, self._clipboard)
        if owner == 0:
            self._dirty = False
            return None
        if owner == self._win:
            self._owns = True
            self._dirty = False
            return None

        self._dirty = False
        targets, ok = self._convert_target(self._targets, max_bytes, timeout_s=1.5)
        if ok and isinstance(targets, list):
            target_set = set(targets)
            has_text = any(t in target_set for t in self._text_read_order)
            has_png = self._image_png in target_set

            if has_png and not has_text:
                raw, png_ok = self._convert_target(self._image_png, max_bytes, timeout_s=3.0)
                if isinstance(raw, tuple):
                    return raw
                if png_ok and isinstance(raw, bytes) and raw:
                    return ('bin', 'image/png', raw)

            for atom in self._text_read_order:
                if atom in target_set:
                    raw, txt_ok = self._convert_target(atom, max_bytes, timeout_s=2.0)
                    if isinstance(raw, tuple):
                        return raw
                    if txt_ok and isinstance(raw, bytes):
                        if b'\x00' in raw:
                            return None
                        return ('text', raw.decode('utf-8', errors='replace'))

            if has_png:
                raw, png_ok = self._convert_target(self._image_png, max_bytes, timeout_s=3.0)
                if isinstance(raw, tuple):
                    return raw
                if png_ok and isinstance(raw, bytes) and raw:
                    return ('bin', 'image/png', raw)
            return None

        raw, txt_ok = self._convert_target(self._utf8, max_bytes, timeout_s=1.5)
        if isinstance(raw, tuple):
            return raw
        if txt_ok and isinstance(raw, bytes):
            if b'\x00' in raw:
                return None
            return ('text', raw.decode('utf-8', errors='replace'))
        return None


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


def _can_open_x11():
    if not os.environ.get('DISPLAY'):
        return False
    try:
        x11, _ = _load_x11_libs()
        dpy = x11.XOpenDisplay(None)
        if dpy:
            x11.XCloseDisplay(dpy)
            return True
    except OSError:
        return False
    return False


def detect_linux_backend(preferred):
    if preferred == 'none':
        return None
    if preferred in ('auto', 'wl') and os.environ.get('WAYLAND_DISPLAY'):
        if shutil.which('wl-paste') and shutil.which('wl-copy'):
            return 'wl'
    if preferred in ('auto', 'x11') and os.environ.get('DISPLAY'):
        if preferred == 'x11' or _can_open_x11():
            return 'x11'
    if preferred in ('auto', 'xclip') and os.environ.get('DISPLAY'):
        if shutil.which('xclip'):
            return 'xclip'
    if preferred in ('auto', 'xsel') and os.environ.get('DISPLAY'):
        if shutil.which('xsel'):
            return 'xsel'
    if preferred in ('wl', 'x11', 'xclip', 'xsel'):
        sys.exit(f'requested clipboard backend {preferred!r} is unavailable')
    return None


def read_local_clipboard(backend, clip_file, guest_mode, max_bytes=MAX_PAYLOAD, x11_client=None):
    """Read UTF-8 text or PNG image from local clipboard.

    Returns:
      - ('text', str) when text clipboard content is available and within max_bytes
      - ('bin', mime, bytes) when binary image content is available
      - ('oversized', digest) sentinel tuple when content exceeds max_bytes
      - None when unavailable or unsupported
    """
    if not guest_mode and backend == 'x11' and x11_client is not None:
        return x11_client.read_clipboard(max_bytes)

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
    if b'\x00' in raw:
        return None
    return ('text', raw.decode('utf-8', errors='replace'))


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


def write_local_clipboard(backend, clip_file, guest_mode, text, x11_client=None):
    if not guest_mode and backend == 'x11' and x11_client is not None:
        x11_client.offer_text(text)
        write_clip_file(clip_file, text)
        return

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


def write_local_binary_clipboard(backend, guest_mode, mime, raw, x11_client=None):
    if not guest_mode and backend == 'x11' and x11_client is not None:
        x11_client.offer_binary(mime, raw)
    elif not guest_mode and backend == 'wl':
        try:
            subprocess.run(['wl-copy', '--type', mime], input=raw,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1.5)
        except (OSError, subprocess.SubprocessError):
            pass
    elif not guest_mode and backend == 'xclip':
        try:
            subprocess.run(['xclip', '-i', '-selection', 'clipboard', '-target', mime],
                           input=raw, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1.5)
        except (OSError, subprocess.SubprocessError):
            pass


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


def _state_from_item(item):
    if item is None:
        return None
    if item[0] == 'text':
        return ('text', item[1])
    if item[0] == 'bin':
        digest = hashlib.sha256(item[2]).hexdigest()
        return ('bin', item[1], digest)
    return None


def _send_item(sock, item, max_bytes):
    if item[0] == 'text':
        text = item[1]
        encoded_len = len(text.encode('utf-8'))
        if encoded_len > max_bytes - 64:
            return ('oversized', f'enc:{encoded_len}')
        send_msg(sock, {'type': 'clip', 'text': text}, max_bytes)
        return ('sent', ('text', text))
    if item[0] == 'bin':
        mime, raw = item[1], item[2]
        b64 = base64.b64encode(raw).decode('ascii')
        if len(b64) + len(mime) + 64 > max_bytes:
            return ('oversized', f'encbin:{len(raw)}')
        send_msg(sock, {'type': 'clip_bin', 'mime': mime, 'data_b64': b64}, max_bytes)
        return ('sent', ('bin', mime, hashlib.sha256(raw).hexdigest()))
    return None


def session_loop(conn, backend, clip_file, guest_mode, token, interval, idle_interval,
                 max_bytes, stop_flag, listener_sock=None, x11_client=None):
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

    init_item = read_local_clipboard(backend, clip_file, guest_mode, max_bytes, x11_client=x11_client)
    last_oversized = None
    last_state = None
    if isinstance(init_item, tuple) and init_item[0] == 'oversized':
        last_oversized = init_item[1]
        init_item = None
    elif init_item is not None:
        last_state = _state_from_item(init_item)

    last_file_mtime = None
    if clip_file and not guest_mode:
        try:
            last_file_mtime = os.stat(clip_file).st_mtime_ns
        except OSError:
            pass

    if not guest_mode and init_item is not None:
        if init_item[0] != 'text' or init_item[1]:
            res = _send_item(conn, init_item, max_bytes)
            if res and res[0] == 'oversized':
                last_oversized = res[1]

    conn.setblocking(False)
    rx_buf = bytearray()
    now = time.monotonic()
    last_activity = now
    last_rx = now
    last_ping = now
    last_x11_fallback = now
    peer_supports_pong = False

    x11_fd = x11_client.fileno() if x11_client is not None else -1
    watch_list = [conn]
    if listener_sock is not None:
        watch_list.append(listener_sock)
    if x11_fd >= 0:
        watch_list.append(x11_fd)

    while not stop_flag():
        if x11_client is not None:
            x11_client.process_events()

        now = time.monotonic()
        since_act = now - last_activity
        if since_act < 3.0:
            poll_wait = min(interval, 0.05)
        elif since_act < 10.0:
            poll_wait = interval
        else:
            poll_wait = max(interval, idle_interval)

        if x11_client is not None and x11_client.dirty:
            poll_wait = 0.0

        rlist, _, _ = select.select(watch_list, [], [], poll_wait)

        if x11_client is not None:
            x11_client.process_events()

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
                    if isinstance(text, str):
                        new_state = ('text', text)
                        if new_state != last_state:
                            last_state = new_state
                            last_activity = time.monotonic()
                            write_local_clipboard(backend, clip_file, guest_mode, text, x11_client=x11_client)
                            if clip_file and not guest_mode:
                                try:
                                    last_file_mtime = os.stat(clip_file).st_mtime_ns
                                except OSError:
                                    pass
                elif mtype == 'clip_bin':
                    mime = msg.get('mime', '')
                    b64 = msg.get('data_b64', '')
                    if isinstance(mime, str) and mime == 'image/png' and isinstance(b64, str):
                        try:
                            raw_bin = base64.b64decode(b64, validate=True)
                        except (ValueError, TypeError):
                            raw_bin = None
                        if raw_bin is not None and len(raw_bin) <= max_bytes:
                            new_state = ('bin', mime, hashlib.sha256(raw_bin).hexdigest())
                            if new_state != last_state:
                                last_state = new_state
                                last_activity = time.monotonic()
                                write_local_binary_clipboard(
                                    backend, guest_mode, mime, raw_bin, x11_client=x11_client,
                                )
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

        cur_item = None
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
                        if ('text', file_text) != last_state:
                            cur_item = ('text', file_text)
                            write_local_clipboard(backend, None, False, file_text, x11_client=x11_client)
            except OSError:
                pass

        if cur_item is None:
            if backend == 'x11' and x11_client is not None:
                need_x11_read = x11_client.dirty
                if not need_x11_read and not x11_client.has_xfixes and (now - last_x11_fallback) >= max(interval, 0.4):
                    need_x11_read = True
                if need_x11_read:
                    last_x11_fallback = now
                    cur_item = x11_client.read_clipboard(max_bytes)
            else:
                cur_item = read_local_clipboard(
                    backend, clip_file if backend is None else None, guest_mode, max_bytes,
                )

        if cur_item is None:
            continue
        if cur_item[0] == 'oversized':
            if cur_item[1] != last_oversized:
                last_oversized = cur_item[1]
                print(f'xnu-clip-sync: skipping oversized clipboard payload (> {max_bytes} bytes)',
                      file=sys.stderr, flush=True)
            continue

        new_state = _state_from_item(cur_item)
        if new_state != last_state:
            res = _send_item(conn, cur_item, max_bytes)
            conn.setblocking(False)
            if res and res[0] == 'oversized':
                if res[1] != last_oversized:
                    last_oversized = res[1]
                    print(f'xnu-clip-sync: skipping oversized encoded clipboard ({res[1]})',
                          file=sys.stderr, flush=True)
                continue
            if res and res[0] == 'sent':
                last_state = res[1]
                last_oversized = None
                last_activity = time.monotonic()

    return None


def _bind_with_retry(srv, bind_ip, port, wait_net, stop_flag):
    deadline = time.monotonic() + max(0.0, wait_net)
    while True:
        try:
            srv.bind((bind_ip, port))
            return
        except OSError as exc:
            if exc.errno != errno.EADDRNOTAVAIL or time.monotonic() >= deadline or stop_flag():
                raise
            time.sleep(1.0)


def run_host(args, backend, stop_flag, x11_client=None):
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    _bind_with_retry(srv, args.bind, args.port, args.wait_net, stop_flag)
    srv.listen(4)
    srv.setblocking(False)
    print(f'xnu-clip-sync host listening on {args.bind}:{args.port} '
          f'(backend={backend or "file-only"})', file=sys.stderr, flush=True)
    pending = None
    x11_fd = x11_client.fileno() if x11_client is not None else -1
    accept_watch = [srv] + ([x11_fd] if x11_fd >= 0 else [])
    try:
        while not stop_flag():
            if pending is not None:
                conn, addr = pending
                pending = None
            else:
                if x11_client is not None:
                    x11_client.process_events()
                rlist, _, _ = select.select(accept_watch, [], [], 0.5)
                if x11_client is not None:
                    x11_client.process_events()
                if srv not in rlist:
                    continue
                try:
                    conn, addr = srv.accept()
                except BlockingIOError:
                    continue
            print(f'xnu-clip-sync: guest connected from {addr[0]}:{addr[1]}', file=sys.stderr, flush=True)
            try:
                pending = session_loop(
                    conn, backend, args.clip_file, False, args.token,
                    args.interval, args.idle_interval, args.max_bytes,
                    stop_flag, listener_sock=srv, x11_client=x11_client,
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
    ap.add_argument('--backend', choices=('auto', 'x11', 'wl', 'xclip', 'xsel', 'none'), default='auto',
                    help='Linux clipboard backend (default: auto)')
    ap.add_argument('--clip-file', default=os.environ.get('XNU_CLIP_FILE', ''),
                    help='Optional file path for headless clipboard sync')
    ap.add_argument('--interval', type=float, default=0.15,
                    help='Active clipboard poll interval in seconds (default: 0.15)')
    ap.add_argument('--idle-interval', type=float, default=0.40,
                    help='Idle clipboard poll interval in seconds (default: 0.40)')
    ap.add_argument('--max-bytes', type=int, default=MAX_PAYLOAD,
                    help=f'Maximum UTF-8 clipboard payload in bytes (default: {MAX_PAYLOAD})')
    ap.add_argument('--wait-display', type=float, default=5.0,
                    help='Seconds to wait for X11 display when using x11 backend (default: 5.0)')
    ap.add_argument('--wait-net', type=float, default=30.0,
                    help='Seconds to wait for host bind IP if EADDRNOTAVAIL (default: 30.0)')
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
        x11_client = None
        if backend == 'x11':
            x11_client = NativeX11Clipboard(wait_seconds=args.wait_display)
        try:
            run_host(args, backend, lambda: stop, x11_client=x11_client)
        finally:
            if x11_client is not None:
                x11_client.close()


if __name__ == '__main__':
    main()
