#!/usr/bin/env bash
# Build and boot the permissions/ownership/timestamp self-test twice on the
# same disposable KATFS2 disk: boot 1 validates metadata/permission/credential
# behavior, the ring-3 probe, and leaves persisted metadata; boot 2 remounts
# and verifies exact metadata plus post-remount mutation.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_PERM_TIMEOUT:-180}"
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
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|PERM FAIL|HARDLINK FAIL|SYMLINK FAIL|NAMESPACE FAIL|FS2 FAIL|FS FAIL|ELF FAIL|USER FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )|PERMPROBE: bad step' "$out"; then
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

if ! KATANA_NIM_DEFINES="-d:KatanaPermTest=1" just build >/dev/null 2>&1; then
    bad "build failed"
else
    out1="build/serial-perm-1.bin"
    read -r found alive <<<"$(run_boot "$out1" 'KATANA: PERM PHASE1 OK')"
    if (( ! found )); then
        bad "boot1: missing 'KATANA: PERM PHASE1 OK' in $out1"
        tail -n 60 "$out1" >&2 || true
    elif (( ! alive )); then
        bad "boot1: QEMU exited instead of halt loop"
    elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|PERM FAIL|HARDLINK FAIL|SYMLINK FAIL|NAMESPACE FAIL|FS2 FAIL|FS FAIL|ELF FAIL|USER FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )|PERMPROBE: bad step' "$out1"; then
        bad "boot1: unexpected failure diagnostic"
        tail -n 60 "$out1" >&2 || true
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out1" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "boot1: BOOT OK count != 1"
    elif [[ "$(grep -aoF 'KATANA: PERM PHASE1 OK' "$out1" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "boot1: PHASE1 OK count != 1"
    elif [[ "$(grep -aoF 'PERMPROBE: ok' "$out1" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "boot1: ring-3 permprobe failed"
    elif ! grep -aqE '^PERM: phase1 chmods=[1-9][0-9]* chowns=[1-9][0-9]* utimes=[1-9][0-9]* live=4 blocks=2$' "$out1"; then
        bad "boot1: phase1 summary mismatch"
        grep -aoE 'PERM: phase1 .*' "$out1" >&2 || true
    else
        out2="build/serial-perm-2.bin"
        read -r found alive <<<"$(run_boot "$out2" 'KATANA: PERM OK')"
        if (( ! found )); then
            bad "boot2: missing 'KATANA: PERM OK' in $out2"
            tail -n 60 "$out2" >&2 || true
        elif (( ! alive )); then
            bad "boot2: QEMU exited instead of halt loop"
        elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|PERM FAIL|HARDLINK FAIL|SYMLINK FAIL|NAMESPACE FAIL|FS2 FAIL|FS FAIL|ELF FAIL|USER FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )|PERMPROBE: bad step' "$out2"; then
            bad "boot2: unexpected failure diagnostic"
            tail -n 60 "$out2" >&2 || true
        elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out2" | wc -l | tr -d ' ')" != "1" ]]; then
            bad "boot2: BOOT OK count != 1"
        elif [[ "$(grep -aoF 'KATANA: PERM OK' "$out2" | wc -l | tr -d ' ')" != "1" ]]; then
            bad "boot2: PERM OK count != 1"
        elif ! grep -aqE '^PERM: phase2 chmods=[1-9][0-9]* chowns=[1-9][0-9]* utimes=[1-9][0-9]* live=4 blocks=2$' "$out2"; then
            bad "boot2: phase2 summary mismatch"
            grep -aoE 'PERM: phase2 .*' "$out2" >&2 || true
        else
            file_sha="$(printf 'persisted' | sha256sum | cut -d' ' -f1)"
            check_out="$(python3 tools/boot/katfs2.py check "$data_img" \
                --expect-sha256 "persist/file.txt=$file_sha" \
                --expect-link "persist/sym=file.txt" \
                --expect-link-count "persist/file.txt=2" \
                --expect-link-count "persist/hard=2" \
                --expect-mode "persist=750" \
                --expect-mode "persist/file.txt=640" \
                --expect-mode "persist/hard=640" \
                --expect-owner "persist=1000:100" \
                --expect-owner "persist/file.txt=4321:8765" \
                --expect-owner "persist/hard=4321:8765" \
                --expect-atime "persist/file.txt=333" \
                --expect-mtime "persist/file.txt=444" \
                --expect-atime "persist/hard=333" \
                --expect-mtime "persist/hard=444" 2>&1 || true)"
            if [[ "$check_out" != "KATFS2: check ok files=2 dirs=1 links=1 usedBlocks=2 freeBlocks=32493" ]]; then
                bad "host disk check failed: $check_out"
            else
                ok "permission/ownership/timestamp model + ring-3 probe + boot2 persistence + host KATFS2 checks ($out1, $out2)"
            fi
        fi
    fi
fi

if (( fail == 0 )); then
    echo "perm: all variants passed"
else
    echo "perm: FAILED"
fi
exit "$fail"
