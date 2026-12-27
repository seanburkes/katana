#!/usr/bin/env bash
# Build and boot the VA/PAT/console self-tests: deterministic model, live
# write-combining framebuffer console, and serial fallback.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_CONSOLE_TIMEOUT:-90}"
cleanup_build() {
    just build >/dev/null 2>&1 || true
}
trap cleanup_build EXIT

fail=0
ok()  { printf '  ok    %s\n' "$*"; }
bad() { printf '  FAIL  %s\n' "$*"; fail=1; }

cases=(
    "0|model|CONSOLE: model ok"
    "1|framebuffer-console|CONSOLE: fb ok"
    "2|serial-fallback|CONSOLE: serial fallback ok!"
)

for entry in "${cases[@]}"; do
    IFS='|' read -r variant label expected <<<"$entry"
    out="build/serial-console-$variant.bin"

    if ! KATANA_NIM_DEFINES="-d:KatanaConsoleTest=$variant" \
        just build >/dev/null 2>&1; then
        bad "$label: build failed"
        continue
    fi

    : > "$out"
    tools/boot/run-qemu.sh </dev/null >"$out" 2>&1 &
    qemu_pid=$!
    deadline=$(( SECONDS + timeout_s ))
    found=0

    while (( SECONDS < deadline )); do
        if grep -aqF 'KATANA: CONSOLE OK' "$out"; then
            found=1
            break
        fi
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|CONSOLE FAIL|PAGING FAIL)' "$out"; then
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
        bad "$label: missing 'KATANA: CONSOLE OK' in $out"
        tail -n 20 "$out" >&2 || true
        continue
    fi
    if (( ! alive )); then
        bad "$label: QEMU exited instead of halt loop"
        continue
    fi
    if grep -aqE 'KATANA: (PANIC|BOOT FAIL|CONSOLE FAIL|PAGING FAIL)' "$out"; then
        bad "$label: unexpected failure text"
        tail -n 20 "$out" >&2 || true
        continue
    fi

    boot_count="$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')"
    ok_count="$(grep -aoF 'KATANA: CONSOLE OK' "$out" | wc -l | tr -d ' ')"
    diag_count="$(grep -aoF "$expected" "$out" | wc -l | tr -d ' ')"
    katana_count="$(grep -aoF 'KATANA:' "$out" | wc -l | tr -d ' ')"
    if [[ "$boot_count" != "1" ]]; then
        bad "$label: BOOT OK count $boot_count != 1"
        continue
    fi
    if [[ "$ok_count" != "1" ]]; then
        bad "$label: CONSOLE OK count $ok_count != 1"
        continue
    fi
    if [[ "$diag_count" != "1" ]]; then
        bad "$label: expected diagnostic '$expected' count $diag_count != 1"
        continue
    fi
    if [[ "$katana_count" != "2" ]]; then
        bad "$label: KATANA diagnostic count $katana_count != 2"
        continue
    fi
    if [[ "$variant" == "1" ]]; then
        if ! grep -aqE 'CONSOLE: pat=0x[0-9a-f]{16} wc=0x[0-9a-f]{4} va=0x[0-9a-f]{16}' "$out"; then
            bad "$label: missing PAT/WC/VA diagnostic"
            tail -n 20 "$out" >&2 || true
            continue
        fi
        if ! grep -aqE 'CONSOLE: cols=[0-9]+ rows=[0-9]+' "$out"; then
            bad "$label: missing console geometry diagnostic"
            continue
        fi
    fi

    ok "$label: '$expected' and KATANA: CONSOLE OK once ($out)"
done

if (( fail == 0 )); then
    echo "console: all variants passed"
else
    echo "console: FAILED"
fi
exit "$fail"
