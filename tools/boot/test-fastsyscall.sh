#!/usr/bin/env bash
# Build and boot the fast SYSCALL/SYSRET path self-test: MSR policy, direct
# syscall ABI/register/flags checks, legacy int 0x80, fork/wait retry, exec,
# and timer preemption.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_FASTSYSCALL_TIMEOUT:-180}"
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
    tools/boot/run-qemu.sh </dev/null >"$out" 2>&1 &
    local qemu_pid=$!
    local deadline=$(( SECONDS + timeout_s ))
    local found=0
    while (( SECONDS < deadline )); do
        if grep -aqF "$marker" "$out"; then
            found=1
            break
        fi
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|FASTSYSCALL FAIL|USER FAIL|FPU FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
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

if ! KATANA_NIM_DEFINES="-d:KatanaFastSyscallTest=1" just build >/dev/null 2>&1; then
    bad "build failed"
else
    out="build/serial-fastsyscall.bin"
    read -r found alive <<<"$(run_boot "$out" 'KATANA: FASTSYSCALL OK')"
    if (( ! found )); then
        bad "missing 'KATANA: FASTSYSCALL OK' in $out"
        tail -n 80 "$out" >&2 || true
    elif (( ! alive )); then
        bad "QEMU exited instead of halt loop"
    elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|FASTSYSCALL FAIL|USER FAIL|FPU FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
        bad "unexpected failure diagnostic"
        tail -n 80 "$out" >&2 || true
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "BOOT OK count != 1"
    elif [[ "$(grep -aoF 'KATANA: FASTSYSCALL OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "FASTSYSCALL OK count != 1"
    elif [[ "$(grep -aoF 'FASTSYSCALL: probe ok' "$out" | wc -l | tr -d ' ')" != "1" ]] ||
         [[ "$(grep -aoF 'FASTSYSCALL: fork ok' "$out" | wc -l | tr -d ' ')" != "1" ]] ||
         [[ "$(grep -aoF 'FASTSYSCALL: exec ok' "$out" | wc -l | tr -d ' ')" != "1" ]] ||
         [[ "$(grep -aoF 'FASTSYSCALL: preempt ok' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "missing FASTSYSCALL phase marker"
        tail -n 80 "$out" >&2 || true
    elif [[ "$(grep -aoF 'LEGACY: int80ok' "$out" | wc -l | tr -d ' ')" != "1" ]] ||
         ! grep -aqF 'ELF: child argv=child,fast' "$out"; then
        bad "missing legacy int80 or exec child output"
        tail -n 80 "$out" >&2 || true
    elif ! grep -aqE '^FASTSYSCALL: summary fastEntries=19 sysret=15 preemptSwitches=[1-9][0-9]*$' "$out"; then
        bad "FASTSYSCALL summary mismatch"
        grep -aoE 'FASTSYSCALL: summary .*' "$out" >&2 || true
    else
        ok "MSR policy, fast syscall ABI, int80 compat, fork/wait, exec, preemption ($out)"
    fi
fi

if (( fail == 0 )); then
    echo "fastsyscall: all variants passed"
else
    echo "fastsyscall: FAILED"
fi
exit "$fail"
