#!/usr/bin/env bash
# Build and boot pipe/fcntl/O_CLOEXEC model + /bin/pipeprobe fixture tests and a
# live shell run checking < input redirection and | pipelines.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_PIPE_TIMEOUT:-180}"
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
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|PIPE FAIL|FD FAIL|SHELL FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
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

# 1. Pipes/fcntl/O_CLOEXEC model + /bin/pipeprobe fixture.
if ! KATANA_NIM_DEFINES="-d:KatanaPipeTest=1" just build >/dev/null 2>&1; then
    bad "model: build failed"
else
    out="build/serial-pipe-model.bin"
    read -r found alive <<<"$(run_boot "$out" 'KATANA: PIPE OK')"
    if (( ! found )); then
        bad "model: missing KATANA: PIPE OK"
        tail -n 100 "$out" >&2 || true
    elif (( ! alive )); then
        bad "model: QEMU exited instead of halt loop"
    elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|PIPE FAIL|FD FAIL|SHELL FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
        bad "model: unexpected failure diagnostic"
        tail -n 100 "$out" >&2 || true
    elif grep -aqF 'PIPE: probe bad step' "$out"; then
        bad "model: pipeprobe reported a failed check"
        tail -n 100 "$out" >&2 || true
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model: BOOT OK count != 1"
    elif [[ "$(grep -aoF 'KATANA: PIPE OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model: PIPE OK count != 1"
    elif [[ "$(grep -aoF 'PIPE: model ok' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model: model ok count != 1"
    elif [[ "$(grep -aoF 'PIPE: probe ok' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model: probe ok count != 1"
    elif [[ "$(grep -aoF 'PIPE: basic ok' "$out" | wc -l | tr -d ' ')" != "1" ||
            "$(grep -aoF 'PIPE: fcntl ok' "$out" | wc -l | tr -d ' ')" != "1" ||
            "$(grep -aoF 'PIPE: cloexec ok' "$out" | wc -l | tr -d ' ')" != "1" ||
            "$(grep -aoF 'PIPE: blocking ok' "$out" | wc -l | tr -d ' ')" != "1" ||
            "$(grep -aoF 'PIPE: exhaustion ok' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model: missing pipeprobe phase marker"
        tail -n 100 "$out" >&2 || true
    elif ! grep -aqE '^PIPE: summary pipes=[1-9][0-9]* pipeReads=[1-9][0-9]* pipeWrites=[1-9][0-9]* pipeFaults=[1-9][0-9]* fcntls=[1-9][0-9]* fcntlFaults=[1-9][0-9]*$' "$out"; then
        bad "model: summary mismatch"
        grep -aoE 'PIPE: summary .*' "$out" >&2 || true
    else
        ok "model: pipe rings, fcntl/flags, blocking, cloexec, fork, pipeprobe ($out)"
    fi
fi

# 2. Normal boot shell: < redirection, | pipelines, stage redirection, external
#    commands, error recovery, and clean shutdown.
if ! just build >/dev/null 2>&1; then
    bad "live: build failed"
else
    out="build/serial-pipe-live.bin"
    if python3 - "$out" "$timeout_s" <<'PY'
import os
import re
import select
import subprocess
import sys
import time

out_path = sys.argv[1]
timeout_s = float(sys.argv[2])
proc = subprocess.Popen(
    ["tools/boot/run-qemu.sh"],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.STDOUT,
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

def wait_marker(marker, timeout, start):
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
    raise SystemExit(code)

def send(command):
    try:
        proc.stdin.write(command)
        proc.stdin.flush()
    except BrokenPipeError:
        finish(1, "live: QEMU closed stdin")

pos = wait_marker(b"katana:/> ", timeout_s, 0)
if pos < 0:
    finish(1, "live: initial prompt timeout")
time.sleep(0.2)

steps = [
    (b"mkdir work\n",
     b"mkdir work\nkatana:/> ", 10.0),
    (b"cat < /data/hello.txt\n",
     b"cat < /data/hello.txt\nKATANA initramfs\nkatana:/> ", 10.0),
    (b"cat /data/hello.txt | cat\n",
     b"cat /data/hello.txt | cat\nKATANA initramfs\nkatana:/> ", 10.0),
    (b"echo PIPE_TOKEN | cat\n",
     b"echo PIPE_TOKEN | cat\nPIPE_TOKEN\nkatana:/> ", 10.0),
    (b"cat /data/hello.txt | cat | cat\n",
     b"cat /data/hello.txt | cat | cat\nKATANA initramfs\nkatana:/> ", 10.0),
    (b"cat /data/hello.txt | cat > /work/piped.txt\n",
     b"cat /data/hello.txt | cat > /work/piped.txt\nkatana:/> ", 10.0),
    (b"cat /work/piped.txt\n",
     b"cat /work/piped.txt\nKATANA initramfs\nkatana:/> ", 10.0),
    (b"run /bin/execprobe plain piped | cat\n",
     b"run /bin/execprobe plain piped | cat\n"
     b"EXEC: probe argc=2 argv=plain,piped cwd=/\nkatana:/> ", 15.0),
    (b"run /bin/pipeprobe catstdin < /data/hello.txt\n",
     b"run /bin/pipeprobe catstdin < /data/hello.txt\n"
     b"KATANA initramfs\nrun: exit status 0\nkatana:/> ", 15.0),
    (b"cat < /missing/in\n",
     b"cat < /missing/in\n"
     b"<: no such file or directory: /missing/in (errno 2)\n"
     b"katana:/> ", 10.0),
    (b"echo alive\n",
     b"echo alive\nalive\nkatana:/> ", 10.0),
    (b"exit\n",
     b"exit\nbye\n", 10.0),
]

for command, expected, timeout in steps:
    start = len(buf)
    send(command)
    pos = wait_marker(expected, timeout, start)
    if pos < 0:
        finish(1, "live: transcript mismatch after " + repr(command))

data = bytes(buf)
if data.count(b"KATANA: BOOT OK") != 1:
    finish(1, "live: BOOT OK count != 1")
if re.search(rb"KATANA: (PANIC|BOOT FAIL|PIPE FAIL|FD FAIL|SHELL FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )", data):
    finish(1, "live: unexpected failure diagnostic")
if b"PIPE: probe bad step" in data:
    finish(1, "live: pipeprobe reported a failed check")
finish(0)
PY
    then
        ok "live: shell < redirection, | pipelines, external stages, recovery ($out)"
    else
        bad "live: shell pipeline/input-redirection integration failed"
        tail -n 120 "$out" >&2 || true
    fi
fi

if (( fail == 0 )); then
    echo "pipe: all variants passed"
else
    echo "pipe: FAILED"
fi
exit "$fail"
