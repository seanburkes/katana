#!/usr/bin/env bash
# Build and boot the fork/COW self-test: frame refcounts, COW clone/break model,
# shared open-file descriptions, and the ring-3 forkprobe fixture.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_FORK_TIMEOUT:-180}"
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
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|FORK FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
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

if ! KATANA_NIM_DEFINES="-d:KatanaForkTest=1" just build >/dev/null 2>&1; then
    bad "build failed"
else
    out="build/serial-fork.bin"
    read -r found alive <<<"$(run_boot "$out" 'KATANA: FORK OK')"
    if (( ! found )); then
        bad "missing 'KATANA: FORK OK' in $out"
        tail -n 80 "$out" >&2 || true
    elif (( ! alive )); then
        bad "QEMU exited instead of halt loop"
    elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|FORK FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
        bad "unexpected failure diagnostic"
        tail -n 80 "$out" >&2 || true
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "BOOT OK count != 1"
    elif [[ "$(grep -aoF 'KATANA: FORK OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "FORK OK count != 1"
    elif [[ "$(grep -aoF 'FORK: model ok' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "model ok line count != 1"
    elif [[ "$(grep -aoF 'FORK: probe ok' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "probe ok line count != 1"
    elif [[ "$(grep -aoF 'EXEC: probe argc=2 argv=plain,forked cwd=/work' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "fork+exec probe line count != 1"
    elif [[ "$(grep -aoF 'USER: FAULT vec=14' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "expected one contained child fault line"
    elif ! grep -aqF "FORK: summary forks=11 forkFaults=1 cowBreaks=16 cowFaults=0" "$out"; then
        bad "fork phase summary mismatch"
        grep -aoE 'FORK: summary .*' "$out" >&2 || true
    else
        ok "model + ring-3 fork/COW checks ($out)"
    fi
fi

if (( fail == 0 )); then
    echo "fork: all variants passed"
else
    echo "fork: FAILED"
fi
exit "$fail"
