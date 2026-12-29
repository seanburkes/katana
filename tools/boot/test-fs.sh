#!/usr/bin/env bash
# Build and boot the read-only initramfs and filesystem syscall self-test.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_FS_TIMEOUT:-120}"
cleanup_build() {
    just build >/dev/null 2>&1 || true
}
trap cleanup_build EXIT

fail=0
ok()  { printf '  ok    %s\n' "$*"; }
bad() { printf '  FAIL  %s\n' "$*"; fail=1; }

out="build/serial-fs-1.bin"
if ! KATANA_NIM_DEFINES="-d:KatanaFsTest=1" just build >/dev/null 2>&1; then
    bad "positive: build failed"
else
    : > "$out"
    tools/boot/run-qemu.sh </dev/null >"$out" 2>&1 &
    qemu_pid=$!
    deadline=$(( SECONDS + timeout_s ))
    found=0
    while (( SECONDS < deadline )); do
        if grep -aqF 'KATANA: FS OK' "$out"; then
            found=1
            break
        fi
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|IRQ )' "$out"; then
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

    summary='FS: summary malformed=21 entries=20 opens=6 reads=3 dirReads=5 spawns=2 orphans=1'
    if (( ! found )); then
        bad "positive: missing 'KATANA: FS OK' in $out"
        tail -n 40 "$out" >&2 || true
    elif (( ! alive )); then
        bad "positive: QEMU exited instead of halt loop"
    elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|FS FAIL|ELF FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
        bad "positive: unexpected failure diagnostic"
        tail -n 40 "$out" >&2 || true
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "positive: BOOT OK count != 1"
    elif [[ "$(grep -aoF 'KATANA: FS OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "positive: FS OK count != 1"
    elif [[ "$(grep -aoF 'KATANA:' "$out" | wc -l | tr -d ' ')" != "2" ]]; then
        bad "positive: KATANA diagnostic count != 2"
    elif [[ "$(grep -aoF 'FS: malformed cases=21' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "positive: malformed archive count mismatch"
    elif grep -aqF 'FS: probe bad' "$out"; then
        bad "positive: probe reported a failed check"
        tail -n 40 "$out" >&2 || true
    elif ! grep -aqF "$summary" "$out"; then
        bad "positive: missing summary '$summary'"
        tail -n 40 "$out" >&2 || true
    else
        missing=0
        for line in \
            'FS: probe stat ok' \
            'FS: probe read ok' \
            'FS: probe path ok' \
            'FS: probe errors ok' \
            'FS: probe dir ok' \
            'FS: probe spawn ok' \
            'FS: probe ok' \
            'ELF: child argv=fsprobe,spawned' \
            'ELF: child argv=orphan,kid'; do
            if [[ "$(grep -aoF "$line" "$out" | wc -l | tr -d ' ')" != "1" ]]; then
                bad "positive: diagnostic '$line' count != 1"
                missing=1
            fi
        done
        if (( missing )); then
            tail -n 40 "$out" >&2 || true
        else
            ok "positive: archive validation, VFS errors, ring-3 fd/dir syscalls, path spawn, orphan reap ($out)"
        fi
    fi
fi

if (( fail == 0 )); then
    echo "fs: all variants passed"
else
    echo "fs: FAILED"
fi
exit "$fail"
