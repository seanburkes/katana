#!/usr/bin/env bash
# Build and boot the interrupt-delivery self-test and unhandled-vector
# variant, asserting serial line counts and that the kernel halts in place.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_INTR_TIMEOUT:-60}"
cleanup_build() {
    just build >/dev/null 2>&1 || true
}
trap cleanup_build EXIT

fail=0
ok()  { printf '  ok    %s\n' "$*"; }
bad() { printf '  FAIL  %s\n' "$*"; fail=1; }

# variant|expected line|completion line (empty for fatal variants)
cases=(
    "1|KATANA: INTR OK|KATANA: INTR OK"
    "2|KATANA: IRQ 48 UNHANDLED|"
)

for entry in "${cases[@]}"; do
    IFS='|' read -r variant expect completion <<<"$entry"
    out="build/serial-intr-$variant.bin"

    if ! KATANA_NIM_DEFINES="-d:KatanaIntrTest=$variant" just build >/dev/null 2>&1; then
        bad "variant $variant: build failed"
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
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|INTR FAIL)' "$out"; then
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
    if grep -aqE 'KATANA: (PANIC|BOOT FAIL|INTR FAIL)' "$out"; then
        bad "variant $variant: unexpected failure text"
        tail -n 10 "$out" >&2 || true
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

    katana_count="$(grep -aoF 'KATANA:' "$out" | wc -l | tr -d ' ')"
    if [[ "$katana_count" != "2" ]]; then
        bad "variant $variant: KATANA diagnostic count $katana_count != 2"
        continue
    fi

    if [[ -n "$completion" ]]; then
        comp_count="$(grep -aoF "$completion" "$out" | wc -l | tr -d ' ')"
        if [[ "$comp_count" != "1" ]]; then
            bad "variant $variant: completion count $comp_count != 1"
            continue
        fi
        if grep -aqF 'KATANA: IRQ' "$out"; then
            bad "variant $variant: unexpected IRQ diagnostic"
            continue
        fi
        if grep -aqF 'KATANA: EXC' "$out"; then
            bad "variant $variant: unexpected exception diagnostic"
            continue
        fi
    else
        if grep -aqF 'KATANA: INTR OK' "$out"; then
            bad "variant $variant: fatal variant unexpectedly resumed"
            continue
        fi
    fi

    ok "variant $variant: '$expect' once, halted ($out)"
done

if (( fail == 0 )); then
    echo "interrupts: all variants passed"
else
    echo "interrupts: FAILED"
fi
exit "$fail"
