#!/usr/bin/env bash
# Build and boot the environment strings and argv[0] synthesis self-test.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_ENV_TIMEOUT:-180}"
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
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|ENV FAIL|FS2 FAIL|FS FAIL|ELF FAIL|USER FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )|ENVPROBE: bad step' "$out"; then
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

if ! KATANA_NIM_DEFINES="-d:KatanaEnvTest=1" just build >/dev/null 2>&1; then
    bad "build failed"
else
    out="build/serial-env.bin"
    read -r found alive <<<"$(run_boot "$out" 'KATANA: ENV OK')"
    if (( ! found )); then
        bad "missing 'KATANA: ENV OK' in $out"
        tail -n 80 "$out" >&2 || true
    elif (( ! alive )); then
        bad "QEMU exited instead of halt loop"
    elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|ENV FAIL|FS2 FAIL|FS FAIL|ELF FAIL|USER FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )|ENVPROBE: bad step' "$out"; then
        bad "unexpected failure diagnostic"
        tail -n 80 "$out" >&2 || true
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "BOOT OK count != 1"
    elif [[ "$(grep -aoF 'KATANA: ENV OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "ENV OK count != 1"
    elif ! grep -aqF 'ENV: model ok' "$out"; then
        bad "missing environment model marker"
    elif ! grep -aqE '^ENV: summary getenvs=[1-9][0-9]* setenvs=[1-9][0-9]* unsets=[1-9][0-9]* entries=[1-9][0-9]* errors=[1-9][0-9]* faults=[1-9][0-9]* forks=1 spawns=1 execs=1$' "$out"; then
        bad "environment summary mismatch"
        grep -aoE 'ENV: summary .*' "$out" >&2 || true
    else
        missing=0
        for line in \
            'ENVPROBE: stack ok' \
            'ENVPROBE: fork ok' \
            'ENVPROBE: spawn ok' \
            'ENVPROBE: spawned ok' \
            'ENVPROBE: exec ok'; do
            if [[ "$(grep -aoF "$line" "$out" | wc -l | tr -d ' ')" != "1" ]]; then
                bad "diagnostic '$line' count != 1"
                missing=1
            fi
        done
        if (( missing )); then
            tail -n 80 "$out" >&2 || true
        else
            ok "environment model + ring-3 syscalls + fork/spawn/exec inheritance + argv[0] synthesis ($out)"
        fi
    fi
fi

if (( fail == 0 )); then
    echo "env: all variants passed"
else
    echo "env: FAILED"
fi
exit "$fail"
