#!/usr/bin/env bash
# Build and boot the timer/time self-test, asserting KATANA: TIME OK once and
# that the kernel halts in place with no failure diagnostics.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_TIME_TIMEOUT:-60}"
out="build/serial-time.bin"

cleanup_build() {
    just build >/dev/null 2>&1 || true
}
trap cleanup_build EXIT

if ! KATANA_NIM_DEFINES="-d:KatanaTimeTest=1" just build >/dev/null 2>&1; then
    echo "time: FAIL: build failed" >&2
    exit 1
fi

: > "$out"
tools/boot/run-qemu.sh </dev/null >"$out" 2>&1 &
qemu_pid=$!
deadline=$(( SECONDS + timeout_s ))
found=0

while (( SECONDS < deadline )); do
    if grep -aqF 'KATANA: TIME OK' "$out"; then
        found=1
        break
    fi
    if grep -aqE 'KATANA: (PANIC|BOOT FAIL|TIME FAIL)' "$out"; then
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
    echo "time: FAIL: missing 'KATANA: TIME OK' in $out" >&2
    tail -n 10 "$out" >&2 || true
    exit 1
fi
if (( ! alive )); then
    echo "time: FAIL: QEMU exited instead of halt loop" >&2
    exit 1
fi
if grep -aqE 'KATANA: (PANIC|BOOT FAIL|TIME FAIL)' "$out"; then
    echo "time: FAIL: unexpected failure text" >&2
    tail -n 10 "$out" >&2 || true
    exit 1
fi

boot_count="$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')"
time_count="$(grep -aoF 'KATANA: TIME OK' "$out" | wc -l | tr -d ' ')"
if [[ "$boot_count" != "1" ]]; then
    echo "time: FAIL: BOOT OK count $boot_count != 1" >&2
    exit 1
fi
if [[ "$time_count" != "1" ]]; then
    echo "time: FAIL: TIME OK count $time_count != 1" >&2
    exit 1
fi
if grep -aqE 'KATANA: (EXC|IRQ )' "$out"; then
    echo "time: FAIL: unexpected exception or IRQ diagnostic" >&2
    tail -n 10 "$out" >&2 || true
    exit 1
fi
katana_count="$(grep -aoF 'KATANA:' "$out" | wc -l | tr -d ' ')"
if [[ "$katana_count" != "2" ]]; then
    echo "time: FAIL: KATANA diagnostic count $katana_count != 2 (ISR must be silent)" >&2
    tail -n 10 "$out" >&2 || true
    exit 1
fi

echo "time: KATANA: TIME OK (once) from $out"
