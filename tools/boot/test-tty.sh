#!/usr/bin/env bash
# Build and boot line-discipline/termios/signal model + /bin/ttyprobe tests and
# a live shell run checking canonical editing, Ctrl-C/Ctrl-D, raw mode, and
# foreground signal termination.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_TTY_TIMEOUT:-180}"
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
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|TTY FAIL|PIPE FAIL|FD FAIL|SHELL FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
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

# 1. Pure line-discipline model + ttyprobe attrs/signal checks.
if ! KATANA_NIM_DEFINES="-d:KatanaLineTest=1" just build >/dev/null 2>&1; then
    bad "model: build failed"
else
    out="build/serial-tty-model.bin"
    read -r found alive <<<"$(run_boot "$out" 'KATANA: TTY OK')"
    if (( ! found )); then
        bad "model: missing KATANA: TTY OK"
        tail -n 100 "$out" >&2 || true
    elif (( ! alive )); then
        bad "model: QEMU exited instead of halt loop"
    elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|TTY FAIL|PIPE FAIL|FD FAIL|SHELL FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
        bad "model: unexpected failure diagnostic"
        tail -n 100 "$out" >&2 || true
    elif grep -aqF 'TTY: probe bad step' "$out"; then
        bad "model: ttyprobe reported a failed check"
        tail -n 100 "$out" >&2 || true
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model: BOOT OK count != 1"
    elif [[ "$(grep -aoF 'KATANA: TTY OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model: TTY OK count != 1"
    elif [[ "$(grep -aoF 'TTY: model ok' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model: model ok count != 1"
    elif [[ "$(grep -aoF 'TTY: attrs ok' "$out" | wc -l | tr -d ' ')" != "1" ||
            "$(grep -aoF 'TTY: sig ok' "$out" | wc -l | tr -d ' ')" != "1" ||
            "$(grep -aoF 'TTY: child survived' "$out" | wc -l | tr -d ' ')" != "1" ||
            "$(grep -aoF 'TTY: kill ok' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model: missing ttyprobe marker"
        tail -n 100 "$out" >&2 || true
    elif ! grep -aqE '^TTY: summary lines=[0-9]+ erases=[0-9]+ interrupts=[0-9]+ eofs=[0-9]+ termios=[1-9][0-9]* signals=[1-9][0-9]* kills=[1-9][0-9]* utf8Invalid=[1-9][0-9]* cursorMoves=[1-9][0-9]* historyRecalls=[1-9][0-9]* escapesIgnored=[1-9][0-9]* wordErases=[1-9][0-9]* tailKills=[1-9][0-9]* yanks=[1-9][0-9]* wordMoves=[1-9][0-9]* wordKills=[1-9][0-9]* killCoalesces=[1-9][0-9]* yankPops=[1-9][0-9]* reverseSearches=[1-9][0-9]* forwardSearches=[1-9][0-9]* searchCancels=[1-9][0-9]* pastes=[1-9][0-9]* pasteBytes=[1-9][0-9]* pasteDrops=[1-9][0-9]*$' "$out"; then
        bad "model: summary mismatch"
        grep -aoE 'TTY: summary .*' "$out" >&2 || true
    else
        ok "model: canonical line discipline, flags, Ctrl-C/D, ttyprobe attrs/signals ($out)"
    fi
fi

# 2. Normal boot shell: canonical editing, Ctrl-C/Ctrl-D, raw mode, and
#    foreground child signal termination over COM1.
if ! just build >/dev/null 2>&1; then
    bad "live: build failed"
else
    out="build/serial-tty-live.bin"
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

pos = wait_marker(b"katana:/> ", timeout_s, 0)
if pos < 0:
    finish(1, "live: initial prompt timeout")
time.sleep(0.2)

def expect_exact(what, payload, expected, timeout=12.0):
    global pos
    start = len(buf)
    if payload:
        send(payload)
    end = wait_exact(expected, timeout, start)
    if end == -1:
        finish(1, "live: timeout after " + what)
    if end == -2:
        got = bytes(buf)[start:]
        finish(1, "live: transcript mismatch after " + what + " got=" + repr(got[:200]))
    pos = end

expect_exact("canonical pwd", b"pwd\n", b"pwd\n/\nkatana:/> ")
expect_exact("backspace edit",
             b"echo abX\x08c\n",
             b"echo abX\x08 \x08c\nabc\nkatana:/> ")
expect_exact("ctrl-u kill",
             b"echo junkZ\x15echo clean\n",
             b"echo junkZ" + b"\x08 \x08" * 10 +
             b"echo clean\nclean\nkatana:/> ")
expect_exact("ctrl-d eof", b"\x04", b"katana:/> ")
expect_exact("ctrl-c prompt",
             b"echo partial\x03",
             b"echo partial^C\nkatana:/> ")

expect_exact("utf8 echo",
             b"echo caf\xc3\xa9\n",
             b"echo caf\xc3\xa9\ncaf\xc3\xa9\nkatana:/> ")
expect_exact("utf8 wide backspace",
             b"echo A\xe4\xb8\xad\x7fB\n",
             b"echo A\xe4\xb8\xad" + b"\x08 \x08" * 2 +
             b"B\nAB\nkatana:/> ")
expect_exact("utf8 combining backspace",
             b"echo e\xcc\x81\x7fZ\n",
             b"echo e\xcc\x81Z\neZ\nkatana:/> ")
expect_exact("utf8 wide ctrl-u",
             b"echo x\xe4\xb8\xad\x15echo ok\n",
             b"echo x\xe4\xb8\xad" + b"\x08 \x08" * 8 +
             b"echo ok\nok\nkatana:/> ")

expect_exact("cursor left insert end",
             b"echo ac\x1b[Db\x1b[Fd\n",
             b"echo ac" + b"\x08" * 7 + b"echo ac" + b"\x08" * 7 +
             b"echo abc" + b"\x08" * 8 +
             b"echo abcd\nabcd\nkatana:/> ")
expect_exact("mid-line backspace",
             b"echo abXc\x1b[D\x7f\n",
             b"echo abXc" + b"\x08" * 9 + b"echo abXc" + b"\x08" * 9 +
             b"echo abc " + b"\x08" * 2 +
             b"\nabc\nkatana:/> ")
expect_exact("history one", b"echo one\n",
             b"echo one\none\nkatana:/> ")
expect_exact("history two", b"echo two\n",
             b"echo two\ntwo\nkatana:/> ")
expect_exact("history draft restore",
             b"echo dr\x1b[A\x1b[B\n",
             b"echo dr" + b"\x08" * 7 + b"echo two" + b"\x08" * 8 +
             b"echo dr " + b"\x08" +
             b"\ndr\nkatana:/> ")
expect_exact("history recall run",
             b"\x1b[A\n",
             b"echo dr\ndr\nkatana:/> ")

expect_exact("word erase",
             b"echo one two\x17three\n",
             b"echo one two" + b"\x08 \x08" * 3 +
             b"three\none three\nkatana:/> ")
expect_exact("kill and yank",
             b"echo oops\x15\x19\n",
             b"echo oops" + b"\x08 \x08" * 9 +
             b"echo oops\noops\nkatana:/> ")
expect_exact("word motion and kill",
             b"echo one two\x1b[1;5D\x1bdthree\n",
             b"echo one two" +
             b"\x08" * 12 + b"echo one two" + b"\x08" * 3 +
             b"\x08" * 9 + b"echo one " + b" " * 3 + b"\x08" * 3 +
             b"three\none three\nkatana:/> ")
expect_exact("kill ring yank-pop",
             b"echo gamma\x15echo beta\x15\x19\x1by\n",
             b"echo gamma" + b"\x08 \x08" * 10 +
             b"echo beta" + b"\x08 \x08" * 9 +
             b"echo beta" +
             b"\x08" * 9 + b"echo gamma" +
             b"\ngamma\nkatana:/> ")

expect_exact("search seed one", b"echo qq\n",
             b"echo qq\nqq\nkatana:/> ")
expect_exact("search seed two", b"echo zz\n",
             b"echo zz\nzz\nkatana:/> ")
expect_exact("reverse search accept",
             b"\x12q\n",
             b"(reverse-i-search) '': echo zz" +
             b"\x08" * 30 +
             b"(reverse-i-search) 'q': echo qq" +
             b"\x08" * 31 + b"echo qq" + b" " * 24 + b"\x08" * 24 +
             b"\nqq\nkatana:/> ")
expect_exact("reverse search cancel",
             b"echo keep\x12zz\x07\n",
             b"echo keep" +
             b"\x08" * 9 + b"(reverse-i-search) '': echo qq" +
             b"\x08" * 30 + b"(reverse-i-search) 'z': echo zz" +
             b"\x08" * 31 + b"(reverse-i-search) 'zz': echo zz" +
             b"\x08" * 32 + b"echo keep" + b" " * 23 + b"\x08" * 23 +
             b"\nkeep\nkatana:/> ")

expect_exact("forward search seed old", b"echo fwdold\n",
             b"echo fwdold\nfwdold\nkatana:/> ")
expect_exact("forward search seed new", b"echo fwdnew\n",
             b"echo fwdnew\nfwdnew\nkatana:/> ")
expect_exact("forward search accept",
             b"\x13fwd\x13\n",
             b"(i-search) '': echo one three" +
             b"\x08" * 29 + b"(i-search) 'f': echo fwdold" +
             b" " * 2 + b"\x08" * 2 +
             b"\x08" * 27 + b"(i-search) 'fw': echo fwdold" +
             b"\x08" * 28 + b"(i-search) 'fwd': echo fwdold" +
             b"\x08" * 29 + b"(i-search) 'fwd': echo fwdnew" +
             b"\x08" * 29 + b"echo fwdnew" +
             b" " * 18 + b"\x08" * 18 +
             b"\nfwdnew\nkatana:/> ")

expect_exact("bracketed paste literal utf8",
             b"\x1b[200~echo pasted\ncaf\xc3\xa9\x03\x1b[201~\n",
             b"echo pasted caf\xc3\xa9\n"
             b"pasted caf\xc3\xa9\nkatana:/> ")

expect_exact("waitint ready", b"run /bin/ttyprobe waitint\n",
             b"run /bin/ttyprobe waitint\nTTY: waitint ready\n", 15.0)
expect_exact("ctrl-c child", b"\x03",
             b"^C\nrun: exit status 130\nkatana:/> ", 15.0)

expect_exact("raw ready", b"run /bin/ttyprobe raw\n",
             b"run /bin/ttyprobe raw\nTTY: raw ready\n", 15.0)
expect_exact("raw data", b"A\x03B",
             b"TTY: raw ok\nrun: exit status 0\nkatana:/> ", 15.0)

expect_exact("canon ready", b"run /bin/ttyprobe canon\n",
             b"run /bin/ttyprobe canon\nTTY: canon ready\n", 15.0)
expect_exact("canon data", b"hi!\n",
             b"hi!\nTTY: canon ok\nrun: exit status 0\nkatana:/> ", 15.0)

expect_exact("attrs after raw", b"run /bin/ttyprobe attrs\n",
             b"run /bin/ttyprobe attrs\nTTY: attrs ok\n"
             b"run: exit status 0\nkatana:/> ", 15.0)

expect_exact("exit", b"exit\n", b"exit\nbye\n")

data = bytes(buf)
if data.count(b"KATANA: BOOT OK") != 1:
    finish(1, "live: BOOT OK count != 1")
if re.search(rb"KATANA: (PANIC|BOOT FAIL|TTY FAIL|PIPE FAIL|FD FAIL|SHELL FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )", data):
    finish(1, "live: unexpected failure diagnostic")
if b"TTY: probe bad step" in data:
    finish(1, "live: ttyprobe reported a failed check")
finish(0)
PY
    then
        ok "live: canonical editing, Ctrl-D/Ctrl-C, child signal 130, raw mode, flag restore ($out)"
    else
        bad "live: shell line-discipline/signal integration failed"
        tail -n 120 "$out" >&2 || true
    fi
fi

if (( fail == 0 )); then
    echo "tty: all variants passed"
else
    echo "tty: FAILED"
fi
exit "$fail"
