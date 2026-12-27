#!/usr/bin/env bash
# Build and boot the notification policy/counter model self-test and the live
# poll/interrupt/hybrid virtio-blk mode tests over a disposable 1 MiB raw disk.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_NOTIFY_TIMEOUT:-120}"
data_img="build/notify-data.img"
cleanup_build() {
    just build >/dev/null 2>&1 || true
}
trap cleanup_build EXIT

fail=0
ok()  { printf '  ok    %s\n' "$*"; }
bad() { printf '  FAIL  %s\n' "$*"; fail=1; }

make_test_disk() {
    python3 - "$data_img" <<'PY'
import sys
path = sys.argv[1]
data = bytearray(1024 * 1024)
data[0:512] = bytes([0xA5]) * 512
data[7*512:8*512] = bytes([0x5A]) * 512
with open(path, "wb") as f:
    f.write(data)
PY
}

check_test_disk_written() {
    python3 - "$data_img" <<'PY'
import sys
path = sys.argv[1]
with open(path, "rb") as f:
    data = f.read()
sector = data[512:1024]
magic = b"KATANA-NOTIFY-11"
if sector[:len(magic)] != magic:
    print("missing signature: %r" % sector[:len(magic)], file=sys.stderr)
    sys.exit(1)
for i in range(len(magic), 512):
    if sector[i] != ((i * 11 + 3) & 0xFF):
        print("signature pattern mismatch at %d" % i, file=sys.stderr)
        sys.exit(1)
if data[0:512] != bytes([0xA5]) * 512:
    print("sector 0 was modified", file=sys.stderr)
    sys.exit(1)
if data[7*512:8*512] != bytes([0x5A]) * 512:
    print("sector 7 was modified", file=sys.stderr)
    sys.exit(1)
PY
}

check_mode_lines() {
    local out="$1"
    local pattern
    for pattern in \
        'NOTIFY: mode=poll path=poll' \
        'NOTIFY: mode=interrupt path=interrupt' \
        'NOTIFY: mode=hybrid-poll path=poll' \
        'NOTIFY: mode=hybrid-fallback path=interrupt'; do
        if ! grep -aqF "$pattern" "$out"; then
            printf 'missing diagnostic: %s\n' "$pattern" >&2
            return 1
        fi
    done
    if ! grep -aqE 'NOTIFY: mode=poll path=poll .*spins=[0-9]+ intr=0 fallback=0 ' "$out"; then
        printf 'poll mode did not report spins and zero interrupts\n' >&2
        return 1
    fi
    if ! grep -aqE 'NOTIFY: mode=interrupt path=interrupt .*intr=[1-9][0-9]* fallback=0 ' "$out"; then
        printf 'interrupt mode did not report nonzero interrupts\n' >&2
        return 1
    fi
    if ! grep -aqE 'NOTIFY: mode=hybrid-poll path=poll .*intr=0 fallback=0 ' "$out"; then
        printf 'hybrid-poll did not report the poll path\n' >&2
        return 1
    fi
    if ! grep -aqE 'NOTIFY: mode=hybrid-fallback path=interrupt .*fallback=[1-9][0-9]* ' "$out"; then
        printf 'hybrid-fallback did not report its fallback count\n' >&2
        return 1
    fi
}

cases=(
    "0|model|"
    "1|virtio-modes|disk"
)

for entry in "${cases[@]}"; do
    IFS='|' read -r variant label extra <<<"$entry"
    out="build/serial-notify-$variant.bin"
    extra_args=()
    if [[ "$extra" == "disk" ]]; then
        make_test_disk
        extra_args=(-drive "if=virtio,format=raw,file=$data_img")
    fi

    if ! KATANA_NIM_DEFINES="-d:KatanaNotifyTest=$variant" \
        just build >/dev/null 2>&1; then
        bad "$label: build failed"
        continue
    fi

    : > "$out"
    tools/boot/run-qemu.sh "${extra_args[@]}" </dev/null >"$out" 2>&1 &
    qemu_pid=$!
    deadline=$(( SECONDS + timeout_s ))
    found=0

    while (( SECONDS < deadline )); do
        if grep -aqF 'KATANA: NOTIFY OK' "$out"; then
            found=1
            break
        fi
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|TASK FAIL|SCHED FAIL|HW FAIL|IRQ FAIL|NOTIFY FAIL|EXC)' "$out"; then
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
        bad "$label: missing 'KATANA: NOTIFY OK' in $out"
        tail -n 30 "$out" >&2 || true
        continue
    fi
    if (( ! alive )); then
        bad "$label: QEMU exited instead of halt loop"
        continue
    fi
    if grep -aqE 'KATANA: (PANIC|BOOT FAIL|TASK FAIL|SCHED FAIL|HW FAIL|IRQ FAIL|NOTIFY FAIL|EXC)' "$out"; then
        bad "$label: unexpected failure text"
        tail -n 30 "$out" >&2 || true
        continue
    fi

    boot_count="$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')"
    ok_count="$(grep -aoF 'KATANA: NOTIFY OK' "$out" | wc -l | tr -d ' ')"
    if [[ "$boot_count" != "1" ]]; then
        bad "$label: BOOT OK count $boot_count != 1"
        continue
    fi
    if [[ "$ok_count" != "1" ]]; then
        bad "$label: OK marker count $ok_count != 1"
        continue
    fi
    if grep -aqE 'KATANA: (EXC|IRQ [0-9])' "$out"; then
        bad "$label: unexpected exception or unhandled IRQ diagnostic"
        tail -n 30 "$out" >&2 || true
        continue
    fi
    katana_count="$(grep -aoF 'KATANA:' "$out" | wc -l | tr -d ' ')"
    if [[ "$katana_count" != "2" ]]; then
        bad "$label: KATANA diagnostic count $katana_count != 2"
        tail -n 30 "$out" >&2 || true
        continue
    fi
    if ! grep -aqF 'NOTIFY: model ok' "$out"; then
        bad "$label: model ok diagnostic missing"
        tail -n 30 "$out" >&2 || true
        continue
    fi

    if [[ "$extra" == "disk" ]]; then
        if ! check_mode_lines "$out"; then
            bad "$label: notification mode diagnostics failed"
            tail -n 40 "$out" >&2 || true
            continue
        fi
        if ! check_test_disk_written; then
            bad "$label: host-side disk verification failed"
            continue
        fi
    fi

    ok "$label: KATANA: NOTIFY OK (once) from $out"
done

if (( fail == 0 )); then
    echo "notify: all variants passed"
else
    echo "notify: FAILED"
fi
exit "$fail"
