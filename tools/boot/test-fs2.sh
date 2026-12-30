#!/usr/bin/env bash
# Build and boot the KATFS2 writable filesystem self-test twice on the same
# disposable data disk: boot 1 validates metadata/model/ring-3 operations and
# creates persisted files; boot 2 remounts and verifies persistence.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_FS2_TIMEOUT:-180}"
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
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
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

if ! KATANA_NIM_DEFINES="-d:KatanaFs2Test=1" just build >/dev/null 2>&1; then
    bad "build failed"
else
    out1="build/serial-fs2-1.bin"
    read -r found alive <<<"$(run_boot "$out1" 'KATANA: FS2 PHASE1 OK')"
    if (( ! found )); then
        bad "boot1: missing 'KATANA: FS2 PHASE1 OK' in $out1"
        tail -n 40 "$out1" >&2 || true
    elif (( ! alive )); then
        bad "boot1: QEMU exited instead of halt loop"
    elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out1"; then
        bad "boot1: unexpected failure diagnostic"
        tail -n 40 "$out1" >&2 || true
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out1" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "boot1: BOOT OK count != 1"
    elif [[ "$(grep -aoF 'KATANA: FS2 PHASE1 OK' "$out1" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "boot1: PHASE1 OK count != 1"
    elif ! grep -aqF 'FS2: malformed cases=33' "$out1"; then
        bad "boot1: malformed case count mismatch"
        tail -n 40 "$out1" >&2 || true
    elif ! grep -aqF 'FS2: probe ok' "$out1"; then
        bad "boot1: ring-3 probe failed"
        tail -n 40 "$out1" >&2 || true
    elif ! grep -aqF 'FS2: entry capacity created=24' "$out1"; then
        bad "boot1: entry exhaustion diagnostic mismatch"
        tail -n 40 "$out1" >&2 || true
    elif ! grep -aqF 'FS2: phase1 entries=32 usedBlocks=2 freeBlocks=32749 creates=36 unlinks=4 writes=650' "$out1"; then
        bad "boot1: phase1 summary mismatch"
        tail -n 40 "$out1" >&2 || true
    else
        out2="build/serial-fs2-2.bin"
        read -r found alive <<<"$(run_boot "$out2" 'KATANA: FS2 OK')"
        if (( ! found )); then
            bad "boot2: missing 'KATANA: FS2 OK' in $out2"
            tail -n 40 "$out2" >&2 || true
        elif (( ! alive )); then
            bad "boot2: QEMU exited instead of halt loop"
        elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|FS2 FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out2"; then
            bad "boot2: unexpected failure diagnostic"
            tail -n 40 "$out2" >&2 || true
        elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out2" | wc -l | tr -d ' ')" != "1" ]]; then
            bad "boot2: BOOT OK count != 1"
        elif [[ "$(grep -aoF 'KATANA: FS2 OK' "$out2" | wc -l | tr -d ' ')" != "1" ]]; then
            bad "boot2: FS2 OK count != 1"
        elif ! grep -aqF 'FS2: phase2 entries=32 usedBlocks=2 freeBlocks=32749 reads=52 writes=3' "$out2"; then
            bad "boot2: phase2 summary mismatch"
            tail -n 40 "$out2" >&2 || true
        else
            hello_sha="$(printf 'KATANA initramfs\n' | sha256sum | cut -d' ' -f1)"
            note_sha="$(printf 'KATANA writable\nr2\n' | sha256sum | cut -d' ' -f1)"
            check_out="$(python3 tools/boot/katfs2.py check "$data_img" \
                --expect-sha256 "persist/hello.txt=$hello_sha" \
                --expect-sha256 "persist/note.txt=$note_sha" 2>&1 || true)"
            if [[ "$check_out" != "KATFS2: check ok files=3 dirs=29 links=0 usedBlocks=2 freeBlocks=32749" ]]; then
                bad "host disk check failed: $check_out"
            else
                ok "boot1 metadata/model/ring-3 + boot2 persistence + host KATFS2 check ($out1, $out2)"
            fi
        fi
    fi
fi

if (( fail == 0 )); then
    echo "fs2: all variants passed"
else
    echo "fs2: FAILED"
fi
exit "$fail"
