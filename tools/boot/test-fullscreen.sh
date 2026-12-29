#!/usr/bin/env bash
# Build and boot /bin/fullprobe through the normal shell, asserting the exact
# raw COM1 escape stream and framebuffer cells via QEMU monitor screendump.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_FULLSCREEN_TIMEOUT:-180}"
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
    out="build/serial-fullscreen.bin"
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
sock_path = os.path.abspath("build/fullscreen-monitor.sock")
shot_path = os.path.abspath("build/fullscreen-shot.ppm")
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
    b"\x1b[1;1HAAAA\x1b[2;1HBBBB\x1b[3;1HCCCC\x1b[4;1HDDDD",
    b"\x1b[2;4r\x1b[4;1H\n",
    b"\x1b[r",
    b"\x1b[5;1HABCDE\x1b[5;2H\x1b[2P",
    b"\x1b[6;1HABCDE\x1b[6;2H\x1b[2@",
    b"\x1b[7;1HABCDE\x1b[7;2H\x1b[2X",
    b"\x1b[8;1HAAAA\x1b[9;1HBBBB\x1b[10;1HCCCC\x1b[11;1HDDDD",
    b"\x1b[9;11r\x1b[9;1H\x1b[L\x1b[9;1H\x1b[M",
    b"\x1b[r",
    b"\x1b[12;1HU1\x1b[13;1HU2\x1b[14;1HU3",
    b"\x1b[13;14r\x1b[S\x1b[T",
    b"\x1b[r",
    b"\x1b[16;1HMAIN",
    b"\x1b[17;5H\x1b[31m",
    b"\x1b[?1049h",
    b"\x1b[0;32mALT",
    b"\x1b[?1049l",
    b"R",
    b"\x1b[0m",
    b"\x1b[18;1HFULL: fullscreen ok\n",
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
RED = (170, 0, 0)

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

def check_red(pixels, width, height, row, col, label):
    counts = cell_colors(pixels, width, row, col)
    if set(counts) - {BLACK, RED}:
        raise RuntimeError(f"{label}: unexpected colors {counts}")
    if counts.get(BLACK, 0) == 0 or counts.get(RED, 0) == 0:
        raise RuntimeError(f"{label}: missing red glyph pixels {counts}")

def check_same(pixels, width, a, b, label):
    if cell_pixels(pixels, width, a[0], a[1]) != cell_pixels(pixels, width, b[0], b[1]):
        raise RuntimeError(f"{label}: cells {a} and {b} differ")

try:
    pos = wait_marker(b"katana:/> ", timeout_s)
    if pos < 0:
        finish(1, "fullscreen: initial prompt timeout")
    time.sleep(0.2)

    send = b"run /bin/fullprobe\n"
    cmd_end = len(buf)
    proc.stdin.write(send)
    proc.stdin.flush()
    status = b"run: exit status 0\nkatana:/> "
    end = wait_marker(status, timeout_s, cmd_end)
    if end < 0:
        finish(1, "fullscreen: probe timeout")
    time.sleep(0.3)

    data = bytes(buf)
    echo = data.find(b"run /bin/fullprobe\n", 0)
    if echo < 0:
        finish(1, "fullscreen: command echo missing")
    stream_start = echo + len(send)
    status_start = data.find(status, stream_start)
    if status_start < 0:
        finish(1, "fullscreen: status marker missing")
    got_stream = data[stream_start:status_start]
    if got_stream != EXPECTED_STREAM:
        finish(1, "fullscreen: raw COM1 stream mismatch got_len=" +
               str(len(got_stream)) + " want_len=" + str(len(EXPECTED_STREAM)))

    mon = QemuMonitor(sock_path, connect_timeout=5.0)
    try:
        mon.screendump(shot_path)
        time.sleep(0.2)
    finally:
        mon.close()
    width, height, pixels = ppm_data(shot_path)
    if width < 640 or height < 480:
        finish(1, "fullscreen: screendump geometry mismatch")

    # Rows 0..3: scroll-region newline moved only rows 2..4.
    check_glyph(pixels, width, height, 0, 0, "region row0 col0 A")
    check_same(pixels, width, (0, 0), (0, 1), "row0 AAAA repeat")
    check_blank(pixels, width, height, 0, 4, "row0 col4 blank")
    check_glyph(pixels, width, height, 1, 0, "region row1 col0 C")
    check_glyph(pixels, width, height, 2, 0, "region row2 col0 D")
    check_blank(pixels, width, height, 3, 0, "region row3 blank")

    # Row 4: DCH removed B/C leaving A D E and blanks.
    check_glyph(pixels, width, height, 4, 0, "DCH row col0 A")
    check_same(pixels, width, (4, 0), (0, 0), "DCH A matches row0 A")
    check_glyph(pixels, width, height, 4, 1, "DCH row col1 D")
    check_same(pixels, width, (4, 1), (2, 0), "DCH D matches row2 D")
    check_glyph(pixels, width, height, 4, 2, "DCH row col2 E")
    check_blank(pixels, width, height, 4, 3, "DCH row col3 blank")
    check_blank(pixels, width, height, 4, 4, "DCH row col4 blank")

    # Row 5: ICH inserted two blanks before B C D E.
    check_glyph(pixels, width, height, 5, 0, "ICH row col0 A")
    check_blank(pixels, width, height, 5, 1, "ICH row col1 blank")
    check_blank(pixels, width, height, 5, 2, "ICH row col2 blank")
    check_glyph(pixels, width, height, 5, 3, "ICH row col3 B")
    check_same(pixels, width, (5, 3), (8, 0), "ICH B matches row8 B")
    check_glyph(pixels, width, height, 5, 4, "ICH row col4 C")
    check_same(pixels, width, (5, 4), (9, 0), "ICH C matches row9 C")
    check_glyph(pixels, width, height, 5, 5, "ICH row col5 D")
    check_same(pixels, width, (5, 5), (2, 0), "ICH D matches row2 D")
    check_glyph(pixels, width, height, 5, 6, "ICH row col6 E")
    check_same(pixels, width, (5, 6), (4, 2), "ICH E matches row4 E")
    check_blank(pixels, width, height, 5, 7, "ICH row col7 blank")

    # Row 6: ECH erased B/C leaving A blanks D E.
    check_glyph(pixels, width, height, 6, 0, "ECH row col0 A")
    check_blank(pixels, width, height, 6, 1, "ECH row col1 blank")
    check_blank(pixels, width, height, 6, 2, "ECH row col2 blank")
    check_glyph(pixels, width, height, 6, 3, "ECH row col3 D")
    check_glyph(pixels, width, height, 6, 4, "ECH row col4 E")
    check_blank(pixels, width, height, 6, 5, "ECH row col5 blank")

    # Rows 7..10: IL/DL inside rows 9..11 with row 8 outside the region.
    check_glyph(pixels, width, height, 7, 0, "IL/DL row7 col0 A")
    check_glyph(pixels, width, height, 8, 0, "IL/DL row8 col0 B")
    check_same(pixels, width, (8, 0), (8, 3), "row8 BBBB repeat")
    check_glyph(pixels, width, height, 9, 0, "IL/DL row9 col0 C")
    check_blank(pixels, width, height, 10, 0, "IL/DL row10 blank")

    # Rows 11..13: SU/SD inside rows 13..14, row 12 outside.
    check_glyph(pixels, width, height, 11, 0, "SU/SD row11 col0 U")
    check_glyph(pixels, width, height, 11, 1, "SU/SD row11 col1 1")
    check_blank(pixels, width, height, 12, 0, "SU/SD row12 blank")
    check_glyph(pixels, width, height, 13, 0, "SU/SD row13 col0 U")
    check_same(pixels, width, (13, 0), (11, 0), "SU/SD U matches row11 U")
    check_glyph(pixels, width, height, 13, 1, "SU/SD row13 col1 3")

    # Rows 15..16: alt screen left main screen, cursor, and red attr intact.
    check_glyph(pixels, width, height, 15, 0, "alt restore row15 col0 M")
    check_glyph(pixels, width, height, 15, 1, "alt restore row15 col1 A")
    check_same(pixels, width, (15, 1), (0, 0), "alt restore A matches row0 A")
    check_glyph(pixels, width, height, 15, 2, "alt restore row15 col2 I")
    check_glyph(pixels, width, height, 15, 3, "alt restore row15 col3 N")
    check_blank(pixels, width, height, 15, 4, "alt restore row15 col4 blank")
    check_blank(pixels, width, height, 16, 0, "alt restore row16 col0 blank")
    check_red(pixels, width, height, 16, 4, "alt restore red R")

    # Row 17: final marker and blank space in the marker string.
    check_glyph(pixels, width, height, 17, 0, "marker row17 col0 F")
    check_glyph(pixels, width, height, 17, 4, "marker row17 col4 colon")
    check_blank(pixels, width, height, 17, 5, "marker row17 col5 space")
    check_glyph(pixels, width, height, 17, 6, "marker row17 col6 f")
finally:
    if 'mon' in locals():
        try:
            mon.close()
        except Exception:
            pass

data = bytes(buf)
if data.count(b"KATANA: BOOT OK") != 1:
    finish(1, "fullscreen: BOOT OK count != 1")
if re.search(rb"KATANA: (PANIC|BOOT FAIL|CONSOLE FAIL|PAGING FAIL|SHELL FAIL|TTY FAIL|JOB FAIL|EXC|IRQ )", data):
    finish(1, "fullscreen: unexpected failure diagnostic")
if b"FULL: fullscreen ok\n" not in data:
    finish(1, "fullscreen: missing probe marker")
finish(0)
PY
    then
        ok "live: /bin/fullprobe raw stream, alt screen, scroll region, ICH/DCH/ECH/IL/DL/SU/SD ($out)"
    else
        bad "live: full-screen terminal operations failed"
        tail -n 120 "$out" >&2 || true
    fi
fi

if (( fail == 0 )); then
    echo "fullscreen: all variants passed"
else
    echo "fullscreen: FAILED"
fi
exit "$fail"
