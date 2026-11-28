#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Zero-setup host directory sharing over xnu0 (192.168.77.1:8088) via HTTP/WebDAV.
# macOS Finder: Cmd+K -> http://192.168.77.1:8088
set -euo pipefail

BIND="192.168.77.1"
PORT="8088"
READ_ONLY="0"
USE_WSGIDAV="1"
SHARE_DIR=""

usage() {
  cat <<'EOF'
Usage: xnu-share.sh [OPTIONS] [DIR]
  --bind ADDR      Bind address (default: 192.168.77.1)
  --port PORT      TCP port (default: 8088)
  --ro             Serve read-only (default: read-write)
  --rw             Serve read-write
  --no-wsgidav     Use built-in Python HTTP/WebDAV server even if wsgidav is installed
  -h, --help       Show this help

Mount from hosted macOS Finder: Cmd+K -> http://192.168.77.1:8088
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --bind)
      [ $# -ge 2 ] || { echo "missing value for --bind" >&2; exit 2; }
      BIND="$2"
      shift 2
      ;;
    --port)
      [ $# -ge 2 ] || { echo "missing value for --port" >&2; exit 2; }
      PORT="$2"
      shift 2
      ;;
    --ro|--read-only)
      READ_ONLY="1"
      shift
      ;;
    --rw|--read-write)
      READ_ONLY="0"
      shift
      ;;
    --no-wsgidav)
      USE_WSGIDAV="0"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      [ -z "$SHARE_DIR" ] || { echo "unexpected extra argument: $1" >&2; exit 2; }
      SHARE_DIR="$1"
      shift
      ;;
  esac
done

SHARE_DIR="${SHARE_DIR:-$PWD}"
[ -d "$SHARE_DIR" ] || { echo "directory does not exist: $SHARE_DIR" >&2; exit 1; }
SHARE_DIR="$(cd "$SHARE_DIR" && pwd -P)"

MODE_STR="read-write"
[ "$READ_ONLY" = "1" ] && MODE_STR="read-only"
echo "xnu-share: sharing $SHARE_DIR ($MODE_STR) at http://$BIND:$PORT/"
echo "xnu-share: macOS Finder -> Cmd+K -> http://$BIND:$PORT"

if [ "$USE_WSGIDAV" = "1" ] && command -v wsgidav >/dev/null 2>&1; then
  EXTRA_ARGS=(--host="$BIND" --port="$PORT" --root="$SHARE_DIR" --auth=anonymous)
  [ "$READ_ONLY" = "1" ] && EXTRA_ARGS+=(--no-write) || true
  exec wsgidav "${EXTRA_ARGS[@]}"
fi

exec python3 - "$BIND" "$PORT" "$SHARE_DIR" "$READ_ONLY" <<'PYEOF'
import email.utils
import html
import http.server
import mimetypes
import os
import posixpath
import shutil
import socketserver
import sys
import urllib.parse
import uuid
import xml.etree.ElementTree as ET
from datetime import datetime, timezone

BIND = sys.argv[1]
PORT = int(sys.argv[2])
ROOT = os.path.realpath(sys.argv[3])
READ_ONLY = sys.argv[4] == '1'
COPY_BUFSIZE = 1024 * 1024
LOCKS = {}


def resolve_path(url_path):
    path_only = urllib.parse.urlsplit(url_path).path
    decoded = urllib.parse.unquote(path_only)
    norm = posixpath.normpath(decoded)
    parts = [p for p in norm.split('/') if p and p != '.']
    if any(p == '..' for p in parts):
        return None
    full = os.path.realpath(os.path.join(ROOT, *parts))
    if full != ROOT and not full.startswith(ROOT + os.sep):
        return None
    return full


def fmt_rfc1123(ts):
    return email.utils.formatdate(ts, usegmt=True)


def fmt_iso8601(ts):
    return datetime.fromtimestamp(ts, tz=timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def href_for(rel_url, is_dir):
    quoted = urllib.parse.quote(rel_url, safe='/')
    if not quoted.startswith('/'):
        quoted = '/' + quoted
    if is_dir and not quoted.endswith('/'):
        quoted += '/'
    return quoted


def prop_response(url_href, full_path):
    st = os.stat(full_path)
    is_dir = os.path.isdir(full_path)
    resp = ET.Element('{DAV:}response')
    ET.SubElement(resp, '{DAV:}href').text = url_href
    pstat = ET.SubElement(resp, '{DAV:}propstat')
    prop = ET.SubElement(pstat, '{DAV:}prop')
    rtype = ET.SubElement(prop, '{DAV:}resourcetype')
    if is_dir:
        ET.SubElement(rtype, '{DAV:}collection')
    else:
        ET.SubElement(prop, '{DAV:}getcontentlength').text = str(st.st_size)
        ctype, _ = mimetypes.guess_type(full_path)
        ET.SubElement(prop, '{DAV:}getcontenttype').text = ctype or 'application/octet-stream'
    ET.SubElement(prop, '{DAV:}getlastmodified').text = fmt_rfc1123(st.st_mtime)
    ET.SubElement(prop, '{DAV:}creationdate').text = fmt_iso8601(st.st_ctime)
    ET.SubElement(prop, '{DAV:}getetag').text = f'"{st.st_ino:x}-{int(st.st_mtime_ns):x}-{st.st_size:x}"'
    ET.SubElement(prop, '{DAV:}displayname').text = os.path.basename(full_path) or '/'
    if not READ_ONLY:
        slock = ET.SubElement(prop, '{DAV:}supportedlock')
        le = ET.SubElement(slock, '{DAV:}lockentry')
        ls = ET.SubElement(le, '{DAV:}lockscope')
        ET.SubElement(ls, '{DAV:}exclusive')
        lt = ET.SubElement(le, '{DAV:}locktype')
        ET.SubElement(lt, '{DAV:}write')
    ET.SubElement(pstat, '{DAV:}status').text = 'HTTP/1.1 200 OK'
    return resp


class WebDAVHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, fmt, *args):
        sys.stderr.write(f'xnu-share: {self.address_string()} {fmt % args}\n')

    def _drain_body(self):
        te = self.headers.get('Transfer-Encoding', '').lower()
        if 'chunked' in te:
            while True:
                line = self.rfile.readline()
                if not line:
                    break
                size = int(line.split(b';', 1)[0].strip(), 16)
                if size == 0:
                    while self.rfile.readline() not in (b'\r\n', b'\n', b''):
                        pass
                    break
                rem = size
                while rem > 0:
                    chunk = self.rfile.read(min(rem, 65536))
                    if not chunk:
                        return
                    rem -= len(chunk)
                self.rfile.read(2)
            return
        clen = int(self.headers.get('Content-Length', '0') or '0')
        while clen > 0:
            chunk = self.rfile.read(min(clen, 65536))
            if not chunk:
                break
            clen -= len(chunk)

    def _send_empty(self, code, extra_headers=None):
        self.send_response(code)
        self.send_header('Content-Length', '0')
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()

    def _send_bytes(self, code, data, ctype='text/plain; charset=utf-8', extra_headers=None):
        self.send_response(code)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(data)))
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        if self.command != 'HEAD' and data:
            self.wfile.write(data)

    def do_OPTIONS(self):
        self._drain_body()
        allow = 'OPTIONS, GET, HEAD, PROPFIND' if READ_ONLY else (
            'OPTIONS, GET, HEAD, PUT, DELETE, PROPFIND, PROPPATCH, MKCOL, COPY, MOVE, LOCK, UNLOCK'
        )
        dav = '1' if READ_ONLY else '1, 2'
        self._send_empty(200, {
            'Allow': allow,
            'DAV': dav,
            'MS-Author-Via': 'DAV',
            'Accept-Ranges': 'bytes',
        })

    def do_PROPFIND(self):
        self._drain_body()
        full = resolve_path(self.path)
        if not full or not os.path.exists(full):
            self._send_empty(404)
            return
        depth = self.headers.get('Depth', '1').strip().lower()
        rel_root = os.path.relpath(full, ROOT)
        base_url = '/' if rel_root == '.' else '/' + rel_root.replace(os.sep, '/')

        ET.register_namespace('D', 'DAV:')
        ms = ET.Element('{DAV:}multistatus')
        ms.append(prop_response(href_for(base_url, os.path.isdir(full)), full))

        if os.path.isdir(full) and depth != '0':
            try:
                entries = sorted(os.listdir(full))
            except OSError:
                entries = []
            for name in entries:
                child = os.path.join(full, name)
                if not os.path.exists(child):
                    continue
                child_url = (base_url.rstrip('/') + '/' + name)
                try:
                    ms.append(prop_response(href_for(child_url, os.path.isdir(child)), child))
                except OSError:
                    continue

        xml_bytes = b'<?xml version="1.0" encoding="utf-8"?>\n' + ET.tostring(ms, encoding='utf-8')
        self._send_bytes(207, xml_bytes, 'application/xml; charset=utf-8')

    def do_PROPPATCH(self):
        self._drain_body()
        if READ_ONLY:
            self._send_empty(403)
            return
        full = resolve_path(self.path)
        if not full or not os.path.exists(full):
            self._send_empty(404)
            return
        ET.register_namespace('D', 'DAV:')
        ms = ET.Element('{DAV:}multistatus')
        resp = ET.SubElement(ms, '{DAV:}response')
        ET.SubElement(resp, '{DAV:}href').text = urllib.parse.urlsplit(self.path).path or '/'
        ps = ET.SubElement(resp, '{DAV:}propstat')
        ET.SubElement(ps, '{DAV:}prop')
        ET.SubElement(ps, '{DAV:}status').text = 'HTTP/1.1 200 OK'
        xml_bytes = b'<?xml version="1.0" encoding="utf-8"?>\n' + ET.tostring(ms, encoding='utf-8')
        self._send_bytes(207, xml_bytes, 'application/xml; charset=utf-8')

    def do_LOCK(self):
        self._drain_body()
        if READ_ONLY:
            self._send_empty(403)
            return
        full = resolve_path(self.path)
        if not full:
            self._send_empty(403)
            return
        token = f'opaquelocktoken:{uuid.uuid4()}'
        LOCKS[token] = full
        ET.register_namespace('D', 'DAV:')
        prop = ET.Element('{DAV:}prop')
        ld = ET.SubElement(prop, '{DAV:}lockdiscovery')
        al = ET.SubElement(ld, '{DAV:}activelock')
        lt = ET.SubElement(al, '{DAV:}locktype')
        ET.SubElement(lt, '{DAV:}write')
        ls = ET.SubElement(al, '{DAV:}lockscope')
        ET.SubElement(ls, '{DAV:}exclusive')
        ET.SubElement(al, '{DAV:}depth').text = 'infinity'
        ET.SubElement(al, '{DAV:}timeout').text = 'Second-3600'
        lk = ET.SubElement(al, '{DAV:}locktoken')
        ET.SubElement(lk, '{DAV:}href').text = token
        xml_bytes = b'<?xml version="1.0" encoding="utf-8"?>\n' + ET.tostring(prop, encoding='utf-8')
        self._send_bytes(200, xml_bytes, 'application/xml; charset=utf-8', {'Lock-Token': f'<{token}>'})

    def do_UNLOCK(self):
        self._drain_body()
        if READ_ONLY:
            self._send_empty(403)
            return
        tok = self.headers.get('Lock-Token', '').strip('<> ')
        LOCKS.pop(tok, None)
        self._send_empty(204)

    def _serve_get_or_head(self, send_body):
        self._drain_body()
        full = resolve_path(self.path)
        if not full or not os.path.exists(full):
            self._send_empty(404)
            return
        if os.path.isdir(full):
            items = []
            try:
                names = sorted(os.listdir(full))
            except OSError:
                names = []
            for name in names:
                p = os.path.join(full, name)
                is_dir = os.path.isdir(p)
                disp = html.escape(name + ('/' if is_dir else ''))
                href = urllib.parse.quote(name) + ('/' if is_dir else '')
                size_s = '-' if is_dir else str(os.path.getsize(p))
                items.append(f'<tr><td><a href="{href}">{disp}</a></td><td>{size_s}</td></tr>')
            page = (
                '<!doctype html><html><meta charset="utf-8">'
                f'<title>xnu-share</title><body><h3>{html.escape(urllib.parse.unquote(self.path))}</h3>'
                f'<table>{"".join(items)}</table></body></html>'
            ).encode('utf-8')
            self._send_bytes(200, page if send_body else b'', 'text/html; charset=utf-8')
            return

        size = os.path.getsize(full)
        ctype, _ = mimetypes.guess_type(full)
        ctype = ctype or 'application/octet-stream'
        rng = self.headers.get('Range')
        start, end = 0, size - 1
        status = 200
        if rng and rng.startswith('bytes=') and size > 0:
            spec = rng[6:].split(',', 1)[0].strip()
            a, _, b = spec.partition('-')
            try:
                if a == '':
                    n = int(b)
                    start = max(0, size - n)
                else:
                    start = int(a)
                    end = int(b) if b else size - 1
                if start < 0 or end >= size or start > end:
                    self._send_empty(416, {'Content-Range': f'bytes */{size}'})
                    return
                status = 206
            except ValueError:
                start, end = 0, size - 1

        length = (end - start + 1) if size > 0 else 0
        self.send_response(status)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(length))
        self.send_header('Accept-Ranges', 'bytes')
        self.send_header('Last-Modified', fmt_rfc1123(os.path.getmtime(full)))
        if status == 206:
            self.send_header('Content-Range', f'bytes {start}-{end}/{size}')
        self.end_headers()
        if not send_body or length == 0:
            return
        with open(full, 'rb') as f:
            f.seek(start)
            rem = length
            while rem > 0:
                buf = f.read(min(rem, COPY_BUFSIZE))
                if not buf:
                    break
                self.wfile.write(buf)
                rem -= len(buf)

    def do_GET(self):
        self._serve_get_or_head(True)

    def do_HEAD(self):
        self._serve_get_or_head(False)

    def do_PUT(self):
        if READ_ONLY:
            self._drain_body()
            self._send_empty(403)
            return
        full = resolve_path(self.path)
        if not full or os.path.isdir(full):
            self._drain_body()
            self._send_empty(403)
            return
        parent = os.path.dirname(full)
        if not os.path.isdir(parent):
            self._drain_body()
            self._send_empty(409)
            return
        existed = os.path.exists(full)
        te = self.headers.get('Transfer-Encoding', '').lower()
        with open(full, 'wb') as f:
            if 'chunked' in te:
                while True:
                    line = self.rfile.readline()
                    if not line:
                        break
                    size = int(line.split(b';', 1)[0].strip(), 16)
                    if size == 0:
                        while self.rfile.readline() not in (b'\r\n', b'\n', b''):
                            pass
                        break
                    rem = size
                    while rem > 0:
                        chunk = self.rfile.read(min(rem, COPY_BUFSIZE))
                        if not chunk:
                            break
                        f.write(chunk)
                        rem -= len(chunk)
                    self.rfile.read(2)
            else:
                rem = int(self.headers.get('Content-Length', '0') or '0')
                while rem > 0:
                    chunk = self.rfile.read(min(rem, COPY_BUFSIZE))
                    if not chunk:
                        break
                    f.write(chunk)
                    rem -= len(chunk)
        self._send_empty(204 if existed else 201)

    def do_MKCOL(self):
        self._drain_body()
        if READ_ONLY:
            self._send_empty(403)
            return
        full = resolve_path(self.path)
        if not full:
            self._send_empty(403)
            return
        if os.path.exists(full):
            self._send_empty(405)
            return
        if not os.path.isdir(os.path.dirname(full)):
            self._send_empty(409)
            return
        os.mkdir(full)
        self._send_empty(201)

    def do_DELETE(self):
        self._drain_body()
        if READ_ONLY:
            self._send_empty(403)
            return
        full = resolve_path(self.path)
        if not full or full == ROOT:
            self._send_empty(403)
            return
        if not os.path.exists(full):
            self._send_empty(404)
            return
        if os.path.isdir(full):
            shutil.rmtree(full)
        else:
            os.unlink(full)
        self._send_empty(204)

    def _copy_or_move(self, is_move):
        self._drain_body()
        if READ_ONLY:
            self._send_empty(403)
            return
        src = resolve_path(self.path)
        dst_hdr = self.headers.get('Destination', '')
        dst = resolve_path(dst_hdr) if dst_hdr else None
        if not src or not dst or src == ROOT or dst == ROOT:
            self._send_empty(403)
            return
        if not os.path.exists(src):
            self._send_empty(404)
            return
        if not os.path.isdir(os.path.dirname(dst)):
            self._send_empty(409)
            return
        existed = os.path.exists(dst)
        overwrite = self.headers.get('Overwrite', 'T').upper() != 'F'
        if existed and not overwrite:
            self._send_empty(412)
            return
        if existed:
            if os.path.isdir(dst):
                shutil.rmtree(dst)
            else:
                os.unlink(dst)
        if is_move:
            shutil.move(src, dst)
        elif os.path.isdir(src):
            shutil.copytree(src, dst)
        else:
            shutil.copy2(src, dst)
        self._send_empty(204 if existed else 201)

    def do_MOVE(self):
        self._copy_or_move(True)

    def do_COPY(self):
        self._copy_or_move(False)


class ThreadedHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


try:
    ThreadedHTTPServer((BIND, PORT), WebDAVHandler).serve_forever()
except KeyboardInterrupt:
    pass
PYEOF
