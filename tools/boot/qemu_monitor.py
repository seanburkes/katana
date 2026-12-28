#!/usr/bin/env python3
"""Small helper for QEMU HMP monitor commands over a Unix socket.

Used by the terminal tests to inject PS/2 key events (`sendkey`) and capture
framebuffer screenshots (`screendump`) without adding host dependencies.
"""
import argparse
import os
import socket
import sys
import time


class QemuMonitor:
    def __init__(self, path, connect_timeout=5.0):
        self.path = path
        self.sock = None
        deadline = time.time() + connect_timeout
        last_err = None
        while time.time() < deadline:
            try:
                s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                s.settimeout(0.5)
                s.connect(path)
                self.sock = s
                break
            except OSError as exc:
                last_err = exc
                try:
                    s.close()
                except Exception:
                    pass
                time.sleep(0.05)
        if self.sock is None:
            raise RuntimeError(f"could not connect to QEMU monitor {path}: {last_err}")
        self.sock.settimeout(0.05)
        self._drain_until_prompt(1.0, optional=True)

    def _drain_until_prompt(self, timeout, optional=False):
        deadline = time.time() + timeout
        data = bytearray()
        while time.time() < deadline:
            try:
                chunk = self.sock.recv(4096)
                if not chunk:
                    break
                data.extend(chunk)
                if b"(qemu)" in data:
                    break
            except socket.timeout:
                if optional:
                    break
                continue
        if not optional and b"(qemu)" not in data:
            raise RuntimeError("QEMU monitor did not return a prompt")
        return bytes(data)

    def command(self, cmd, timeout=2.0):
        self.sock.sendall(cmd.encode() + b"\n")
        return self._drain_until_prompt(timeout).decode(errors="replace")

    def sendkey(self, keys, hold_ms=10):
        return self.command(f"sendkey {keys} {int(hold_ms)}")

    def screendump(self, path):
        return self.command(f"screendump {path}")

    def close(self):
        if self.sock is not None:
            try:
                self.sock.close()
            finally:
                self.sock = None


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--socket", required=True)
    parser.add_argument("--sendkey", action="append", default=[])
    parser.add_argument("--screendump")
    args = parser.parse_args(argv)
    monitor = QemuMonitor(args.socket)
    try:
        for keys in args.sendkey:
            print(monitor.sendkey(keys))
        if args.screendump:
            print(monitor.screendump(os.path.abspath(args.screendump)))
    finally:
        monitor.close()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
