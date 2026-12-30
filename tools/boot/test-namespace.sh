#!/usr/bin/env bash
# Build and boot the rename/rmdir namespace self-test twice on the same
# disposable KATFS2 disk: boot 1 validates kernel/VFS/ring-3 operations and
# persists renamed/removed entries; boot 2 remounts and verifies persistence.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_NAMESPACE_TIMEOUT:-180}"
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
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|NAMESPACE FAIL|FS2 FAIL|FS FAIL|ELF FAIL|USER FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )|NAMEPROBE: bad step' "$out"; then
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

if ! KATANA_NIM_DEFINES="-d:KatanaNamespaceTest=1" just build >/dev/null 2>&1; then
    bad "build failed"
else
    out1="build/serial-namespace-1.bin"
    read -r found alive <<<"$(run_boot "$out1" 'KATANA: NAMESPACE PHASE1 OK')"
    if (( ! found )); then
        bad "boot1: missing 'KATANA: NAMESPACE PHASE1 OK' in $out1"
        tail -n 60 "$out1" >&2 || true
    elif (( ! alive )); then
        bad "boot1: QEMU exited instead of halt loop"
    elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|NAMESPACE FAIL|FS2 FAIL|FS FAIL|ELF FAIL|USER FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )|NAMEPROBE: bad step' "$out1"; then
        bad "boot1: unexpected failure diagnostic"
        tail -n 60 "$out1" >&2 || true
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out1" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "boot1: BOOT OK count != 1"
    elif [[ "$(grep -aoF 'KATANA: NAMESPACE PHASE1 OK' "$out1" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "boot1: PHASE1 OK count != 1"
    elif [[ "$(grep -aoF 'NAMEPROBE: ok' "$out1" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "boot1: ring-3 nameprobe failed"
    elif ! grep -aqE '^NAMESPACE: phase1 renames=[1-9][0-9]* rmdirs=[1-9][0-9]* live=5$' "$out1"; then
        bad "boot1: phase1 summary mismatch"
        grep -aoE 'NAMESPACE: phase1 .*' "$out1" >&2 || true
    else
        out2="build/serial-namespace-2.bin"
        read -r found alive <<<"$(run_boot "$out2" 'KATANA: NAMESPACE OK')"
        if (( ! found )); then
            bad "boot2: missing 'KATANA: NAMESPACE OK' in $out2"
            tail -n 60 "$out2" >&2 || true
        elif (( ! alive )); then
            bad "boot2: QEMU exited instead of halt loop"
        elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|NAMESPACE FAIL|FS2 FAIL|FS FAIL|ELF FAIL|USER FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )|NAMEPROBE: bad step' "$out2"; then
            bad "boot2: unexpected failure diagnostic"
            tail -n 60 "$out2" >&2 || true
        elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out2" | wc -l | tr -d ' ')" != "1" ]]; then
            bad "boot2: BOOT OK count != 1"
        elif [[ "$(grep -aoF 'KATANA: NAMESPACE OK' "$out2" | wc -l | tr -d ' ')" != "1" ]]; then
            bad "boot2: NAMESPACE OK count != 1"
        elif ! grep -aqE '^NAMESPACE: phase2 renames=[1-9][0-9]* rmdirs=[1-9][0-9]* live=5$' "$out2"; then
            bad "boot2: phase2 summary mismatch"
            grep -aoE 'NAMESPACE: phase2 .*' "$out2" >&2 || true
        else
            persisted_sha="$(printf 'persisted' | sha256sum | cut -d' ' -f1)"
            nested_sha="$(printf 'nested' | sha256sum | cut -d' ' -f1)"
            check_out="$(python3 tools/boot/katfs2.py check "$data_img" \
                --expect-sha256 "persist/new.txt=$persisted_sha" \
                --expect-sha256 "pdir_new/sub/keep.txt=$nested_sha" 2>&1 || true)"
            if [[ "$check_out" != "KATFS2: check ok files=2 dirs=3 links=0 usedBlocks=2 freeBlocks=32493" ]]; then
                bad "host disk check failed: $check_out"
            else
                ok "rename/rmdir model + ring-3 probe + cwd/open-handle + boot2 persistence ($out1, $out2)"
            fi
        fi
    fi
fi

if (( fail == 0 )); then
    echo "namespace: all variants passed"
else
    echo "namespace: FAILED"
fi
exit "$fail"
