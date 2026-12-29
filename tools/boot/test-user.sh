#!/usr/bin/env bash
# Build and boot the ring-3 user-mode foundation self-test and the negative
# stack-canary variant.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_USER_TIMEOUT:-120}"
cleanup_build() {
    just build >/dev/null 2>&1 || true
}
trap cleanup_build EXIT

fail=0
ok()  { printf '  ok    %s\n' "$*"; }
bad() { printf '  FAIL  %s\n' "$*"; fail=1; }

run_case() {
    local variant="$1" out="$2" marker="$3"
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
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|USER FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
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

# Variant 1: positive user-mode foundation self-test.
out="build/serial-user-1.bin"
if ! KATANA_NIM_DEFINES="-d:KatanaUserTest=1" just build >/dev/null 2>&1; then
    bad "positive: build failed"
else
    run_case 1 "$out" 'KATANA: USER OK'
    if (( ! last_found )); then
        bad "positive: missing 'KATANA: USER OK' in $out"
        tail -n 30 "$out" >&2 || true
    elif (( ! last_alive )); then
        bad "positive: QEMU exited instead of halt loop"
    elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|USER FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
        bad "positive: unexpected failure diagnostic"
        tail -n 30 "$out" >&2 || true
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "positive: BOOT OK count != 1"
    elif [[ "$(grep -aoF 'KATANA: USER OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "positive: USER OK count != 1"
    elif [[ "$(grep -aoF 'KATANA:' "$out" | wc -l | tr -d ' ')" != "2" ]]; then
        bad "positive: KATANA diagnostic count != 2"
    else
        summary='USER: syscalls=9 writes=5 yields=1 exits=3 faults=4 pf=3 gp=1 nm=0'
        if ! grep -aqF "$summary" "$out"; then
            bad "positive: missing summary '$summary'"
            tail -n 30 "$out" >&2 || true
        elif [[ "$(grep -aoF 'USER: FAULT vec=14' "$out" | wc -l | tr -d ' ')" != "3" ]] ||
             [[ "$(grep -aoF 'USER: FAULT vec=13' "$out" | wc -l | tr -d ' ')" != "1" ]] ||
             [[ "$(grep -aoF 'USER: FAULT vec=7' "$out" | wc -l | tr -d ' ')" != "0" ]]; then
            bad "positive: per-vector fault diagnostic counts mismatch"
        elif [[ "$(grep -aoF 'RING3: probe ok' "$out" | wc -l | tr -d ' ')" != "1" ]] ||
             ! grep -aqF 'T1 start' "$out" || ! grep -aqF 'T1 done' "$out" ||
             ! grep -aqF 'T2 start' "$out" || ! grep -aqF 'T2 done' "$out"; then
            bad "positive: missing ring-3 write output"
        elif ! grep -aqE 'T1 startT2 start|T2 startT1 start' "$out"; then
            bad "positive: ring-3 spinner tasks did not interleave"
            tail -n 30 "$out" >&2 || true
        else
            ok "positive: ring-3 write/yield/exit, 4 contained faults, preempted spinners ($out)"
        fi
    fi
fi

# Variant 2: deliberately corrupted stack canary must fail closed.
out="build/serial-user-2.bin"
if ! KATANA_NIM_DEFINES="-d:KatanaUserTest=2" just build >/dev/null 2>&1; then
    bad "canary: build failed"
else
    run_case 2 "$out" 'KATANA: TASK FAIL: stack canary corrupt'
    line='KATANA: TASK FAIL: stack canary corrupt'
    if [[ "$(grep -aoF "$line" "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "canary: missing '$line' in $out"
        tail -n 20 "$out" >&2 || true
    elif grep -aqF 'KATANA: USER OK' "$out"; then
        bad "canary: corrupted stack produced USER OK"
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "canary: BOOT OK count != 1"
    else
        ok "canary: corrupted stack canary fails closed ($out)"
    fi
fi

if (( fail == 0 )); then
    echo "user: all variants passed"
else
    echo "user: FAILED"
fi
exit "$fail"
