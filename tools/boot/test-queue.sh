#!/usr/bin/env bash
# Build and boot the multi-entry virtqueue model self-test and the live
# multi-inflight/multi-sector/flush/timeout-recovery tests over a disposable
# 1 MiB raw disk.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_QUEUE_TIMEOUT:-180}"
data_img="build/queue-data.img"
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

# 8-sector multi-sector write starting at sector 16.
multi = data[16*512:24*512]
for i in range(len(multi)):
    want = (i * 13 + 3 * 29 + 7) & 0xFF
    if multi[i] != want:
        print("multi-sector pattern mismatch at byte %d" % i, file=sys.stderr)
        sys.exit(1)

def check_magic(sector, magic, label):
    got = data[sector*512:(sector+1)*512]
    if got[:len(magic)] != magic:
        print("%s missing signature: %r" % (label, got[:len(magic)]),
              file=sys.stderr)
        sys.exit(1)
    for i in range(len(magic), 512):
        if got[i] != ((i * 19 + 9) & 0xFF):
            print("%s pattern mismatch at %d" % (label, i), file=sys.stderr)
            sys.exit(1)

check_magic(40, b"KATANA-FLUSH-12", "flushed sector")
check_magic(41, b"KATANA-NOFLUSH-12", "unflushed sector")

if data[0:512] != bytes([0xA5]) * 512:
    print("sector 0 was modified", file=sys.stderr)
    sys.exit(1)
if data[7*512:8*512] != bytes([0x5A]) * 512:
    print("sector 7 was modified", file=sys.stderr)
    sys.exit(1)
PY
}

cases=(
    "0|model|"
    "1|live|disk"
)

for entry in "${cases[@]}"; do
    IFS='|' read -r variant label extra <<<"$entry"
    out="build/serial-queue-$variant.bin"
    extra_args=()
    if [[ "$extra" == "disk" ]]; then
        make_test_disk
        extra_args=(-drive "if=virtio,format=raw,file=$data_img")
    fi

    if ! KATANA_NIM_DEFINES="-d:KatanaQueueTest=$variant" \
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
        if grep -aqF 'KATANA: QUEUE OK' "$out"; then
            found=1
            break
        fi
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|TASK FAIL|SCHED FAIL|HW FAIL|IRQ FAIL|NOTIFY FAIL|QUEUE FAIL|EXC)' "$out"; then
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
        bad "$label: missing 'KATANA: QUEUE OK' in $out"
        tail -n 30 "$out" >&2 || true
        continue
    fi
    if (( ! alive )); then
        bad "$label: QEMU exited instead of halt loop"
        continue
    fi
    if grep -aqE 'KATANA: (PANIC|BOOT FAIL|TASK FAIL|SCHED FAIL|HW FAIL|IRQ FAIL|NOTIFY FAIL|QUEUE FAIL|EXC)' "$out"; then
        bad "$label: unexpected failure text"
        tail -n 30 "$out" >&2 || true
        continue
    fi

    boot_count="$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')"
    ok_count="$(grep -aoF 'KATANA: QUEUE OK' "$out" | wc -l | tr -d ' ')"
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
    if ! grep -aqF 'QUEUE: model ok' "$out"; then
        bad "$label: model ok diagnostic missing"
        tail -n 30 "$out" >&2 || true
        continue
    fi

    if [[ "$extra" == "disk" ]]; then
        if ! grep -aqF 'QUEUE: live qsize=16 maxInflight=4 timeout=1 recover=1' "$out"; then
            bad "$label: live queue diagnostic missing"
            tail -n 40 "$out" >&2 || true
            continue
        fi
        if ! check_test_disk_written; then
            bad "$label: host-side disk verification failed"
            continue
        fi
    fi

    ok "$label: KATANA: QUEUE OK (once) from $out"
done

if (( fail == 0 )); then
    echo "queue: all variants passed"
else
    echo "queue: FAILED"
fi
exit "$fail"
