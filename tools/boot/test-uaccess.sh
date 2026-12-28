#!/usr/bin/env bash
# Build and boot the fault-safe user-copy self-test and the negative
# kernel-#PF-outside-copy variant.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_UACCESS_TIMEOUT:-120}"
cleanup_build() {
    just build >/dev/null 2>&1 || true
}
trap cleanup_build EXIT

fail=0
ok()  { printf '  ok    %s\n' "$*"; }
bad() { printf '  FAIL  %s\n' "$*"; fail=1; }

run_case() {
    local out="$1" marker="$2"
    : > "$out"
    tools/boot/run-qemu.sh </dev/null >"$out" 2>&1 &
    qemu_pid=$!
    local deadline=$(( SECONDS + timeout_s ))
    local found=0
    while (( SECONDS < deadline )); do
        if grep -aqF "$marker" "$out"; then
            found=1
            break
        fi
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|UACCESS FAIL|TASK FAIL|SCHED FAIL|IRQ )' "$out"; then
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
    last_found=$found
    last_alive=$alive
}

# Variant 1: positive uaccess self-test.
out="build/serial-uaccess-1.bin"
if ! KATANA_NIM_DEFINES="-d:KatanaUaccessTest=1" just build >/dev/null 2>&1; then
    bad "positive: build failed"
else
    run_case "$out" 'KATANA: UACCESS OK'
    summary='UACCESS: from=16 to=3 faults=6 recovered=6 rejected=6 badwrites=1'
    if (( ! last_found )); then
        bad "positive: missing 'KATANA: UACCESS OK' in $out"
        tail -n 30 "$out" >&2 || true
    elif (( ! last_alive )); then
        bad "positive: QEMU exited instead of halt loop"
    elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|UACCESS FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
        bad "positive: unexpected failure diagnostic"
        tail -n 30 "$out" >&2 || true
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "positive: BOOT OK count != 1"
    elif [[ "$(grep -aoF 'KATANA: UACCESS OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "positive: UACCESS OK count != 1"
    elif [[ "$(grep -aoF 'KATANA:' "$out" | wc -l | tr -d ' ')" != "2" ]]; then
        bad "positive: KATANA diagnostic count != 2"
    elif ! grep -aqF "$summary" "$out"; then
        bad "positive: missing summary '$summary'"
        tail -n 30 "$out" >&2 || true
    elif [[ "$(grep -aoF 'USER: badwrite ok' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "positive: missing badwrite survivor message"
    elif grep -aqF 'PARTIAL' "$out"; then
        bad "positive: failed syscall write emitted partial bytes"
    else
        ok "positive: cross-page copies, recovered #PF, rejected ranges, bad-write bounce ($out)"
    fi
fi

# Variant 2: kernel #PF outside an active uaccess copy must still halt.
out="build/serial-uaccess-2.bin"
if ! KATANA_NIM_DEFINES="-d:KatanaUaccessTest=2" just build >/dev/null 2>&1; then
    bad "negative: build failed"
else
    run_case "$out" 'KATANA: EXC 14'
    line='KATANA: EXC 14 0x0000000000000000 cr2=0x00000000dead0000'
    if [[ "$(grep -aoF "$line" "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "negative: missing '$line' in $out"
        tail -n 20 "$out" >&2 || true
    elif grep -aqF 'KATANA: UACCESS OK' "$out"; then
        bad "negative: unexpected UACCESS OK"
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "negative: BOOT OK count != 1"
    else
        ok "negative: kernel #PF outside active copy remains fail-closed ($out)"
    fi
fi

if (( fail == 0 )); then
    echo "uaccess: all variants passed"
else
    echo "uaccess: FAILED"
fi
exit "$fail"
