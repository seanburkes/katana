#!/usr/bin/env bash
# Build and boot the scheduler policy self-test for each boot-time policy,
# asserting KATANA: SCHED OK once per boot and that the kernel halts in place.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_SCHED_TIMEOUT:-90}"
cleanup_build() {
    just build >/dev/null 2>&1 || true
}
trap cleanup_build EXIT

fail=0
ok()  { printf '  ok    %s\n' "$*"; }
bad() { printf '  FAIL  %s\n' "$*"; fail=1; }

cases=(
    "0|round-robin"
    "1|weighted-fair"
)

for entry in "${cases[@]}"; do
    IFS='|' read -r policy label <<<"$entry"
    out="build/serial-sched-$policy.bin"

    if ! KATANA_NIM_DEFINES="-d:KatanaSchedTest=1 -d:KatanaSchedPolicy=$policy" \
        just build >/dev/null 2>&1; then
        bad "$label: build failed"
        continue
    fi

    : > "$out"
    tools/boot/run-qemu.sh </dev/null >"$out" 2>&1 &
    qemu_pid=$!
    deadline=$(( SECONDS + timeout_s ))
    found=0

    while (( SECONDS < deadline )); do
        if grep -aqF 'KATANA: SCHED OK' "$out"; then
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
        bad "$label: missing 'KATANA: SCHED OK' in $out"
        tail -n 10 "$out" >&2 || true
        continue
    fi
    if (( ! alive )); then
        bad "$label: QEMU exited instead of halt loop"
        continue
    fi
    if grep -aqE 'KATANA: (PANIC|BOOT FAIL|TASK FAIL|SCHED FAIL)' "$out"; then
        bad "$label: unexpected failure text"
        tail -n 10 "$out" >&2 || true
        continue
    fi

    boot_count="$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')"
    ok_count="$(grep -aoF 'KATANA: SCHED OK' "$out" | wc -l | tr -d ' ')"
    if [[ "$boot_count" != "1" ]]; then
        bad "$label: BOOT OK count $boot_count != 1"
        continue
    fi
    if [[ "$ok_count" != "1" ]]; then
        bad "$label: SCHED OK count $ok_count != 1"
        continue
    fi
    if grep -aqE 'KATANA: (EXC|IRQ )' "$out"; then
        bad "$label: unexpected exception or IRQ diagnostic"
        tail -n 10 "$out" >&2 || true
        continue
    fi
    katana_count="$(grep -aoF 'KATANA:' "$out" | wc -l | tr -d ' ')"
    if [[ "$katana_count" != "2" ]]; then
        bad "$label: KATANA diagnostic count $katana_count != 2"
        tail -n 10 "$out" >&2 || true
        continue
    fi

    ok "$label: KATANA: SCHED OK (once) from $out"
done

if (( fail == 0 )); then
    echo "sched: all policies passed"
else
    echo "sched: FAILED"
fi
exit "$fail"
