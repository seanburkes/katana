#!/usr/bin/env bash
# Build and boot the interrupt-safety/telemetry self-test, asserting
# KATANA: IRQSAFE OK once and that the kernel halts in place.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_IRQSAFE_TIMEOUT:-60}"
out="build/serial-irqsafety.bin"

cleanup_build() {
    just build >/dev/null 2>&1 || true
}
trap cleanup_build EXIT

if ! KATANA_NIM_DEFINES="-d:KatanaIrqSafetyTest=1" just build >/dev/null 2>&1; then
    echo "irqsafety: FAIL: build failed" >&2
    exit 1
fi

: > "$out"
tools/boot/run-qemu.sh </dev/null >"$out" 2>&1 &
qemu_pid=$!
deadline=$(( SECONDS + timeout_s ))
found=0

while (( SECONDS < deadline )); do
    if grep -aqF 'KATANA: IRQSAFE OK' "$out"; then
        found=1
        break
    fi
    if grep -aqE 'KATANA: (PANIC|BOOT FAIL|IRQSAFE FAIL)' "$out"; then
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
    echo "irqsafety: FAIL: missing 'KATANA: IRQSAFE OK' in $out" >&2
    tail -n 10 "$out" >&2 || true
    exit 1
fi
if (( ! alive )); then
    echo "irqsafety: FAIL: QEMU exited instead of halt loop" >&2
    exit 1
fi
if grep -aqE 'KATANA: (PANIC|BOOT FAIL|IRQSAFE FAIL)' "$out"; then
    echo "irqsafety: FAIL: unexpected failure text" >&2
    tail -n 10 "$out" >&2 || true
    exit 1
fi

boot_count="$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')"
ok_count="$(grep -aoF 'KATANA: IRQSAFE OK' "$out" | wc -l | tr -d ' ')"
if [[ "$boot_count" != "1" ]]; then
    echo "irqsafety: FAIL: BOOT OK count $boot_count != 1" >&2
    exit 1
fi
if [[ "$ok_count" != "1" ]]; then
    echo "irqsafety: FAIL: IRQSAFE OK count $ok_count != 1" >&2
    exit 1
fi
if grep -aqE 'KATANA: (EXC|IRQ )' "$out"; then
    echo "irqsafety: FAIL: unexpected exception or IRQ diagnostic" >&2
    tail -n 10 "$out" >&2 || true
    exit 1
fi
katana_count="$(grep -aoF 'KATANA:' "$out" | wc -l | tr -d ' ')"
if [[ "$katana_count" != "2" ]]; then
    echo "irqsafety: FAIL: KATANA diagnostic count $katana_count != 2" >&2
    tail -n 10 "$out" >&2 || true
    exit 1
fi

echo "irqsafety: KATANA: IRQSAFE OK (once) from $out"
