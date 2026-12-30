#!/usr/bin/env bash
# Build and boot the KATFS2 block-cache self-test, then validate the final
# disk image on the host.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_CACHE_TIMEOUT:-180}"
data_img="build/data.img"
cleanup_build() {
    just build >/dev/null 2>&1 || true
}
trap cleanup_build EXIT

fail=0
ok()  { printf '  ok    %s\n' "$*"; }
bad() { printf '  FAIL  %s\n' "$*"; fail=1; }

out="build/serial-cache.bin"
if ! KATANA_NIM_DEFINES="-d:KatanaCacheTest=1" just build >/dev/null 2>&1; then
    bad "build failed"
else
    : > "$out"
    tools/boot/run-qemu.sh </dev/null >"$out" 2>&1 &
    qemu_pid=$!
    deadline=$(( SECONDS + timeout_s ))
    found=0
    while (( SECONDS < deadline )); do
        if grep -aqF 'KATANA: CACHE OK' "$out"; then
            found=1
            break
        fi
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|CACHE FAIL|JOURNAL FAIL|FS2 FAIL|FS FAIL|ELF FAIL|USER FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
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
    if (( ! found )); then
        bad "missing 'KATANA: CACHE OK' in $out"
        tail -n 60 "$out" >&2 || true
    elif (( ! alive )); then
        bad "QEMU exited instead of halt loop"
    elif grep -aqE 'KATANA: (PANIC|BOOT FAIL|CACHE FAIL|JOURNAL FAIL|FS2 FAIL|FS FAIL|ELF FAIL|USER FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
        bad "unexpected failure diagnostic"
        tail -n 60 "$out" >&2 || true
    elif [[ "$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "BOOT OK count != 1"
    elif [[ "$(grep -aoF 'KATANA: CACHE OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "CACHE OK count != 1"
    elif [[ "$(grep -aoF 'CACHE: model ok' "$out" | wc -l | tr -d ' ')" != "1" ]] ||
         [[ "$(grep -aoF 'CACHE: vfs ok' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "missing cache phase marker"
        tail -n 60 "$out" >&2 || true
    elif ! grep -aqE '^CACHE: summary hits=[1-9][0-9]* misses=[1-9][0-9]* writebacks=[1-9][0-9]* evictions=[1-9][0-9]* flushes=[1-9][0-9]*$' "$out"; then
        bad "cache summary mismatch"
        grep -aoE 'CACHE: summary .*' "$out" >&2 || true
    else
        sha="$(python3 -c 'import hashlib; print(hashlib.sha256(b"CACHE\n"*150).hexdigest())')"
        check_out="$(python3 tools/boot/katfs2.py check "$data_img" \
            --expect-sha256 "cache/file=$sha" 2>&1 || true)"
        want="KATFS2: check ok files=1 dirs=1 links=0 usedBlocks=2 freeBlocks=32493"
        if [[ "$check_out" != "$want" ]]; then
            bad "host disk check failed: $check_out (want $want)"
        else
            ok "cache model LRU/write-back/flush + KATFS2 VFS cache + host check ($out)"
        fi
    fi
fi

if (( fail == 0 )); then
    echo "cache: all variants passed"
else
    echo "cache: FAILED"
fi
exit "$fail"
