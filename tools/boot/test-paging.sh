#!/usr/bin/env bash
# Build and boot the paging self-test and deliberate expected-#PF variants,
# asserting the serial line count and that the kernel halts in place.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_PAGING_TIMEOUT:-60}"
cleanup_build() {
    just build >/dev/null 2>&1 || true
}
trap cleanup_build EXIT

fail=0
ok()  { printf '  ok    %s\n' "$*"; }
bad() { printf '  FAIL  %s\n' "$*"; fail=1; }

# variant|expected diagnostic line|completion line (empty for fatal variants)
cases=(
    "1|KATANA: PAGING OK|"
    "10|KATANA: EXC 14 0x0000000000000000 cr2=0x0000004000003000|"
    "11|KATANA: EXC 14 0x0000000000000003 cr2=@TEXT@|"
    "12|KATANA: EXC 14 0x0000000000000011 cr2=0x0000004000004000|"
    "13|KATANA: EXC 14 0x0000000000000000 cr2=0x0000004000000000|"
)

for entry in "${cases[@]}"; do
    IFS='|' read -r variant expect completion <<<"$entry"
    out="build/serial-paging-$variant.bin"

    if ! KATANA_NIM_DEFINES="-d:KatanaPagingTest=$variant" just build >/dev/null 2>&1; then
        bad "variant $variant: build failed"
        continue
    fi

    text_hex="$(nm -n build/kernel.elf | awk '$3 == "__text_start" { print $1; exit }')"
    expect="${expect//@TEXT@/0x$text_hex}"

    tools/boot/run-qemu.sh </dev/null >"$out" 2>&1 &
    qemu_pid=$!
    deadline=$(( SECONDS + timeout_s ))
    found=0

    while (( SECONDS < deadline )); do
        if grep -aqF "$expect" "$out"; then
            found=1
            break
        fi
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|PAGING FAIL)' "$out"; then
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
        bad "variant $variant: missing '$expect' in $out"
        tail -n 10 "$out" >&2 || true
        continue
    fi
    if (( ! alive )); then
        bad "variant $variant: QEMU exited instead of halt loop"
        continue
    fi
    if grep -aqE 'KATANA: (PANIC|BOOT FAIL|PAGING FAIL)' "$out"; then
        bad "variant $variant: unexpected failure text"
        continue
    fi

    boot_count="$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')"
    expect_count="$(grep -aoF "$expect" "$out" | wc -l | tr -d ' ')"
    if [[ "$boot_count" != "1" ]]; then
        bad "variant $variant: BOOT OK count $boot_count != 1"
        continue
    fi
    if [[ "$expect_count" != "1" ]]; then
        bad "variant $variant: diagnostic count $expect_count != 1"
        continue
    fi

    if [[ "$variant" == "1" ]]; then
        if grep -aqF 'KATANA: EXC' "$out"; then
            bad "variant 1: unexpected exception text"
            continue
        fi
    else
        if grep -aqF 'KATANA: PAGING OK' "$out"; then
            bad "variant $variant: fatal variant unexpectedly resumed"
            continue
        fi
    fi

    ok "variant $variant: '$expect' once, halted ($out)"
done

if (( fail == 0 )); then
    echo "paging: all variants passed"
else
    echo "paging: FAILED"
fi
exit "$fail"
