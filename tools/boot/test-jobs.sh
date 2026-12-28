#!/usr/bin/env bash
# Build and boot sessions/job-control model + /bin/jobprobe tests and a live
# shell run checking background jobs, jobs/fg/bg, Ctrl-Z stop/continue, Ctrl-C
# termination, and foreground process-group isolation.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_JOBS_TIMEOUT:-180}"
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
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|JOB FAIL|TTY FAIL|PIPE FAIL|FD FAIL|SHELL FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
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

# 1. Pure groups/sessions/foreground/stop-continue model + /bin/jobprobe model.
if ! KATANA_NIM_DEFINES="-d:KatanaJobTest=1" just build >/dev/null 2>&1; then
    bad "model: build failed"
else
    out="build/serial-jobs-model.bin"
    read -r found alive <<<"$(run_boot "$out" 'KATANA: JOB OK')"
    if (( ! found )); then
        bad "model: missing KATANA: JOB OK"
        tail -n 100 "$out" >&2 || true
    elif (( ! alive )); then
        bad "model: QEMU exited instead of halt loop"
    elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|JOB FAIL|TTY FAIL|PIPE FAIL|FD FAIL|SHELL FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
        bad "model: unexpected failure diagnostic"
        tail -n 100 "$out" >&2 || true
    elif grep -aqF 'JOB: probe bad step' "$out"; then
        bad "model: jobprobe reported a failed check"
        tail -n 100 "$out" >&2 || true
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model: BOOT OK count != 1"
    elif [[ "$(grep -aoF 'KATANA: JOB OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model: JOB OK count != 1"
    elif [[ "$(grep -aoF 'JOB: groups ok' "$out" | wc -l | tr -d ' ')" != "1" ||
            "$(grep -aoF 'JOB: child continued' "$out" | wc -l | tr -d ' ')" != "1" ||
            "$(grep -aoF 'JOB: stop ok' "$out" | wc -l | tr -d ' ')" != "1" ||
            "$(grep -aoF 'JOB: foreground ok' "$out" | wc -l | tr -d ' ')" != "1" ||
            "$(grep -aoF 'JOB: session ok' "$out" | wc -l | tr -d ' ')" != "1" ||
            "$(grep -aoF 'JOB: model ok' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model: missing jobprobe marker"
        tail -n 100 "$out" >&2 || true
    elif ! grep -aqE '^JOB: summary getpid=[1-9][0-9]* setpgid=[1-9][0-9]* setsid=[1-9][0-9]* tcsetpgrp=[1-9][0-9]* groupkills=[1-9][0-9]* stops=[1-9][0-9]* conts=[1-9][0-9]*$' "$out"; then
        bad "model: summary mismatch"
        grep -aoE 'JOB: summary .*' "$out" >&2 || true
    else
        ok "model: sessions, process groups, foreground pgrp, stop/continue waits, jobprobe ($out)"
    fi
fi

# 2. Normal boot shell: foreground Ctrl-Z/bg/fg/Ctrl-C and background isolation.
if ! just build >/dev/null 2>&1; then
    bad "live: build failed"
else
    out="build/serial-jobs-live.bin"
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

def wait_exact(expected, timeout, start):
    deadline = time.time() + timeout
    while time.time() < deadline:
        data = bytes(buf)[start:]
        if len(data) >= len(expected):
            if data[:len(expected)] != expected:
                return -2
            return start + len(expected)
        if not pump(deadline):
            break
    return -1

def wait_regex(pattern, timeout, start):
    deadline = time.time() + timeout
    rx = re.compile(pattern, re.DOTALL)
    while time.time() < deadline:
        m = rx.match(bytes(buf), start)
        if m:
            return m.end()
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

def send(data):
    try:
        proc.stdin.write(data)
        proc.stdin.flush()
    except BrokenPipeError:
        finish(1, "live: QEMU closed stdin")

def expect_exact(what, payload, expected, timeout=12.0):
    start = len(buf)
    if payload:
        send(payload)
    end = wait_exact(expected, timeout, start)
    if end == -1:
        finish(1, "live: timeout after " + what)
    if end == -2:
        got = bytes(buf)[start:]
        finish(1, "live: transcript mismatch after " + what + " got=" + repr(got[:220]))
    return end

pos = wait_marker(b"katana:/> ", timeout_s, 0)
if pos < 0:
    finish(1, "live: initial prompt timeout")
time.sleep(0.2)

expect_exact("empty jobs", b"jobs\n", b"jobs\nkatana:/> ")
expect_exact("fg missing", b"fg 9\n", b"fg 9\nfg: no such job 9\nkatana:/> ")

# Foreground job stopped by Ctrl-Z, resumed in background, brought back, killed.
start = len(buf)
send(b"run /bin/jobprobe spin\n")
end = wait_exact(b"run /bin/jobprobe spin\nJOB: spin ready\n", 15.0, start)
if end == -2:
    finish(1, "live: foreground spin ready mismatch got=" + repr(bytes(buf)[start:start+200]))
if end < 0:
    finish(1, "live: foreground spin ready timeout")
expect_exact("ctrl-z stop", b"\x1a",
             b"^Z\n[1] Stopped run /bin/jobprobe spin\nkatana:/> ", 15.0)
expect_exact("jobs stopped", b"jobs\n",
             b"jobs\n[1] Stopped run /bin/jobprobe spin\nkatana:/> ")
expect_exact("bg resume", b"bg 1\n",
             b"bg 1\n[1] Running run /bin/jobprobe spin\nkatana:/> ")
expect_exact("jobs running", b"jobs\n",
             b"jobs\n[1] Running run /bin/jobprobe spin\nkatana:/> ")
start = len(buf)
send(b"fg 1\n")
end = wait_marker(b"fg 1\n", 10.0, start)
if end < 0:
    finish(1, "live: fg 1 echo timeout")
time.sleep(0.3)
expect_exact("fg ctrl-c", b"\x03",
             b"^C\nfg: exit status 130\nkatana:/> ", 15.0)
expect_exact("jobs empty after fg", b"jobs\n", b"jobs\nkatana:/> ")

# Background job survives Ctrl-C at the prompt (foreground group is the shell).
start = len(buf)
send(b"run /bin/jobprobe spin &\n")
end = wait_regex(rb"run /bin/jobprobe spin &\n\[1\] [0-9]+\n", 12.0, start)
if end < 0:
    finish(1, "live: background launch mismatch got=" + repr(bytes(buf)[start:start+200]))
pos_prompt = wait_marker(b"katana:/> ", 12.0, end)
if pos_prompt < 0:
    finish(1, "live: background prompt timeout")
pos_ready = wait_marker(b"JOB: spin ready\n", 12.0, end)
if pos_ready < 0:
    finish(1, "live: background spin ready timeout")
time.sleep(0.2)
start = len(buf)
send(b"\x03")
end = wait_exact(b"^C\nkatana:/> ", 10.0, start)
if end == -2:
    finish(1, "live: prompt ctrl-c mismatch got=" + repr(bytes(buf)[start:start+120]))
if end < 0:
    finish(1, "live: prompt ctrl-c timeout")
expect_exact("jobs background running", b"jobs\n",
             b"jobs\n[1] Running run /bin/jobprobe spin\nkatana:/> ")
start = len(buf)
send(b"fg 1\n")
end = wait_marker(b"fg 1\n", 10.0, start)
if end < 0:
    finish(1, "live: background fg echo timeout")
time.sleep(0.3)
expect_exact("background fg ctrl-c", b"\x03",
             b"^C\nfg: exit status 130\nkatana:/> ", 15.0)
expect_exact("jobs empty after background", b"jobs\n", b"jobs\nkatana:/> ")
expect_exact("exit", b"exit\n", b"exit\nbye\n")

data = bytes(buf)
if data.count(b"KATANA: BOOT OK") != 1:
    finish(1, "live: BOOT OK count != 1")
if re.search(rb"KATANA: (PANIC|BOOT FAIL|JOB FAIL|TTY FAIL|PIPE FAIL|FD FAIL|SHELL FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )", data):
    finish(1, "live: unexpected failure diagnostic")
if b"JOB: probe bad step" in data:
    finish(1, "live: jobprobe reported a failed check")
finish(0)
PY
    then
        ok "live: jobs/fg/bg, Ctrl-Z stop/continue, Ctrl-C exit 130, background isolation ($out)"
    else
        bad "live: shell job-control integration failed"
        tail -n 120 "$out" >&2 || true
    fi
fi

if (( fail == 0 )); then
    echo "jobs: all variants passed"
else
    echo "jobs: FAILED"
fi
exit "$fail"
