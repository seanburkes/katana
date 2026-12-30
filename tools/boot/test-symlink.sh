#!/usr/bin/env bash
# Build and boot the symbolic-link/path-resolution self-test twice on the same
# disposable KATFS2 disk: boot 1 validates kernel/VFS/ring-3 behavior and
# persists one link; boot 2 remounts and verifies persistence plus chained links.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_SYMLINK_TIMEOUT:-180}"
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
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|SYMLINK FAIL|NAMESPACE FAIL|FS2 FAIL|FS FAIL|ELF FAIL|USER FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )|LINKPROBE: bad step' "$out"; then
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

if ! KATANA_NIM_DEFINES="-d:KatanaSymlinkTest=1" just build >/dev/null 2>&1; then
    bad "build failed"
else
    out1="build/serial-symlink-1.bin"
    read -r found alive <<<"$(run_boot "$out1" 'KATANA: SYMLINK PHASE1 OK')"
    if (( ! found )); then
        bad "boot1: missing 'KATANA: SYMLINK PHASE1 OK' in $out1"
        tail -n 60 "$out1" >&2 || true
    elif (( ! alive )); then
        bad "boot1: QEMU exited instead of halt loop"
    elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|SYMLINK FAIL|NAMESPACE FAIL|FS2 FAIL|FS FAIL|ELF FAIL|USER FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )|LINKPROBE: bad step' "$out1"; then
        bad "boot1: unexpected failure diagnostic"
        tail -n 60 "$out1" >&2 || true
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out1" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "boot1: BOOT OK count != 1"
    elif [[ "$(grep -aoF 'KATANA: SYMLINK PHASE1 OK' "$out1" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "boot1: PHASE1 OK count != 1"
    elif [[ "$(grep -aoF 'LINKPROBE: ok' "$out1" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "boot1: ring-3 linkprobe failed"
    elif ! grep -aqE '^SYMLINK: phase1 links=[1-9][0-9]* live=3$' "$out1"; then
        bad "boot1: phase1 summary mismatch"
        grep -aoE 'SYMLINK: phase1 .*' "$out1" >&2 || true
    else
        out2="build/serial-symlink-2.bin"
        read -r found alive <<<"$(run_boot "$out2" 'KATANA: SYMLINK OK')"
        if (( ! found )); then
            bad "boot2: missing 'KATANA: SYMLINK OK' in $out2"
            tail -n 60 "$out2" >&2 || true
        elif (( ! alive )); then
            bad "boot2: QEMU exited instead of halt loop"
        elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|SYMLINK FAIL|NAMESPACE FAIL|FS2 FAIL|FS FAIL|ELF FAIL|USER FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )|LINKPROBE: bad step' "$out2"; then
            bad "boot2: unexpected failure diagnostic"
            tail -n 60 "$out2" >&2 || true
        elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out2" | wc -l | tr -d ' ')" != "1" ]]; then
            bad "boot2: BOOT OK count != 1"
        elif [[ "$(grep -aoF 'KATANA: SYMLINK OK' "$out2" | wc -l | tr -d ' ')" != "1" ]]; then
            bad "boot2: SYMLINK OK count != 1"
        elif ! grep -aqE '^SYMLINK: phase2 links=[1-9][0-9]* live=3$' "$out2"; then
            bad "boot2: phase2 summary mismatch"
            grep -aoE 'SYMLINK: phase2 .*' "$out2" >&2 || true
        else
            persisted_sha="$(printf 'persisted' | sha256sum | cut -d' ' -f1)"
            check_out="$(python3 tools/boot/katfs2.py check "$data_img" \
                --expect-sha256 "persist/file.txt=$persisted_sha" \
                --expect-link "persist/link=file.txt" 2>&1 || true)"
            if [[ "$check_out" != "KATFS2: check ok files=1 dirs=1 links=1 usedBlocks=2 freeBlocks=32493" ]]; then
                bad "host disk check failed: $check_out"
            else
                ok "symlink model + ring-3 probe + path resolution + boot2 persistence ($out1, $out2)"
            fi
        fi
    fi
fi

if (( fail == 0 )); then
    echo "symlink: all variants passed"
else
    echo "symlink: FAILED"
fi
exit "$fail"
