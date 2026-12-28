#!/usr/bin/env bash
# Boot build/katana.img under QEMU and require exactly one "KATANA: BOOT OK"
# line on COM1. Normal boot then launches /bin/init, which prints a shell prompt
# and waits for input; poll serial output with a bounded timeout and leave QEMU
# alive instead of waiting for it to exit.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_BOOT_TIMEOUT:-120}"
out="${KATANA_SMOKE_OUT:-build/serial-smoke.bin}"

if [[ ! -f build/katana.img ]]; then
    echo "smoke: missing build/katana.img (run just build)" >&2
    exit 1
fi

mkdir -p "$(dirname "$out")"
: > "$out"
boot_start_ms="$(date +%s%3N)"
tools/boot/run-qemu.sh </dev/null >"$out" 2>&1 &
qemu_pid=$!

cleanup() {
    kill "$qemu_pid" 2>/dev/null || true
    wait "$qemu_pid" 2>/dev/null || true
}
trap cleanup EXIT

deadline=$(( SECONDS + timeout_s ))
result="timeout"

while (( SECONDS < deadline )); do
    if grep -aqE 'KATANA: (BOOT FAIL|PANIC)' "$out"; then
        result="failure message"
        break
    fi
    if grep -aqF 'KATANA: BOOT OK' "$out"; then
        result=ok
        break
    fi
    if ! kill -0 "$qemu_pid" 2>/dev/null; then
        result="qemu exited early"
        break
    fi
    sleep 0.2
done

cleanup
trap - EXIT
elapsed_ms="$(( $(date +%s%3N) - boot_start_ms ))"

case "$result" in
    ok)
        count="$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')"
        if [[ "$count" == "1" ]] && ! grep -aqE 'KATANA: (BOOT FAIL|PANIC)' "$out"; then
            echo "smoke: KATANA: BOOT OK (once) from $out in ${elapsed_ms} ms"
            exit 0
        fi
        echo "smoke: FAIL: BOOT OK appeared $count times or failure text present (${elapsed_ms} ms)" >&2
        ;;
    timeout)
        echo "smoke: FAIL: no result within ${timeout_s}s (${elapsed_ms} ms)" >&2
        ;;
    *)
        echo "smoke: FAIL: $result (${elapsed_ms} ms)" >&2
        ;;
esac

if [[ -s "$out" ]]; then
    echo "--- last 20 lines of $out ---" >&2
    tail -n 20 "$out" >&2 || true
fi
exit 1
