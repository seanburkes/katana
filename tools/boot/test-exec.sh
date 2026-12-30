#!/usr/bin/env bash
# Build and boot the exec/writable-ELF self-test twice on the same disposable
# data disk: boot 1 copies the probe to KATFS2 and tests model + ring-3 paths;
# boot 2 remounts the disk, verifies the persisted bytes, and executes again.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_EXEC_TIMEOUT:-180}"
data_img="build/data.img"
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
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|EXEC FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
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

if ! KATANA_NIM_DEFINES="-d:KatanaExecTest=1" just build >/dev/null 2>&1; then
    bad "build failed"
else
    probe_size="$(stat -c %s build/elf-fixtures/execprobe.elf)"
    probe_blocks=$(( (probe_size + 511) / 512 ))
    used_blocks=$(( probe_blocks + 1 ))
    free_blocks=$(( 32751 - used_blocks ))
    probe_sha="$(sha256sum build/elf-fixtures/execprobe.elf | cut -d' ' -f1)"
    data_sha="$(printf 'EXECDATA' | sha256sum | cut -d' ' -f1)"

    out1="build/serial-exec-1.bin"
    read -r found alive <<<"$(run_boot "$out1" 'KATANA: EXEC PHASE1 OK')"
    if (( ! found )); then
        bad "boot1: missing 'KATANA: EXEC PHASE1 OK' in $out1"
        tail -n 60 "$out1" >&2 || true
    elif (( ! alive )); then
        bad "boot1: QEMU exited instead of halt loop"
    elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|EXEC FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out1"; then
        bad "boot1: unexpected failure diagnostic"
        tail -n 60 "$out1" >&2 || true
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out1" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "boot1: BOOT OK count != 1"
    elif [[ "$(grep -aoF 'KATANA: EXEC PHASE1 OK' "$out1" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "boot1: EXEC PHASE1 OK count != 1"
    elif ! grep -aqF "EXEC: phase1 entries=3 usedBlocks=$used_blocks spawns=1 execs=1 execFaults=6 waits=1" "$out1"; then
        bad "boot1: phase1 summary mismatch"
        grep -aoE 'EXEC: phase1 .*' "$out1" >&2 || true
    elif [[ "$(grep -aoF 'EXEC: probe argc=2 argv=plain,writable cwd=/' "$out1" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "boot1: plain writable probe line count != 1"
    elif [[ "$(grep -aoF 'EXEC: probe argc=2 argv=plain,spawned cwd=/' "$out1" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "boot1: spawned probe line count != 1"
    elif [[ "$(grep -aoF 'EXEC: spawn status=0' "$out1" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "boot1: spawn status line count != 1"
    elif [[ "$(grep -aoF 'EXEC: failures ok' "$out1" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "boot1: failures ok line count != 1"
    elif [[ "$(grep -aoF 'EXEC: after argc=3 argv=after,kept,/work cwd=/work fd=CDATA' "$out1" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "boot1: after probe line count != 1"
    else
        out2="build/serial-exec-2.bin"
        read -r found alive <<<"$(run_boot "$out2" 'KATANA: EXEC OK')"
        if (( ! found )); then
            bad "boot2: missing 'KATANA: EXEC OK' in $out2"
            tail -n 60 "$out2" >&2 || true
        elif (( ! alive )); then
            bad "boot2: QEMU exited instead of halt loop"
        elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|EXEC FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out2"; then
            bad "boot2: unexpected failure diagnostic"
            tail -n 60 "$out2" >&2 || true
        elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out2" | wc -l | tr -d ' ')" != "1" ]]; then
            bad "boot2: BOOT OK count != 1"
        elif [[ "$(grep -aoF 'KATANA: EXEC OK' "$out2" | wc -l | tr -d ' ')" != "1" ]]; then
            bad "boot2: EXEC OK count != 1"
        elif ! grep -aqF "EXEC: phase2 entries=3 usedBlocks=$used_blocks spawns=0 execs=1 execFaults=6 waits=0" "$out2"; then
            bad "boot2: phase2 summary mismatch"
            grep -aoE 'EXEC: phase2 .*' "$out2" >&2 || true
        elif [[ "$(grep -aoF 'EXEC: probe argc=2 argv=plain,persisted cwd=/' "$out2" | wc -l | tr -d ' ')" != "1" ]]; then
            bad "boot2: persisted plain probe line count != 1"
        elif [[ "$(grep -aoF 'EXEC: failures ok' "$out2" | wc -l | tr -d ' ')" != "1" ]]; then
            bad "boot2: failures ok line count != 1"
        elif [[ "$(grep -aoF 'EXEC: after argc=3 argv=after,kept,/work cwd=/work fd=CDATA' "$out2" | wc -l | tr -d ' ')" != "1" ]]; then
            bad "boot2: after probe line count != 1"
        else
            check_out="$(python3 tools/boot/katfs2.py check "$data_img" \
                --expect-sha256 "work/execprobe=$probe_sha" \
                --expect-sha256 "work/execdata.txt=$data_sha" 2>&1 || true)"
            want_check="KATFS2: check ok files=2 dirs=1 links=0 usedBlocks=$used_blocks freeBlocks=$free_blocks"
            if [[ "$check_out" != "$want_check" ]]; then
                bad "host disk check failed: $check_out (want $want_check)"
            else
                ok "boot1 model/ring-3 + boot2 persistence + host KATFS2 check ($out1, $out2)"
            fi
        fi
    fi
fi

if (( fail == 0 )); then
    echo "exec: all variants passed"
else
    echo "exec: FAILED"
fi
exit "$fail"
