#!/usr/bin/env bash
# Build and boot /bin/queryprobe through the normal shell, asserting exact raw
# COM1 query/mode stream and framebuffer cells with QEMU monitor screendump.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_QUERY_TIMEOUT:-180}"
cleanup_build() {
    just build >/dev/null 2>&1 || true
}
trap cleanup_build EXIT

fail=0
ok()  { printf '  ok    %s\n' "$*"; }
bad() { printf '  FAIL  %s\n' "$*"; fail=1; }

if ! just build >/dev/null 2>&1; then
    bad "live: build failed"
else
    out="build/serial-query.bin"
    if python3 - "$out" "$timeout_s" <<'PY'
import os
import re
import select
import subprocess
import sys
import time

sys.path.insert(0, "tools/boot")
from qemu_monitor import QemuMonitor

out_path = sys.argv[1]
timeout_s = float(sys.argv[2])
sock_path = os.path.abspath("build/query-monitor.sock")
shot_path = os.path.abspath("build/query-shot.ppm")
for p in [sock_path, shot_path]:
    try:
        os.unlink(p)
    except FileNotFoundError:
        pass
env = dict(os.environ)
env["KATANA_QEMU_MONITOR"] = f"unix:{sock_path},server=on,wait=off"
proc = subprocess.Popen(
    ["tools/boot/run-qemu.sh"],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.STDOUT,
    env=env,
)
buf = bytearray()

def pump(deadline):
    remaining = deadline - time.time()
    if remaining <= 0:
        return False
    ready, _, _ = select.select([proc.stdout], [], [], min(0.05, remaining))
    if not ready:
        return True
    chunk = os.read(proc.stdout.fileno(), 4096)
    if not chunk:
        return False
    buf.extend(chunk)
    return True

def wait_marker(marker, timeout, start=0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        idx = bytes(buf).find(marker, start)
        if idx >= 0:
            return idx + len(marker)
        if not pump(deadline):
            break
    return -1

def finish(code, message=""):
    if message:
        sys.stderr.write(message + "\n")
    try:
        proc.kill()
        proc.wait(timeout=2)
    except Exception:
        pass
    with open(out_path, "wb") as f:
        f.write(bytes(buf))
    for p in [sock_path, shot_path]:
        try:
            os.unlink(p)
        except FileNotFoundError:
            pass
    raise SystemExit(code)

EXPECTED_STREAM = b"".join([
    b"\x1b[2J\x1b[H",
    b"\x1b[?2004h\x1b[?1000h\x1b[?1002h\x1b[?1003h\x1b[?1006h",
    b"\x1b[?1006l\x1b[?1003l\x1b[?1002l\x1b[?1000l\x1b[?2004l",
    b"\x1b[4;6H",
    b"\x1b[6n",
    b"\x1b[5n",
    b"\x1b[c",
    b"\x1b[>0c",
    b"\x1b[2;2H\x1b[6n\x1b[5n",
    b"\x1b[3;1HQUERY: replies ok\n",
])

def ppm_data(path):
    data = open(path, "rb").read()
    if not data.startswith(b"P6"):
        raise RuntimeError(f"not a binary PPM: {path}")
    tokens = []
    pos = 0
    while len(tokens) < 4:
        while pos < len(data) and data[pos:pos + 1].isspace():
            pos += 1
        if data[pos:pos + 1] == b"#":
            while pos < len(data) and data[pos:pos + 1] != b"\n":
                pos += 1
            continue
        start = pos
        while pos < len(data) and not data[pos:pos + 1].isspace():
            pos += 1
        tokens.append(data[start:pos])
    if tokens[0] != b"P6" or tokens[3] != b"255":
        raise RuntimeError(f"unsupported PPM format: {tokens}")
    width = int(tokens[1])
    height = int(tokens[2])
    pixels = data[-width * height * 3:]
    return width, height, pixels

def cell_colors(pixels, width, row, col):
    counts = {}
    for y in range(row * 16, row * 16 + 16):
        for x in range(col * 8, col * 8 + 8):
            off = (y * width + x) * 3
            rgb = (pixels[off], pixels[off + 1], pixels[off + 2])
            counts[rgb] = counts.get(rgb, 0) + 1
    return counts

BLACK = (0, 0, 0)
WHITE = (255, 255, 255)

def check_blank(pixels, width, height, row, col, label):
    if (col + 1) * 8 > width or (row + 1) * 16 > height:
        raise RuntimeError(f"{label}: cell outside screenshot")
    counts = cell_colors(pixels, width, row, col)
    if set(counts) != {BLACK}:
        raise RuntimeError(f"{label}: expected blank cell, got {counts}")

def check_glyph(pixels, width, height, row, col, label):
    if (col + 1) * 8 > width or (row + 1) * 16 > height:
        raise RuntimeError(f"{label}: cell outside screenshot")
    counts = cell_colors(pixels, width, row, col)
    if set(counts) - {BLACK, WHITE}:
        raise RuntimeError(f"{label}: unexpected colors {counts}")
    if counts.get(BLACK, 0) == 0 or counts.get(WHITE, 0) == 0:
        raise RuntimeError(f"{label}: missing glyph pixels {counts}")

try:
    pos = wait_marker(b"katana:/> ", timeout_s)
    if pos < 0:
        finish(1, "query: initial prompt timeout")
    time.sleep(0.2)

    send = b"run /bin/queryprobe\n"
    cmd_start = len(buf)
    proc.stdin.write(send)
    proc.stdin.flush()
    status = b"run: exit status 0\nkatana:/> "
    end = wait_marker(status, timeout_s, cmd_start)
    if end < 0:
        finish(1, "query: probe timeout")
    time.sleep(0.3)

    data = bytes(buf)
    echo = data.find(send, 0)
    if echo < 0:
        finish(1, "query: command echo missing")
    stream_start = echo + len(send)
    status_start = data.find(status, stream_start)
    if status_start < 0:
        finish(1, "query: status marker missing")
    got_stream = data[stream_start:status_start]
    if got_stream != EXPECTED_STREAM:
        finish(1, "query: raw COM1 stream mismatch got_len=" +
               str(len(got_stream)) + " want_len=" + str(len(EXPECTED_STREAM)))

    mon = QemuMonitor(sock_path, connect_timeout=5.0)
    try:
        mon.screendump(shot_path)
        time.sleep(0.2)
    finally:
        mon.close()
    width, height, pixels = ppm_data(shot_path)
    if width < 640 or height < 480:
        finish(1, "query: screendump geometry mismatch")
    check_blank(pixels, width, height, 0, 0, "query leaked at row0")
    check_blank(pixels, width, height, 1, 0, "query leaked at row1")
    check_glyph(pixels, width, height, 2, 0, "marker row2 col0 Q")
    check_glyph(pixels, width, height, 2, 1, "marker row2 col1 U")
    check_glyph(pixels, width, height, 2, 5, "marker row2 col5 colon")
    check_blank(pixels, width, height, 2, 6, "marker row2 col6 space")
    check_glyph(pixels, width, height, 2, 7, "marker row2 col7 r")
finally:
    if 'mon' in locals():
        try:
            mon.close()
        except Exception:
            pass

data = bytes(buf)
if data.count(b"KATANA: BOOT OK") != 1:
    finish(1, "query: BOOT OK count != 1")
if re.search(rb"KATANA: (PANIC|BOOT FAIL|CONSOLE FAIL|PAGING FAIL|SHELL FAIL|TTY FAIL|JOB FAIL|EXC|IRQ )", data):
    finish(1, "query: unexpected failure diagnostic")
if data.count(b"QUERY: replies ok\n") != 1:
    finish(1, "query: marker count != 1")
if b"QUERY: probe bad step" in data:
    finish(1, "query: queryprobe reported a failed check")
finish(0)
PY
    then
        ok "live: /bin/queryprobe raw stream, DSR/CPR/DA replies, input modes, blank cells ($out)"
    else
        bad "live: terminal query-reply/input-mode integration failed"
        tail -n 120 "$out" >&2 || true
    fi
fi

if (( fail == 0 )); then
    echo "query: all variants passed"
else
    echo "query: FAILED"
fi
exit "$fail"
