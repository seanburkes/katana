#!/usr/bin/env bash
# Build and boot the KATFS2 journal/crash-recovery self-test four times on the
# same disposable disk, then verify the final raw image on the host.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_JOURNAL_TIMEOUT:-180}"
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
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|JOURNAL FAIL|FS2 FAIL|FS FAIL|ELF FAIL|USER FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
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

check_boot() { # boot output marker extra_regex label
    local boot="$1" out="$2" marker="$3" extra="$4" label="$5"
    if ! grep -aqF "$marker" "$out"; then
        bad "$label: missing '$marker' in $out"
        tail -n 60 "$out" >&2 || true
        return 1
    fi
    if grep -aqE 'KATANA: (PANIC|BOOT FAIL|JOURNAL FAIL|FS2 FAIL|FS FAIL|ELF FAIL|USER FAIL|TASK FAIL|SCHED FAIL|EXC|IRQ )' "$out"; then
        bad "$label: unexpected failure diagnostic"
        tail -n 60 "$out" >&2 || true
        return 1
    fi
    if [[ "$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "$label: BOOT OK count != 1"
        return 1
    fi
    if [[ "$(grep -aoF "$marker" "$out" | wc -l | tr -d ' ')" != "1" ]]; then
        bad "$label: marker count != 1"
        return 1
    fi
    if [[ -n "$extra" ]] && ! grep -aqE "$extra" "$out"; then
        bad "$label: missing summary matching '$extra'"
        grep -aoE 'JOURNAL: phase.*' "$out" >&2 || true
        return 1
    fi
    return 0
}

if ! KATANA_NIM_DEFINES="-d:KatanaJournalTest=1" just build >/dev/null 2>&1; then
    bad "build failed"
else
    out1="build/serial-journal-1.bin"
    read -r found alive <<<"$(run_boot "$out1" 'KATANA: JOURNAL PHASE1 OK')"
    if (( ! found )); then
        bad "boot1: missing 'KATANA: JOURNAL PHASE1 OK' in $out1"
        tail -n 60 "$out1" >&2 || true
    elif (( ! alive )); then
        bad "boot1: QEMU exited instead of halt loop"
    elif check_boot boot1 "$out1" 'KATANA: JOURNAL PHASE1 OK' '^JOURNAL: phase1 commits=[1-9][0-9]* replays=0$' boot1; then
        out2="build/serial-journal-2.bin"
        read -r found alive <<<"$(run_boot "$out2" 'KATANA: JOURNAL PHASE2 OK')"
        if (( ! found )); then
            bad "boot2: missing 'KATANA: JOURNAL PHASE2 OK' in $out2"
            tail -n 60 "$out2" >&2 || true
        elif (( ! alive )); then
            bad "boot2: QEMU exited instead of halt loop"
        elif check_boot boot2 "$out2" 'KATANA: JOURNAL PHASE2 OK' '^JOURNAL: phase2 replays=0 recovered=0$' boot2; then
            out3="build/serial-journal-3.bin"
            read -r found alive <<<"$(run_boot "$out3" 'KATANA: JOURNAL PHASE3 OK')"
            if (( ! found )); then
                bad "boot3: missing 'KATANA: JOURNAL PHASE3 OK' in $out3"
                tail -n 60 "$out3" >&2 || true
            elif (( ! alive )); then
                bad "boot3: QEMU exited instead of halt loop"
            elif check_boot boot3 "$out3" 'KATANA: JOURNAL PHASE3 OK' '^JOURNAL: phase3 replays=1 recovered=[1-9][0-9]*$' boot3; then
                out4="build/serial-journal-4.bin"
                read -r found alive <<<"$(run_boot "$out4" 'KATANA: JOURNAL OK')"
                if (( ! found )); then
                    bad "boot4: missing 'KATANA: JOURNAL OK' in $out4"
                    tail -n 60 "$out4" >&2 || true
                elif (( ! alive )); then
                    bad "boot4: QEMU exited instead of halt loop"
                elif check_boot boot4 "$out4" 'KATANA: JOURNAL OK' '^JOURNAL: phase4 replays=1 recovered=[1-9][0-9]* live=8 used=7$' boot4; then
                    sha1="$(printf '1\n' | sha256sum | cut -d' ' -f1)"
                    sha2="$(printf '2\n' | sha256sum | cut -d' ' -f1)"
                    sha3="$(printf '3\n' | sha256sum | cut -d' ' -f1)"
                    shaseed="$(printf 'seed\n' | sha256sum | cut -d' ' -f1)"
                    shaold="$(printf 'old\n' | sha256sum | cut -d' ' -f1)"
                    shaafter="$(printf 'after\n' | sha256sum | cut -d' ' -f1)"
                    shamid="$(printf 'mid!\n' | sha256sum | cut -d' ' -f1)"
                    check_out="$(python3 tools/boot/katfs2.py check "$data_img" \
                        --expect-sha256 "j/p1=$sha1" \
                        --expect-sha256 "j/p2=$sha2" \
                        --expect-sha256 "j/p3=$sha3" \
                        --expect-sha256 "j/seed=$shaseed" \
                        --expect-sha256 "j/crashfile=$shaold" \
                        --expect-sha256 "j/afterbase=$shaafter" \
                        --expect-sha256 "j/midbase=$shamid" 2>&1 || true)"
                    want="KATFS2: check ok files=7 dirs=1 links=0 usedBlocks=7 freeBlocks=32488"
                    if [[ "$check_out" != "$want" ]]; then
                        bad "host disk check failed: $check_out (want $want)"
                    else
                        ok "journal normal writes + before-commit/after-commit/mid-checkpoint crash recovery + host check ($out1..$out4)"
                    fi
                fi
            fi
        fi
    fi
fi

if (( fail == 0 )); then
    echo "journal: all variants passed"
else
    echo "journal: FAILED"
fi
exit "$fail"
