#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Host-side read-only payload & status server for silent guest hot-updates."""

import argparse
import json
import os
import posixpath
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote

ALLOWED_BIND_HOSTS = {"192.168.77.1", "127.0.0.1", "::1", "localhost"}
MAX_REPORT_BYTES = 4096


def atomic_write_json(path: str, data: dict) -> None:
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, exist_ok=True)
    tmp = f"{path}.tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
        f.write("\n")
    os.replace(tmp, path)


class GuestUpdateServer(ThreadingHTTPServer):
    allow_reuse_address = True

    def __init__(
        self,
        server_address,
        payload_dir: str,
        status_file: str,
        auto_reboot_cmd: str = "",
        reboot_marker_dir: str = "",
    ):
        self.payload_dir = os.path.realpath(payload_dir)
        self.files_dir = os.path.realpath(os.path.join(self.payload_dir, "files"))
        self.manifest_path = os.path.join(self.payload_dir, "manifest.json")
        self.status_file = status_file
        self.auto_reboot_cmd = auto_reboot_cmd.strip()
        self.reboot_marker_dir = reboot_marker_dir or os.path.dirname(
            os.path.abspath(status_file)
        )
        self._reboot_lock = threading.Lock()
        super().__init__(server_address, GuestUpdateHandler)


class GuestUpdateHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        sys.stderr.write(f"[xnu-guest-update] {self.address_string()} - {fmt % args}\n")

    def _send_bytes(self, code: int, body: bytes, content_type: str) -> None:
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if body:
            self.wfile.write(body)

    def _send_json(self, code: int, obj: dict) -> None:
        self._send_bytes(code, json.dumps(obj).encode("utf-8"), "application/json")

    def do_GET(self):
        path = unquote(self.path.split("?", 1)[0])
        if path == "/healthz":
            self._send_json(200, {"ok": True})
            return

        if path == "/manifest.json":
            if not os.path.isfile(self.server.manifest_path):
                self._send_json(404, {"error": "manifest not found"})
                return
            try:
                with open(self.server.manifest_path, "rb") as f:
                    data = f.read()
                self._send_bytes(200, data, "application/json")
            except OSError as exc:
                self._send_json(500, {"error": str(exc)})
            return

        if path.startswith("/files/"):
            rel = path[len("/files/") :]
            if not rel or rel.startswith("/") or "\x00" in rel:
                self._send_json(403, {"error": "invalid path"})
                return
            norm = posixpath.normpath(rel)
            if norm in (".", "..") or norm.startswith("../") or "/../" in norm:
                self._send_json(403, {"error": "path traversal rejected"})
                return
            candidate = os.path.realpath(os.path.join(self.server.files_dir, norm))
            if (
                candidate != self.server.files_dir
                and not candidate.startswith(self.server.files_dir + os.sep)
            ) or not os.path.isfile(candidate):
                self._send_json(404, {"error": "file not found"})
                return
            try:
                size = os.path.getsize(candidate)
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(size))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                with open(candidate, "rb") as f:
                    while True:
                        chunk = f.read(65536)
                        if not chunk:
                            break
                        self.wfile.write(chunk)
            except OSError as exc:
                sys.stderr.write(f"[xnu-guest-update] read error: {exc}\n")
            return

        self._send_json(404, {"error": "not found"})

    def do_POST(self):
        path = unquote(self.path.split("?", 1)[0])
        if path != "/report":
            self._send_json(404, {"error": "not found"})
            return

        try:
            clen = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            self._send_json(400, {"error": "invalid Content-Length"})
            return
        if clen <= 0 or clen > MAX_REPORT_BYTES:
            self._send_json(413, {"error": "report payload too large or empty"})
            return

        raw = self.rfile.read(clen)
        try:
            report = json.loads(raw.decode("utf-8"))
            if not isinstance(report, dict):
                raise ValueError("JSON object required")
        except Exception as exc:
            self._send_json(400, {"error": f"invalid JSON: {exc}"})
            return

        report["reported_at"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        report["client_ip"] = self.client_address[0]
        try:
            atomic_write_json(self.server.status_file, report)
        except OSError as exc:
            self._send_json(500, {"error": f"status write failed: {exc}"})
            return

        reboot_scheduled = False
        if (
            report.get("status") == "reboot-required"
            and self.server.auto_reboot_cmd
        ):
            ver = str(report.get("version") or "unknown")
            safe_ver = "".join(c if c.isalnum() or c in "._-" else "_" for c in ver)
            marker = os.path.join(
                self.server.reboot_marker_dir, f"guest-update-rebooted.{safe_ver}"
            )
            with self.server._reboot_lock:
                if not os.path.exists(marker):
                    os.makedirs(self.server.reboot_marker_dir, exist_ok=True)
                    with open(marker, "w", encoding="utf-8") as mf:
                        mf.write(f"{report['reported_at']}\n")
                    reboot_scheduled = True
                    cmd = self.server.auto_reboot_cmd

                    def _trigger():
                        time.sleep(2.0)
                        subprocess.Popen(
                            ["/bin/bash", "-lc", cmd],
                            stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL,
                        )

                    threading.Thread(target=_trigger, daemon=True).start()

        self._send_json(200, {"ok": True, "reboot_scheduled": reboot_scheduled})


def parse_args():
    ap = argparse.ArgumentParser(description="xnulinux guest silent hot-update server")
    ap.add_argument("--bind", default="192.168.77.1", help="Bind IP (default: 192.168.77.1)")
    ap.add_argument("--port", type=int, default=5990, help="Listen port (default: 5990)")
    ap.add_argument("--payload-dir", required=True, help="Directory with manifest.json and files/")
    ap.add_argument("--status-file", required=True, help="Path to write latest guest status JSON")
    ap.add_argument("--auto-reboot-cmd", default="", help="Shell command to trigger guest reboot on reboot-required")
    ap.add_argument("--reboot-marker-dir", default="", help="Directory for reboot-once guard markers")
    return ap.parse_args()


def main() -> int:
    args = parse_args()
    if args.bind not in ALLOWED_BIND_HOSTS:
        sys.stderr.write(
            f"error: refusing bind address {args.bind!r}; only host-only addresses {sorted(ALLOWED_BIND_HOSTS)} allowed\n"
        )
        return 2

    srv = GuestUpdateServer(
        (args.bind, args.port),
        payload_dir=args.payload_dir,
        status_file=args.status_file,
        auto_reboot_cmd=args.auto_reboot_cmd,
        reboot_marker_dir=args.reboot_marker_dir,
    )
    sys.stderr.write(
        f"[xnu-guest-update] serving {args.payload_dir} on http://{args.bind}:{srv.server_address[1]}\n"
    )
    sys.stderr.flush()
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
