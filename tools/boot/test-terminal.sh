#!/usr/bin/env bash
# Build and boot keyboard/terminal self-tests: scan-code model, live PS/2
# keyboard IRQ injection via QEMU monitor, and the normal framebuffer shell
# driven by PS/2 keys while COM1 remains usable.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_TERMINAL_TIMEOUT:-180}"
cleanup_build() {
    just build >/dev/null 2>&1 || true
}
trap cleanup_build EXIT

fail=0
ok()  { printf '  ok    %s\n' "$*"; }
bad() { printf '  FAIL  %s\n' "$*"; fail=1; }

run_boot() { # output marker
    local out="$1" marker="$2"
    : > "$out"
    tools/boot/run-qemu.sh </dev/null >"$out" 2>&1 &
    local qemu_pid=$!
    local deadline=$(( SECONDS + timeout_s ))
    local found=0
    while (( SECONDS < deadline )); do
        if grep -aqF "$marker" "$out"; then
            found=1
            break
        fi
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|KEYBOARD FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
            break
        fi
        if ! kill -0 "$qemu_pid" 2>/dev/null; then
            break
        fi
        sleep 0.2
    done
    sleep 0.3
    local alive=0
    kill -0 "$qemu_pid" 2>/dev/null && alive=1
    kill "$qemu_pid" 2>/dev/null || true
    wait "$qemu_pid" 2>/dev/null || true
    echo "$found $alive"
}

# 1. Pure scan-code/ring model.
if ! KATANA_NIM_DEFINES="-d:KatanaKeyboardTest=0" just build >/dev/null 2>&1; then
    bad "model: build failed"
else
    out="build/serial-terminal-model.bin"
    read -r found alive <<<"$(run_boot "$out" 'KATANA: KEYBOARD OK')"
    if (( ! found )); then
        bad "model: missing KATANA: KEYBOARD OK"
        tail -n 60 "$out" >&2 || true
    elif (( ! alive )); then
        bad "model: QEMU exited instead of halt loop"
    elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|KEYBOARD FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
        bad "model: unexpected failure diagnostic"
        tail -n 60 "$out" >&2 || true
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model: BOOT OK count != 1"
    elif [[ "$(grep -aoF 'KATANA: KEYBOARD OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model: KEYBOARD OK count != 1"
    elif [[ "$(grep -aoF 'KEYBOARD: model ok' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model: model ok count != 1"
    else
        ok "model: scan-code and mixed input ring checks ($out)"
    fi
fi

# 2. Live PS/2 keyboard hardware/IRQ injection.
if ! KATANA_NIM_DEFINES="-d:KatanaKeyboardTest=2" just build >/dev/null 2>&1; then
    bad "live: build failed"
else
    out="build/serial-terminal-keyboard.bin"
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
sock_path = os.path.abspath("build/kbd-monitor.sock")
try:
    os.unlink(sock_path)
except FileNotFoundError:
    pass
env = dict(os.environ)
env["KATANA_QEMU_MONITOR"] = f"unix:{sock_path},server=on,wait=off"
proc = subprocess.Popen(
    ["tools/boot/run-qemu.sh"],
    stdin=subprocess.DEVNULL,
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

def wait_for(marker, timeout):
    deadline = time.time() + timeout
    while time.time() < deadline:
        idx = bytes(buf).find(marker)
        if idx >= 0:
            return True
        if not pump(deadline):
            break
    return False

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
    try:
        os.unlink(sock_path)
    except FileNotFoundError:
        pass
    raise SystemExit(code)

try:
    if not wait_for(b"KB: READY", timeout_s):
        finish(1, "live: KB READY timeout")
    mon = QemuMonitor(sock_path, connect_timeout=5.0)
    try:
        for key in ["h", "e", "l", "l", "o", "ret"]:
            mon.sendkey(key, 5)
            time.sleep(0.03)
    finally:
        mon.close()
    if not wait_for(b"KATANA: KEYBOARD OK", 15.0):
        finish(1, "live: missing KATANA: KEYBOARD OK")
    time.sleep(0.2)
except Exception as exc:
    finish(1, f"live: exception: {exc}")

data = bytes(buf)
if data.count(b"KATANA: BOOT OK") != 1:
    finish(1, "live: BOOT OK count != 1")
if data.count(b"KATANA: KEYBOARD OK") != 1:
    finish(1, "live: KEYBOARD OK count != 1")
if re.search(rb"KATANA: (PANIC|BOOT FAIL|KEYBOARD FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )", data):
    finish(1, "live: unexpected failure diagnostic")
if data.count(b"KB: rx=hello\n") != 1:
    finish(1, "live: received key line mismatch")
if not re.search(rb"KB: audit ready=1 irqs=[1-9][0-9]* bytes=6 scancodes=[1-9][0-9]* drops=0 gsi=1 vector=[0-9]+\n", data):
    finish(1, "live: keyboard audit line mismatch")
finish(0)
PY
    then
        ok "live: PS/2 i8042 IRQ/GSI and ring delivery checks ($out)"
    else
        bad "live: hardware/injection test failed"
        tail -n 80 "$out" >&2 || true
    fi
fi

# 3. Normal-boot framebuffer shell driven by PS/2 keys and COM1, with
#    screendump checks for cursor/Backspace and serial mirroring.
if ! just build >/dev/null 2>&1; then
    bad "terminal: build failed"
else
    out="build/serial-terminal-shell.bin"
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
sock_path = os.path.abspath("build/term-monitor.sock")
shots = {
    "initial": os.path.abspath("build/terminal-initial.ppm"),
    "base": os.path.abspath("build/terminal-echo-base.ppm"),
    "typed": os.path.abspath("build/terminal-echo-typed.ppm"),
    "erased": os.path.abspath("build/terminal-echo-erased.ppm"),
    "output": os.path.abspath("build/terminal-echo-output.ppm"),
    "clear": os.path.abspath("build/terminal-clear.ppm"),
    "termprobe": os.path.abspath("build/terminal-termprobe.ppm"),
}
for p in [sock_path, *shots.values()]:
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

def wait_marker_count(marker, count, timeout, start=0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if bytes(buf).count(marker, start) >= count:
            return len(buf)
        if not pump(deadline):
            break
    return -1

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
    nonblack = 0
    for i in range(0, len(pixels), 3):
        if pixels[i] or pixels[i + 1] or pixels[i + 2]:
            nonblack += 1
    return data, width, height, nonblack, pixels

PALETTE = {
    "black": (0, 0, 0),
    "red": (170, 0, 0),
    "green": (0, 170, 0),
    "yellow": (170, 85, 0),
    "blue": (0, 0, 170),
    "magenta": (170, 0, 170),
    "cyan": (0, 170, 170),
    "white": (255, 255, 255),
    "bright_red": (255, 85, 85),
}

def cell_color_counts(pixels, width, row, col):
    counts = {}
    for y in range(row * 16, row * 16 + 16):
        for x in range(col * 8, col * 8 + 8):
            off = (y * width + x) * 3
            rgb = (pixels[off], pixels[off + 1], pixels[off + 2])
            counts[rgb] = counts.get(rgb, 0) + 1
    return counts

def check_cell(pixels, width, height, row, col, allowed, required=(),
               majority=None, label=""):
    if (col + 1) * 8 > width or (row + 1) * 16 > height:
        raise RuntimeError(f"{label}: cell outside screenshot")
    counts = cell_color_counts(pixels, width, row, col)
    allowed_set = set(allowed)
    if set(counts) - allowed_set:
        raise RuntimeError(f"{label}: unexpected cell colors {counts}")
    for rgb in required:
        if counts.get(rgb, 0) == 0:
            raise RuntimeError(f"{label}: missing color {rgb} in {counts}")
    if majority is not None:
        total = sum(counts.values())
        if counts.get(majority, 0) <= total // 2:
            raise RuntimeError(f"{label}: color {majority} is not majority: {counts}")

EXPECTED_TERM_STREAM = b"".join([
    b"\x1b",
    b"[2J\x1b[H",
    b"\x1b[0;31m",
    b"R",
    b"\x1b[1;3H",
    b"\x1b[0;1",
    b";31m",
    b"B",
    b"\x1b[1;5H\x1b[0;44m ",
    b"\x1b[2;2H\x1b[0;32mG",
    b"\x1b[2;5H\x1b[0;7;33mY",
    b"\x1b[3;1H\x1b[0;33m",
    b"JUNK",
    b"\x1b[3;3H\x1b[0m\x1b[0K",
    b"\x1b[4;1H\x1b[0;35m\x1b7\x1b[1;1H\x1b[0m\x1b8S",
    b"\x1b[5;1H\x1b[0m",
    b"\x1b[" + b"9" * 40 + b"x",
    b"\x1b[5z\x1b]0;title\x07",
    b"\x1b[0;36mM",
    b"\x1b[?25l\x1b[?25h",
    b"\x1b[6;1H\x1b[0mTERM: ansi ok\n",
])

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
    for p in [sock_path, *shots.values()]:
        try:
            os.unlink(p)
        except FileNotFoundError:
            pass
    raise SystemExit(code)

try:
    pos = wait_marker(b"katana:/> ", timeout_s)
    if pos < 0:
        finish(1, "terminal: initial prompt timeout")

    mon = QemuMonitor(sock_path, connect_timeout=5.0)
    try:
        time.sleep(0.2)
        mon.screendump(shots["initial"])
        time.sleep(0.1)

        # COM1 remains usable alongside the keyboard.
        try:
            proc.stdin.write(b"pwd\n")
            proc.stdin.flush()
        except BrokenPipeError:
            finish(1, "terminal: COM1 stdin closed")
        pos = wait_marker(b"pwd\n/\nkatana:/> ", 10.0, pos)
        if pos < 0:
            finish(1, "terminal: COM1 pwd transcript mismatch")

        def keys(seq, settle=0.2):
            for key in seq:
                mon.sendkey(key, 5)
                time.sleep(0.03)
            time.sleep(settle)

        # Type "echo ", then "xxxxxx", then erase all six with Backspace.
        keys(["e", "c", "h", "o", "spc"], settle=0.1)
        pos = wait_marker(b"echo ", 5.0, pos)
        if pos < 0:
            finish(1, "terminal: keyboard echo prefix missing from COM1")
        mon.screendump(shots["base"])
        time.sleep(0.1)
        keys(["x"] * 6, settle=0.1)
        pos = wait_marker(b"xxxxxx", 5.0, pos)
        if pos < 0:
            finish(1, "terminal: keyboard x echo missing from COM1")
        mon.screendump(shots["typed"])
        time.sleep(0.1)
        bksp_start = len(buf)
        keys(["backspace"] * 6, settle=0.1)
        if wait_marker_count(b"\x08", 12, 5.0, bksp_start) < 0:
            finish(1, "terminal: Backspace bytes not mirrored to COM1")
        pos = len(buf)

        # Backspace must restore the exact framebuffer/cursor image.
        mon.screendump(shots["erased"])
        time.sleep(0.1)
        base_bytes, w, h, base_nz, _ = ppm_data(shots["base"])
        typed_bytes, tw, th, typed_nz, _ = ppm_data(shots["typed"])
        erased_bytes, ew, eh, erased_nz, _ = ppm_data(shots["erased"])
        if (w, h) != (tw, th) or (w, h) != (ew, eh) or w < 640 or h < 480:
            finish(1, "terminal: unexpected screendump geometry")
        if base_bytes == typed_bytes:
            finish(1, "terminal: typed text did not change framebuffer")
        if typed_nz <= base_nz:
            finish(1, "terminal: typed text did not add visible pixels")
        if erased_bytes != base_bytes:
            finish(1, "terminal: Backspace did not restore exact framebuffer")

        # Finish the command and verify output + new prompt on serial/screen.
        serial_pos = len(buf)
        keys(["o", "k", "ret"], settle=0.1)
        pos = wait_marker(b"ok\nok\nkatana:/> ", 10.0, serial_pos)
        if pos < 0:
            finish(1, "terminal: echo ok transcript mismatch")
        time.sleep(0.2)
        mon.screendump(shots["output"])
        time.sleep(0.1)
        _, ow, oh, output_nz, _ = ppm_data(shots["output"])
        if (ow, oh) != (w, h) or output_nz <= base_nz:
            finish(1, "terminal: command output not visible on framebuffer")

        # Shifted symbol keys map through the PS/2 scancode model.
        serial_pos = len(buf)
        keys(["e", "c", "h", "o", "spc", "shift-a", "shift-1", "ret"],
             settle=0.1)
        pos = wait_marker(b"echo A!\nA!\nkatana:/> ", 10.0, serial_pos)
        if pos < 0:
            finish(1, "terminal: shifted key transcript mismatch")
        time.sleep(0.1)

        # The shell clear builtin emits ESC[2J ESC[H; serial mirrors raw bytes
        # and the framebuffer returns to the exact initial prompt image.
        serial_pos = len(buf)
        keys(["c", "l", "e", "a", "r", "ret"], settle=0.1)
        pos = wait_marker(b"clear\n\x1b[2J\x1b[Hkatana:/> ", 10.0,
                          serial_pos)
        if pos < 0:
            finish(1, "terminal: clear transcript/escape mismatch")
        if bytes(buf).count(b"\x1b[2J\x1b[H") != 1:
            finish(1, "terminal: clear escape count != 1 before termprobe")
        time.sleep(0.2)
        mon.screendump(shots["clear"])
        time.sleep(0.1)
        initial_bytes, iw, ih, initial_nz, _ = ppm_data(shots["initial"])
        clear_bytes, cw, ch, clear_nz, _ = ppm_data(shots["clear"])
        if (iw, ih) != (cw, ch):
            finish(1, "terminal: clear screendump geometry changed")
        if clear_bytes != initial_bytes:
            finish(1, "terminal: clear did not restore initial screen")

        # Run the ANSI fixture through the shell; the mirror must receive the
        # exact split-write escape stream and the framebuffer must show the
        # expected palette/attribute cells without leaked sequence glyphs.
        serial_pos = len(buf)
        try:
            proc.stdin.write(b"run /bin/termprobe\n")
            proc.stdin.flush()
        except BrokenPipeError:
            finish(1, "terminal: COM1 termprobe stdin closed")
        pos = wait_marker(b"TERM: ansi ok\nrun: exit status 0\nkatana:/> ",
                          10.0, serial_pos)
        if pos < 0:
            finish(1, "terminal: termprobe transcript mismatch")
        time.sleep(0.2)
        mon.screendump(shots["termprobe"])
        time.sleep(0.1)

        if bytes(buf).count(EXPECTED_TERM_STREAM) != 1:
            finish(1, "terminal: raw termprobe ANSI stream mismatch")
        if bytes(buf).count(b"TERM: ansi ok\n") != 1:
            finish(1, "terminal: termprobe marker count != 1")

        _, pw, ph, _, pixels = ppm_data(shots["termprobe"])
        if (pw, ph) != (iw, ih) or pw < 640 or ph < 480:
            finish(1, "terminal: termprobe screendump geometry mismatch")
        black = PALETTE["black"]
        red = PALETTE["red"]
        green = PALETTE["green"]
        yellow = PALETTE["yellow"]
        blue = PALETTE["blue"]
        magenta = PALETTE["magenta"]
        cyan = PALETTE["cyan"]
        white = PALETTE["white"]
        bright_red = PALETTE["bright_red"]
        check_cell(pixels, pw, ph, 0, 0, [black, red], [red, black],
                   label="termprobe red R")
        check_cell(pixels, pw, ph, 0, 2, [black, bright_red],
                   [bright_red, black], label="termprobe bold bright-red B")
        check_cell(pixels, pw, ph, 0, 4, [blue], [blue],
                   majority=blue, label="termprobe blue background")
        check_cell(pixels, pw, ph, 1, 1, [black, green], [green, black],
                   label="termprobe green G")
        check_cell(pixels, pw, ph, 1, 4, [black, yellow],
                   [yellow, black], majority=yellow,
                   label="termprobe reverse yellow Y")
        check_cell(pixels, pw, ph, 2, 0, [black, yellow], [yellow, black],
                   label="termprobe J before EL0")
        check_cell(pixels, pw, ph, 2, 2, [black], [black],
                   label="termprobe EL0 erased cell")
        check_cell(pixels, pw, ph, 3, 0, [black, magenta],
                   [magenta, black], label="termprobe restored magenta S")
        check_cell(pixels, pw, ph, 4, 0, [black, cyan], [cyan, black],
                   label="termprobe malformed-recovery cyan M")
        check_cell(pixels, pw, ph, 4, 1, [black], [black],
                   label="termprobe leaked glyph after malformed sequence")
        check_cell(pixels, pw, ph, 5, 0, [black, white], [white, black],
                   label="termprobe marker T")
    finally:
        mon.close()
except SystemExit:
    raise
except Exception as exc:
    finish(1, f"terminal: exception: {exc}")

data = bytes(buf)
if data.count(b"KATANA: BOOT OK") != 1:
    finish(1, "terminal: BOOT OK count != 1")
if re.search(rb"KATANA: (PANIC|BOOT FAIL|SHELL FAIL|KEYBOARD FAIL|EXC|IRQ )", data):
    finish(1, "terminal: unexpected failure diagnostic")
finish(0)
PY
    then
        ok "terminal: PS/2 shell, COM1 mix, cursor/Backspace screendumps ($out)"
    else
        bad "terminal: integrated screen shell test failed"
        tail -n 100 "$out" >&2 || true
    fi
fi

if (( fail == 0 )); then
    echo "terminal: all variants passed"
else
    echo "terminal: FAILED"
fi
exit "$fail"
