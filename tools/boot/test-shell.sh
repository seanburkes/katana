#!/usr/bin/env bash
# Build and boot the console shell and init self-test, driving /bin/init over
# COM1 with a deterministic transcript and checking the kernel audit summary.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_SHELL_TIMEOUT:-120}"
cleanup_build() {
    just build >/dev/null 2>&1 || true
}
trap cleanup_build EXIT

fail=0
ok()  { printf '  ok    %s\n' "$*"; }
bad() { printf '  FAIL  %s\n' "$*"; fail=1; }

out="build/serial-shell-1.bin"
if ! KATANA_NIM_DEFINES="-d:KatanaShellTest=1" just build >/dev/null 2>&1; then
    bad "positive: build failed"
else
    : > "$out"
    if ! python3 - "$out" "$timeout_s" <<'PY'
import os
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
cursor = 0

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

def wait_marker(marker, timeout=12.0):
    global cursor
    deadline = time.time() + timeout
    while time.time() < deadline:
        idx = bytes(buf).find(marker, cursor)
        if idx >= 0:
            cursor = idx + len(marker)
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
    raise SystemExit(code)

if not wait_marker(b"katana:/> ", timeout_s):
    finish(1, "shell: initial prompt timeout")
# Give the shell time to block in SYS_READ so the serial IRQ wake path is used.
time.sleep(0.2)

steps = [
    (b"pwd\n", b"pwd\n/\nkatana:/> "),
    (b"ls\n", b"ls\nbin\ndata\nkatana:/> "),
    (b"cd data\n", b"cd data\nkatana:/data> "),
    (b"pwd\n", b"pwd\n/data\nkatana:/data> "),
    (b"ls\n", b"ls\nempty\nhello.txt\nnested\nkatana:/data> "),
    (b"run ../bin/cwdprobe\n",
     b"run ../bin/cwdprobe\nCWD: /data\nCWD: open ok\n"
     b"run: exit status 0\nkatana:/data> "),
    (b"cd ..\n", b"cd ..\nkatana:/> "),
    (b"run bin/child alpha beta\n",
     b"run bin/child alpha beta\nELF: child argv=alpha,beta\n"
     b"run: exit status 42\nkatana:/> "),
    (b"cd missing\n",
     b"cd missing\ncd: no such file or directory: missing (errno 2)\n"
     b"katana:/> "),
    (b"badcmd\n", b"badcmd\nsh: unknown command: badcmd\nkatana:/> "),
    (b"ls /data\n", b"ls /data\nempty\nhello.txt\nnested\nkatana:/> "),
    (b"mkdir work\n", b"mkdir work\nkatana:/> "),
    (b"ls\n", b"ls\nbin\ndata\nwork\nkatana:/> "),
    (b"cd work\n", b"cd work\nkatana:/work> "),
    (b"cp /data/hello.txt hello.txt\n",
     b"cp /data/hello.txt hello.txt\nkatana:/work> "),
    (b"cat hello.txt\n",
     b"cat hello.txt\nKATANA initramfs\nkatana:/work> "),
    (b"mv hello.txt moved.txt\n", b"mv hello.txt moved.txt\nkatana:/work> "),
    (b"ls\n", b"ls\nmoved.txt\nkatana:/work> "),
    (b"cat moved.txt\n",
     b"cat moved.txt\nKATANA initramfs\nkatana:/work> "),
    (b"ln -s moved.txt link.txt\n",
     b"ln -s moved.txt link.txt\nkatana:/work> "),
    (b"readlink link.txt\n",
     b"readlink link.txt\nmoved.txt\nkatana:/work> "),
    (b"cat link.txt\n",
     b"cat link.txt\nKATANA initramfs\nkatana:/work> "),
    (b"mkdir empty\n", b"mkdir empty\nkatana:/work> "),
    (b"rmdir empty\n", b"rmdir empty\nkatana:/work> "),
    (b"ln moved.txt hard.txt\n",
     b"ln moved.txt hard.txt\nkatana:/work> "),
    (b"ls\n", b"ls\nhard.txt\nlink.txt\nmoved.txt\nkatana:/work> "),
    (b"cat hard.txt\n",
     b"cat hard.txt\nKATANA initramfs\nkatana:/work> "),
    (b"rm moved.txt\n", b"rm moved.txt\nkatana:/work> "),
    (b"cat hard.txt\n",
     b"cat hard.txt\nKATANA initramfs\nkatana:/work> "),
    (b"rm link.txt\n", b"rm link.txt\nkatana:/work> "),
    (b"rm hard.txt\n", b"rm hard.txt\nkatana:/work> "),
    (b"ls\n", b"ls\nkatana:/work> "),
    (b"cp /data/hello.txt perm.txt\n",
     b"cp /data/hello.txt perm.txt\nkatana:/work> "),
    (b"chmod 640 perm.txt\n",
     b"chmod 640 perm.txt\nkatana:/work> "),
    (b"chown 1000 200 perm.txt\n",
     b"chown 1000 200 perm.txt\nkatana:/work> "),
    (b"touch perm.txt\n",
     b"touch perm.txt\nkatana:/work> "),
    (b"id\n", b"id\nuid=0 gid=0\nkatana:/work> "),
    (b"export GREET=hello\n",
     b"export GREET=hello\nkatana:/work> "),
    (b"echo $GREET\n",
     b"echo $GREET\nhello\nkatana:/work> "),
    (b"env\n", b"env\nGREET=hello\nkatana:/work> "),
    (b"run /bin/envprobe show\n",
     b"run /bin/envprobe show\nENV: GREET=hello\n"
     b"run: exit status 0\nkatana:/work> "),
    (b"export GREET=later\n",
     b"export GREET=later\nkatana:/work> "),
    (b"echo ${GREET}\n",
     b"echo ${GREET}\nlater\nkatana:/work> "),
    (b"unset GREET\n", b"unset GREET\nkatana:/work> "),
    (b"echo [$GREET]\n", b"echo [$GREET]\n[]\nkatana:/work> "),
    (b"env\n", b"env\nkatana:/work> "),
    (b"ls\n", b"ls\nperm.txt\nkatana:/work> "),
    (b"rm perm.txt\n", b"rm perm.txt\nkatana:/work> "),
    (b"ls\n", b"ls\nkatana:/work> "),
    (b"cd ..\n", b"cd ..\nkatana:/> "),
    (b"rm work\n",
     b"rm work\nrm: is a directory: work (errno 21)\nkatana:/> "),
    (b"cp /bin/execprobe /work/execprobe\n",
     b"cp /bin/execprobe /work/execprobe\nkatana:/> "),
    (b"run /work/execprobe plain spawned\n",
     b"run /work/execprobe plain spawned\n"
     b"EXEC: probe argc=2 argv=plain,spawned cwd=/\n"
     b"run: exit status 0\nkatana:/> "),
    (b"run /bin/init\n", b"run /bin/init\nkatana:/> "),
    (b"exec /work/missing\n",
     b"exec /work/missing\n"
     b"exec: no such file or directory: /work/missing (errno 2)\n"
     b"katana:/> "),
    (b"exec /work/execprobe plain replaced\n",
     b"exec /work/execprobe plain replaced\n"
     b"EXEC: probe argc=2 argv=plain,replaced cwd=/\n"
     b"run: exit status 0\nkatana:/> "),
    (b"exit\n", b"exit\nbye\n"),
]

for command, expected in steps:
    try:
        proc.stdin.write(command)
        proc.stdin.flush()
    except BrokenPipeError:
        finish(1, "shell: QEMU closed stdin")
    if not wait_marker(expected, 12.0):
        finish(1, "shell: transcript mismatch after " + repr(command))

if not wait_marker(b"KATANA: SHELL OK\n", 12.0):
    finish(1, "shell: missing KATANA: SHELL OK after exit")
time.sleep(0.3)
finish(0)
PY
    then
        bad "positive: transcript or timeout failure"
        tail -n 40 "$out" >&2 || true
    else
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|SHELL FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
            bad "positive: unexpected failure diagnostic"
            tail -n 40 "$out" >&2 || true
        elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
            bad "positive: BOOT OK count != 1"
        elif [[ "$(grep -aoF 'KATANA: SHELL OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
            bad "positive: SHELL OK count != 1"
        elif [[ "$(grep -aoF 'SHELL: model ok' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
            bad "positive: model ok count != 1"
        else
            summary="$(grep -aoE 'SHELL: summary .*' "$out" | tail -n1 | tr -d '\r')"
            expected='SHELL: summary rxBytes=760 rxIrqs=[0-9]+ ringOverflows=0 waitBlocks=([1-9][0-9]*) wakeups=\1 consumed=760 chdirs=4 spawns=5 waits=5 fsErrors=2 execs=1 execFaults=1'
            if [[ -z "$summary" ]]; then
                bad "positive: missing SHELL summary"
            elif ! grep -qE "^${expected}$" <<<"$summary"; then
                bad "positive: unexpected summary '$summary'"
            else
                missing=0
                for line in \
                    'CWD: /data' \
                    'CWD: open ok' \
                    'ELF: child argv=alpha,beta' \
                    'run: exit status 42' \
                    'cd: no such file or directory: missing (errno 2)' \
                    'sh: unknown command: badcmd' \
                    'uid=0 gid=0' \
                    'EXEC: probe argc=2 argv=plain,spawned cwd=/' \
                    'EXEC: probe argc=2 argv=plain,replaced cwd=/' \
                    'exec: no such file or directory: /work/missing (errno 2)' \
                    'bye'; do
                    if [[ "$(grep -aoF "$line" "$out" | wc -l | tr -d ' ')" != "1" ]]; then
                        bad "positive: diagnostic '$line' count != 1"
                        missing=1
                    fi
                done
                if (( missing )); then
                    tail -n 40 "$out" >&2 || true
                else
                    ok "positive: init spawn, console IRQ input, cwd, shell transcript, audit summary ($out)"
                fi
            fi
        fi
    fi
fi

if (( fail == 0 )); then
    echo "shell: all variants passed"
else
    echo "shell: FAILED"
fi
exit "$fail"
