#!/usr/bin/env bash
# Build and boot the DMA lease authority model/allocator self-test,
# asserting KATANA: LEASE OK once.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_LEASE_TIMEOUT:-120}"
out="build/serial-leases.bin"

cleanup_build() {
    just build >/dev/null 2>&1 || true
}
trap cleanup_build EXIT

if ! KATANA_NIM_DEFINES="-d:KatanaLeaseTest=0" just build >/dev/null 2>&1; then
    echo "leases: FAIL: build failed" >&2
    exit 1
fi

: > "$out"
tools/boot/run-qemu.sh </dev/null >"$out" 2>&1 &
qemu_pid=$!
deadline=$(( SECONDS + timeout_s ))
found=0

while (( SECONDS < deadline )); do
    if grep -aqF 'KATANA: LEASE OK' "$out"; then
        found=1
        break
    fi
    if grep -aqE 'KATANA: (PANIC|BOOT FAIL|LEASE FAIL)' "$out"; then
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
    echo "leases: FAIL: missing 'KATANA: LEASE OK' in $out" >&2
    tail -n 10 "$out" >&2 || true
    exit 1
fi
if (( ! alive )); then
    echo "leases: FAIL: QEMU exited instead of halt loop" >&2
    exit 1
fi
if grep -aqE 'KATANA: (PANIC|BOOT FAIL|LEASE FAIL)' "$out"; then
    echo "leases: FAIL: unexpected failure text" >&2
    tail -n 10 "$out" >&2 || true
    exit 1
fi

boot_count="$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')"
lease_count="$(grep -aoF 'KATANA: LEASE OK' "$out" | wc -l | tr -d ' ')"
if [[ "$boot_count" != "1" ]]; then
    echo "leases: FAIL: BOOT OK count $boot_count != 1" >&2
    exit 1
fi
if [[ "$lease_count" != "1" ]]; then
    echo "leases: FAIL: LEASE OK count $lease_count != 1" >&2
    exit 1
fi

echo "leases: KATANA: LEASE OK (once) from $out"
