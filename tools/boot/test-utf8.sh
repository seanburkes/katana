#!/usr/bin/env bash
# Build and boot /bin/utf8probe through the normal shell, asserting the exact
# raw COM1 UTF-8 byte stream and framebuffer cells with QEMU monitor screendump.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_UTF8_TIMEOUT:-180}"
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
    out="build/serial-utf8.bin"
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
sock_path = os.path.abspath("build/utf8-monitor.sock")
shot_path = os.path.abspath("build/utf8-shot.ppm")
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
    b"\x1b[2J\x1b[H\x1b[?25l",
    b"A\xc3\xa9B\n",
    b"e\xcc\x81Z\n",
    b"\xe4\xb8\xadB\n",
    b"\xf0\x9f\x98\x80C\n",
    b"\xef\xbc\xa1D\n",
    b"\x80X\n",
    b"\xe2\x82\x1b[8;1HF\n",
    b"\x1b[9;1HUTF8: wide ok\n",
    b"\x1b[?25h",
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

def cell_pixels(pixels, width, row, col):
    out = bytearray()
    for y in range(row * 16, row * 16 + 16):
        off = (y * width + col * 8) * 3
        out.extend(pixels[off:off + 8 * 3])
    return bytes(out)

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

def check_same(pixels, width, a, b, label):
    if cell_pixels(pixels, width, a[0], a[1]) != cell_pixels(pixels, width, b[0], b[1]):
        raise RuntimeError(f"{label}: cells {a} and {b} differ")

def check_wide_box(pixels, width, height, row, col, label):
    if (col + 2) * 8 > width or (row + 1) * 16 > height:
        raise RuntimeError(f"{label}: wide box outside screenshot")
    for y in range(16):
        for x in range(16):
            off = ((row * 16 + y) * width + (col * 8 + x)) * 3
            rgb = (pixels[off], pixels[off + 1], pixels[off + 2])
            border = y == 0 or y == 15 or x == 0 or x == 15
            want = WHITE if border else BLACK
            if rgb != want:
                raise RuntimeError(
                    f"{label}: wide box pixel ({x},{y}) got {rgb} want {want}")

try:
    pos = wait_marker(b"katana:/> ", timeout_s)
    if pos < 0:
        finish(1, "utf8: initial prompt timeout")
    time.sleep(0.2)

    send = b"run /bin/utf8probe\n"
    cmd_start = len(buf)
    proc.stdin.write(send)
    proc.stdin.flush()
    status = b"run: exit status 0\nkatana:/> "
    end = wait_marker(status, timeout_s, cmd_start)
    if end < 0:
        finish(1, "utf8: probe timeout")
    time.sleep(0.3)

    data = bytes(buf)
    echo = data.find(send, 0)
    if echo < 0:
        finish(1, "utf8: command echo missing")
    stream_start = echo + len(send)
    status_start = data.find(status, stream_start)
    if status_start < 0:
        finish(1, "utf8: status marker missing")
    got_stream = data[stream_start:status_start]
    if got_stream != EXPECTED_STREAM:
        finish(1, "utf8: raw COM1 stream mismatch got_len=" +
               str(len(got_stream)) + " want_len=" + str(len(EXPECTED_STREAM)))

    mon = QemuMonitor(sock_path, connect_timeout=5.0)
    try:
        mon.screendump(shot_path)
        time.sleep(0.2)
    finally:
        mon.close()
    width, height, pixels = ppm_data(shot_path)
    if width < 640 or height < 480:
        finish(1, "utf8: screendump geometry mismatch")

    # Row 0: A, ? fallback for Latin-1, B, blank.
    check_glyph(pixels, width, height, 0, 0, "row0 col0 A")
    check_glyph(pixels, width, height, 0, 1, "row0 col1 fallback")
    check_glyph(pixels, width, height, 0, 2, "row0 col2 B")
    check_blank(pixels, width, height, 0, 3, "row0 col3 blank")

    # Row 1: combining mark did not advance past e; Z directly follows.
    check_glyph(pixels, width, height, 1, 0, "row1 col0 e")
    check_glyph(pixels, width, height, 1, 1, "row1 col1 Z")
    check_blank(pixels, width, height, 1, 2, "row1 col2 blank")

    # Rows 2..4: CJK, emoji, and fullwidth each occupy a 2-cell box + ASCII.
    for row, ascii_ch, label in [(2, "B", "CJK"), (3, "C", "emoji"),
                                 (4, "D", "fullwidth")]:
        check_wide_box(pixels, width, height, row, 0, label)
        check_glyph(pixels, width, height, row, 2, f"{label} marker")
        check_blank(pixels, width, height, row, 3, f"{label} blank")

    # Row 5: lone continuation replacement ? matches the narrow fallback.
    check_glyph(pixels, width, height, 5, 0, "row5 col0 replacement")
    check_same(pixels, width, (5, 0), (0, 1),
               "replacement matches narrow fallback")
    check_glyph(pixels, width, height, 5, 1, "row5 col1 X")

    # Row 6: truncated sequence replacement; row 7: ESC-homed F.
    check_glyph(pixels, width, height, 6, 0, "row6 col0 truncated replacement")
    check_same(pixels, width, (6, 0), (0, 1),
               "truncated replacement matches narrow fallback")
    check_blank(pixels, width, height, 6, 1, "row6 col1 blank")
    check_glyph(pixels, width, height, 7, 0, "row7 col0 F")
    check_blank(pixels, width, height, 7, 1, "row7 col1 blank")

    # Row 8: marker line.
    check_glyph(pixels, width, height, 8, 0, "marker row8 col0 U")
    check_glyph(pixels, width, height, 8, 4, "marker row8 col4 colon")
    check_blank(pixels, width, height, 8, 5, "marker row8 col5 space")
    check_glyph(pixels, width, height, 8, 6, "marker row8 col6 w")
finally:
    if 'mon' in locals():
        try:
            mon.close()
        except Exception:
            pass

data = bytes(buf)
if data.count(b"KATANA: BOOT OK") != 1:
    finish(1, "utf8: BOOT OK count != 1")
if re.search(rb"KATANA: (PANIC|BOOT FAIL|CONSOLE FAIL|PAGING FAIL|SHELL FAIL|TTY FAIL|JOB FAIL|EXC|IRQ )", data):
    finish(1, "utf8: unexpected failure diagnostic")
if data.count(b"UTF8: wide ok\n") != 1:
    finish(1, "utf8: marker count != 1")
finish(0)
PY
    then
        ok "live: /bin/utf8probe raw UTF-8 stream, fallback/wide/combining cells ($out)"
    else
        bad "live: UTF-8 and wide-character integration failed"
        tail -n 120 "$out" >&2 || true
    fi
fi

if (( fail == 0 )); then
    echo "utf8: all variants passed"
else
    echo "utf8: FAILED"
fi
exit "$fail"
