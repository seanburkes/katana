#!/usr/bin/env bash
# Build and boot one image per deliberate exception vector, asserting the
# normalized frame diagnostic on COM1 and that the kernel halts in place.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_EXC_TIMEOUT:-60}"
restore_build=1
cleanup_build() {
    if (( restore_build )); then
        just build >/dev/null 2>&1 || true
    fi
}
trap cleanup_build EXIT

fail=0
ok()  { printf '  ok    %s\n' "$*"; }
bad() { printf '  FAIL  %s\n' "$*"; fail=1; }

# vector expected diagnostic line (without newline) and whether it resumes.
# Format: vector|expect_line|completion_line
cases=(
    "0|KATANA: EXC 0 0x0000000000000000|"
    "3|KATANA: EXC 3 0x0000000000000000|KATANA: EXC OK"
    "6|KATANA: EXC 6 0x0000000000000000|"
    "8|KATANA: EXC 8 0x0000000000000000|"
    "13|KATANA: EXC 13 0x0000000000000402|"
    "14|KATANA: EXC 14 0x0000000000000000 cr2=0x00000000dead0000|"
)

for entry in "${cases[@]}"; do
    IFS='|' read -r vec expect completion <<<"$entry"
    out="build/serial-exc-$vec.bin"

    if ! KATANA_NIM_DEFINES="-d:KatanaExcTest=$vec" just build >/dev/null 2>&1; then
        bad "vector $vec: build failed"
        continue
    fi

    tools/boot/run-qemu.sh </dev/null >"$out" 2>&1 &
    qemu_pid=$!
    deadline=$(( SECONDS + timeout_s ))
    found=0

    while (( SECONDS < deadline )); do
        if grep -aqF "$expect" "$out"; then
            found=1
            break
        fi
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL)' "$out"; then
            break
        fi
        if ! kill -0 "$qemu_pid" 2>/dev/null; then
            break
        fi
        sleep 0.2
    done

    # Give the kernel time to print any extra line and settle in its halt loop.
    sleep 0.3
    alive=0
    kill -0 "$qemu_pid" 2>/dev/null && alive=1
    kill "$qemu_pid" 2>/dev/null || true
    wait "$qemu_pid" 2>/dev/null || true

    if (( ! found )); then
        bad "vector $vec: missing '$expect' in $out"
        tail -n 10 "$out" >&2 || true
        continue
    fi
    if (( ! alive )); then
        bad "vector $vec: QEMU exited instead of halt loop"
        continue
    fi
    if grep -aqE 'KATANA: (PANIC|BOOT FAIL)' "$out"; then
        bad "vector $vec: unexpected failure text"
        continue
    fi

    boot_count="$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')"
    exc_count="$(grep -aoF "$expect" "$out" | wc -l | tr -d ' ')"
    if [[ "$boot_count" != "1" ]]; then
        bad "vector $vec: BOOT OK count $boot_count != 1"
        continue
    fi
    if [[ "$exc_count" != "1" ]]; then
        bad "vector $vec: diagnostic count $exc_count != 1"
        continue
    fi

    if [[ -n "$completion" ]]; then
        comp_count="$(grep -aoF "$completion" "$out" | wc -l | tr -d ' ')"
        if [[ "$comp_count" != "1" ]]; then
            bad "vector $vec: completion '$completion' count $comp_count != 1"
            continue
        fi
    elif grep -aqF 'KATANA: EXC OK' "$out"; then
        bad "vector $vec: fatal vector unexpectedly resumed"
        continue
    fi

    ok "vector $vec: '$expect' once, halted ($out)"
done

if (( fail == 0 )); then
    echo "exceptions: all vectors passed"
else
    echo "exceptions: FAILED"
fi
exit "$fail"
