#!/usr/bin/env bash
# Build and boot terminal-descriptor model/fixture tests and a live shell run
# checking fd 0/1/2 terminal descriptors, dup/dup2/close, and > redirection.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_FD_TIMEOUT:-180}"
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
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|FD FAIL|SHELL FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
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

# 1. Descriptor-table model + /bin/fdprobe fixture.
if ! KATANA_NIM_DEFINES="-d:KatanaFdTest=1" just build >/dev/null 2>&1; then
    bad "model: build failed"
else
    out="build/serial-fd-model.bin"
    read -r found alive <<<"$(run_boot "$out" 'KATANA: FD OK')"
    if (( ! found )); then
        bad "model: missing KATANA: FD OK"
        tail -n 80 "$out" >&2 || true
    elif (( ! alive )); then
        bad "model: QEMU exited instead of halt loop"
    elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|FD FAIL|SHELL FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
        bad "model: unexpected failure diagnostic"
        tail -n 80 "$out" >&2 || true
    elif grep -aqF 'FD: probe bad step' "$out"; then
        bad "model: fdprobe reported a failed check"
        tail -n 80 "$out" >&2 || true
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model: BOOT OK count != 1"
    elif [[ "$(grep -aoF 'KATANA: FD OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model: FD OK count != 1"
    elif [[ "$(grep -aoF 'FD: model ok' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model: model ok count != 1"
    elif [[ "$(grep -aoF 'FD: probe ok' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model: probe ok count != 1"
    elif ! grep -aqF 'FD: summary dups=4 dup2s=6 dupFaults=3' "$out"; then
        bad "model: summary mismatch"
        grep -aoE 'FD: summary .*' "$out" >&2 || true
    else
        ok "model: descriptor table, dup/dup2, fork/exec audit, fdprobe ($out)"
    fi
fi

# 2. Normal boot shell: redirect builtins and fork+exec child, verify files,
#    COM1 absence, and framebuffer absence below the redirected command line.
if ! just build >/dev/null 2>&1; then
    bad "live: build failed"
else
    out="build/serial-fd-live.bin"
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
sock_path = os.path.abspath("build/fd-monitor.sock")
ppm_path = os.path.abspath("build/fd-redirect.ppm")
for p in [sock_path, ppm_path]:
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

def send(command):
    try:
        proc.stdin.write(command)
        proc.stdin.flush()
    except BrokenPipeError:
        finish(1, "live: QEMU closed stdin")

def wait_marker(marker, timeout, start):
    deadline = time.time() + timeout
    while time.time() < deadline:
        idx = bytes(buf).find(marker, start)
        if idx >= 0:
            return idx + len(marker)
        if not pump(deadline):
            break
    return -1

def ppm_nonblack_below(path, min_row):
    data = open(path, "rb").read()
    if not data.startswith(b"P6"):
        raise RuntimeError("not a binary PPM")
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
        raise RuntimeError("unsupported PPM format")
    width = int(tokens[1])
    height = int(tokens[2])
    pixels = data[-width * height * 3:]
    count = 0
    for y in range(min_row, height):
        row = y * width * 3
        for x in range(width):
            off = row + x * 3
            if pixels[off] or pixels[off + 1] or pixels[off + 2]:
                count += 1
    return width, height, count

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
    for p in [sock_path, ppm_path]:
        try:
            os.unlink(p)
        except FileNotFoundError:
            pass
    raise SystemExit(code)

try:
    pos = wait_marker(b"katana:/> ", timeout_s, 0)
    if pos < 0:
        finish(1, "live: initial prompt timeout")
    time.sleep(0.2)
    mon = QemuMonitor(sock_path, connect_timeout=5.0)
    try:
        serial_pos = len(buf)
        send(b"mkdir work\n")
        if wait_marker(b"mkdir work\nkatana:/> ", 10.0, serial_pos) < 0:
            finish(1, "live: mkdir work transcript mismatch")
        # Clear, then redirect cat's output to a file. The redirected bytes
        # must not appear on COM1 or below row 0/1 on the framebuffer.
        serial_pos = len(buf)
        send(b"clear\n")
        pos = wait_marker(b"clear\n\x1b[2J\x1b[Hkatana:/> ", 10.0, serial_pos)
        if pos < 0:
            finish(1, "live: clear transcript mismatch")

        serial_pos = len(buf)
        send(b"cat /data/hello.txt > /work/fbcheck.txt\n")
        pos = wait_marker(
            b"cat /data/hello.txt > /work/fbcheck.txt\nkatana:/> ",
            10.0, serial_pos)
        if pos < 0:
            finish(1, "live: redirected cat transcript leaked output")
        if b"KATANA initramfs" in bytes(buf)[serial_pos:pos]:
            finish(1, "live: redirected cat output appeared on COM1")
        time.sleep(0.2)
        mon.screendump(ppm_path)
        time.sleep(0.1)
        w, h, nz = ppm_nonblack_below(ppm_path, 32)
        if w < 640 or h < 480:
            finish(1, "live: unexpected framebuffer geometry")
        if nz != 0:
            finish(1, f"live: redirected output/fb pixels below command rows: {nz}")

        # Read the redirected file back; exact content now appears on both.
        serial_pos = len(buf)
        send(b"cat /work/fbcheck.txt\n")
        pos = wait_marker(
            b"cat /work/fbcheck.txt\nKATANA initramfs\nkatana:/> ",
            10.0, serial_pos)
        if pos < 0:
            finish(1, "live: redirected file content mismatch")

        # Builtin echo redirection: no output between command echo and prompt.
        serial_pos = len(buf)
        send(b"echo SECRET_TOKEN > /work/redir.txt\n")
        pos = wait_marker(
            b"echo SECRET_TOKEN > /work/redir.txt\nkatana:/> ",
            10.0, serial_pos)
        if pos < 0:
            finish(1, "live: echo redirection leaked output")
        if b"SECRET_TOKEN" in bytes(buf)[serial_pos:pos].split(b"\n", 1)[1]:
            finish(1, "live: echo redirection output seen on COM1")
        serial_pos = len(buf)
        send(b"cat /work/redir.txt\n")
        pos = wait_marker(
            b"cat /work/redir.txt\nSECRET_TOKEN\nkatana:/> ",
            10.0, serial_pos)
        if pos < 0:
            finish(1, "live: echo redirected file mismatch")

        # External run redirection uses fork + dup2 + exec + wait.
        serial_pos = len(buf)
        send(b"run /bin/execprobe plain redir > /work/execout.txt\n")
        pos = wait_marker(
            b"run /bin/execprobe plain redir > /work/execout.txt\n"
            b"run: exit status 0\nkatana:/> ",
            15.0, serial_pos)
        if pos < 0:
            finish(1, "live: redirected run transcript mismatch")
        if b"EXEC: probe" in bytes(buf)[serial_pos:pos]:
            finish(1, "live: redirected child output appeared on COM1")
        serial_pos = len(buf)
        send(b"cat /work/execout.txt\n")
        pos = wait_marker(
            b"cat /work/execout.txt\n"
            b"EXEC: probe argc=2 argv=plain,redir cwd=/\nkatana:/> ",
            10.0, serial_pos)
        if pos < 0:
            finish(1, "live: redirected exec file mismatch")

        # Error path must report and leave fd 1 usable for the next command.
        serial_pos = len(buf)
        send(b"echo ERR > /missing/out\n")
        pos = wait_marker(
            b"echo ERR > /missing/out\n"
            b">: no such file or directory: /missing/out (errno 2)\n"
            b"katana:/> ", 10.0, serial_pos)
        if pos < 0:
            finish(1, "live: redirection error path mismatch")
        serial_pos = len(buf)
        send(b"echo alive\n")
        pos = wait_marker(b"echo alive\nalive\nkatana:/> ", 10.0, serial_pos)
        if pos < 0:
            finish(1, "live: stdout not restored after redirection error")

        # Full ring-3 descriptor fixture through the shell.
        serial_pos = len(buf)
        send(b"run /bin/fdprobe\n")
        pos = wait_marker(
            b"run /bin/fdprobe\n"
            b"FD: terminal dup ok\n"
            b"FD: redirect ok\n"
            b"FD: fork fds ok\n"
            b"FD: probe ok\n"
            b"run: exit status 0\nkatana:/> ", 20.0, serial_pos)
        if pos < 0:
            finish(1, "live: fdprobe shell transcript mismatch")

        serial_pos = len(buf)
        send(b"exit\n")
        if wait_marker(b"exit\nbye\n", 10.0, serial_pos) < 0:
            finish(1, "live: exit transcript mismatch")
        time.sleep(0.2)
    finally:
        mon.close()
except SystemExit:
    raise
except Exception as exc:
    finish(1, f"live: exception: {exc}")

data = bytes(buf)
if data.count(b"KATANA: BOOT OK") != 1:
    finish(1, "live: BOOT OK count != 1")
if re.search(rb"KATANA: (PANIC|BOOT FAIL|SHELL FAIL|FD FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )", data):
    finish(1, "live: unexpected failure diagnostic")
if data.count(b"FD: probe ok\n") != 1:
    finish(1, "live: fdprobe success marker count != 1")
if b"FD: probe bad step" in data:
    finish(1, "live: fdprobe reported a failed check")
finish(0)
PY
    then
        ok "live: shell > redirection, COM1/framebuffer absence, fdprobe ($out)"
    else
        bad "live: shell redirection or fdprobe integration failed"
        tail -n 100 "$out" >&2 || true
    fi
fi

if (( fail == 0 )); then
    echo "fd: all variants passed"
else
    echo "fd: FAILED"
fi
exit "$fail"
