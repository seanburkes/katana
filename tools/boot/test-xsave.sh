#!/usr/bin/env bash
# Build and boot the XSAVE/AVX per-task state self-test under QEMU's `max` CPU
# model (which advertises XSAVE+AVX), verifying policy, YMM isolation, fork,
# and exec reset.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_XSAVE_TIMEOUT:-180}"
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
    tools/boot/run-qemu.sh -cpu max </dev/null >"$out" 2>&1 &
    local qemu_pid=$!
    local deadline=$(( SECONDS + timeout_s ))
    local found=0
    while (( SECONDS < deadline )); do
        if grep -aqF "$marker" "$out"; then
            found=1
            break
        fi
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|XSAVE FAIL|FPU FAIL|USER FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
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

if ! KATANA_NIM_DEFINES="-d:KatanaXsaveTest=1" just build >/dev/null 2>&1; then
    bad "build failed"
else
    out="build/serial-xsave.bin"
    read -r found alive <<<"$(run_boot "$out" 'KATANA: XSAVE OK')"
    if (( ! found )); then
        bad "missing 'KATANA: XSAVE OK' in $out"
        tail -n 80 "$out" >&2 || true
    elif (( ! alive )); then
        bad "QEMU exited instead of halt loop"
    elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|XSAVE FAIL|FPU FAIL|USER FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
        bad "unexpected failure diagnostic"
        tail -n 80 "$out" >&2 || true
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "BOOT OK count != 1"
    elif [[ "$(grep -aoF 'KATANA: XSAVE OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "XSAVE OK count != 1"
    elif [[ "$(grep -aoF 'XSAVE: state ok' "$out" | wc -l | tr -d ' ')" != "1" ]] ||
         [[ "$(grep -aoF 'XSAVE: fork ok' "$out" | wc -l | tr -d ' ')" != "1" ]] ||
         [[ "$(grep -aoF 'XSAVE: exec ok' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "missing XSAVE phase marker"
        tail -n 80 "$out" >&2 || true
    elif ! grep -aqE '^XSAVE: summary mode=xsave stateBytes=832 preemptSwitches=[1-9][0-9]*$' "$out"; then
        bad "XSAVE summary mismatch"
        grep -aoE 'XSAVE: summary .*' "$out" >&2 || true
    elif [[ "$(grep -aoF 'ELF: child argv=child,avx' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "missing AVX child fixture marker"
        tail -n 80 "$out" >&2 || true
    else
        ok "XSAVE/AVX policy, YMM isolation, fork inheritance, exec reset ($out)"
    fi
fi

if (( fail == 0 )); then
    echo "xsave: all variants passed"
else
    echo "xsave: FAILED"
fi
exit "$fail"
