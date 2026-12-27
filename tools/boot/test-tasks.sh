#!/usr/bin/env bash
# Build and boot the concurrency/IPC self-test, asserting KATANA: TASK OK once
# and that the kernel halts in place.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_TASK_TIMEOUT:-90}"
out="build/serial-tasks.bin"

cleanup_build() {
    just build >/dev/null 2>&1 || true
}
trap cleanup_build EXIT

if ! KATANA_NIM_DEFINES="-d:KatanaTaskTest=1" just build >/dev/null 2>&1; then
    echo "tasks: FAIL: build failed" >&2
    exit 1
fi

: > "$out"
tools/boot/run-qemu.sh </dev/null >"$out" 2>&1 &
qemu_pid=$!
deadline=$(( SECONDS + timeout_s ))
found=0

while (( SECONDS < deadline )); do
    if grep -aqF 'KATANA: TASK OK' "$out"; then
        found=1
        break
    fi
    if grep -aqE 'KATANA: (PANIC|BOOT FAIL|TASK FAIL|SCHED FAIL)' "$out"; then
        break
    fi
    if ! kill -0 "$qemu_pid" 2>/dev/null; then
        break
    fi
    sleep 0.2
done

sleep 0.3
alive=0
kill -0 "$qemu_pid" 2>/dev/null && alive=1
kill "$qemu_pid" 2>/dev/null || true
wait "$qemu_pid" 2>/dev/null || true

if (( ! found )); then
    echo "tasks: FAIL: missing 'KATANA: TASK OK' in $out" >&2
    tail -n 10 "$out" >&2 || true
    exit 1
fi
if (( ! alive )); then
    echo "tasks: FAIL: QEMU exited instead of halt loop" >&2
    exit 1
fi
if grep -aqE 'KATANA: (PANIC|BOOT FAIL|TASK FAIL|SCHED FAIL)' "$out"; then
    echo "tasks: FAIL: unexpected failure text" >&2
    tail -n 10 "$out" >&2 || true
    exit 1
fi

boot_count="$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')"
ok_count="$(grep -aoF 'KATANA: TASK OK' "$out" | wc -l | tr -d ' ')"
if [[ "$boot_count" != "1" ]]; then
    echo "tasks: FAIL: BOOT OK count $boot_count != 1" >&2
    exit 1
fi
if [[ "$ok_count" != "1" ]]; then
    echo "tasks: FAIL: TASK OK count $ok_count != 1" >&2
    exit 1
fi
if grep -aqE 'KATANA: (EXC|IRQ )' "$out"; then
    echo "tasks: FAIL: unexpected exception or IRQ diagnostic" >&2
    tail -n 10 "$out" >&2 || true
    exit 1
fi
katana_count="$(grep -aoF 'KATANA:' "$out" | wc -l | tr -d ' ')"
if [[ "$katana_count" != "2" ]]; then
    echo "tasks: FAIL: KATANA diagnostic count $katana_count != 2" >&2
    tail -n 10 "$out" >&2 || true
    exit 1
fi

echo "tasks: KATANA: TASK OK (once) from $out"
