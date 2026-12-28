#!/usr/bin/env bash
# Build and boot the ELF64 loader and process-lifecycle self-test.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_ELF_TIMEOUT:-120}"
cleanup_build() {
    just build >/dev/null 2>&1 || true
}
trap cleanup_build EXIT

fail=0
ok()  { printf '  ok    %s\n' "$*"; }
bad() { printf '  FAIL  %s\n' "$*"; fail=1; }

out="build/serial-elf-1.bin"
if ! KATANA_NIM_DEFINES="-d:KatanaElfTest=1" just build >/dev/null 2>&1; then
    bad "positive: build failed"
else
    : > "$out"
    tools/boot/run-qemu.sh </dev/null >"$out" 2>&1 &
    qemu_pid=$!
    deadline=$(( SECONDS + timeout_s ))
    found=0
    while (( SECONDS < deadline )); do
        if grep -aqF 'KATANA: ELF OK' "$out"; then
            found=1
            break
        fi
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|IRQ )' "$out"; then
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

    summary='ELF: summary spawns=1 spawnfaults=1 waits=1 waitblocks=1 reaps=1 errors=2 badcopies=2'
    if (( ! found )); then
        bad "positive: missing 'KATANA: ELF OK' in $out"
        tail -n 40 "$out" >&2 || true
    elif (( ! alive )); then
        bad "positive: QEMU exited instead of halt loop"
    elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
        bad "positive: unexpected failure diagnostic"
        tail -n 40 "$out" >&2 || true
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "positive: BOOT OK count != 1"
    elif [[ "$(grep -aoF 'KATANA: ELF OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "positive: ELF OK count != 1"
    elif [[ "$(grep -aoF 'KATANA:' "$out" | wc -l | tr -d ' ')" != "2" ]]; then
        bad "positive: KATANA diagnostic count != 2"
    elif [[ "$(grep -aoF 'ELF: malformed cases=20' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "positive: malformed corpus count mismatch"
    elif [[ "$(grep -aoF 'ELF: child argv=child,gamma' "$out" | wc -l | tr -d ' ')" != "2" ]]; then
        bad "positive: child argv output count != 2"
    elif [[ "$(grep -aoF 'USER: FAULT vec=14' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "positive: fault fixture diagnostic count != 1"
    elif [[ "$(grep -aoF 'ELF: parent bad-root spawn ok' "$out" | wc -l | tr -d ' ')" != "1" ]] ||
         [[ "$(grep -aoF 'ELF: parent nonchild wait ok' "$out" | wc -l | tr -d ' ')" != "1" ]] ||
         [[ "$(grep -aoF 'ELF: parent argv=alpha,beta' "$out" | wc -l | tr -d ' ')" != "1" ]] ||
         [[ "$(grep -aoF 'ELF: parent bad waitptr ok' "$out" | wc -l | tr -d ' ')" != "1" ]] ||
         [[ "$(grep -aoF 'ELF: parent reaped child status=42' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "positive: missing parent lifecycle diagnostics"
        tail -n 40 "$out" >&2 || true
    elif ! grep -aqF "$summary" "$out"; then
        bad "positive: missing summary '$summary'"
        tail -n 40 "$out" >&2 || true
    else
        ok "positive: malformed rejection, argv stacks, spawn/wait/reap, fault status ($out)"
    fi
fi

if (( fail == 0 )); then
    echo "elf: all variants passed"
else
    echo "elf: FAILED"
fi
exit "$fail"
