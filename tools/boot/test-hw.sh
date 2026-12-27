#!/usr/bin/env bash
# Build and boot the hardware self-tests: Limine framebuffer, PCIe ECAM
# discovery, and poll-first virtio-blk over a disposable 1 MiB raw disk.
set -uo pipefail
cd "$(dirname "$0")/../.."

timeout_s="${KATANA_HW_TIMEOUT:-90}"
data_img="build/hw-data.img"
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
magic = b"KATANA-VIRTIO-01"
if sector[:16] != magic:
    print("missing signature: %r" % sector[:16], file=sys.stderr)
    sys.exit(1)
for i in range(16, 512):
    if sector[i] != ((i * 13 + 7) & 0xFF):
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

cases=(
    "0|framebuffer|KATANA: FB OK|"
    "1|pci|KATANA: PCI OK|"
    "2|virtio-blk|KATANA: VIRTIO OK|disk"
)

for entry in "${cases[@]}"; do
    IFS='|' read -r variant label marker extra <<<"$entry"
    out="build/serial-hw-$variant.bin"
    extra_args=()
    if [[ "$extra" == "disk" ]]; then
        make_test_disk
        extra_args=(-drive "if=virtio,format=raw,file=$data_img")
    fi

    if ! KATANA_NIM_DEFINES="-d:KatanaHwTest=$variant" \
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
        if grep -aqF "$marker" "$out"; then
            found=1
            break
        fi
        if grep -aqE 'KATANA: (PANIC|BOOT FAIL|TASK FAIL|SCHED FAIL|HW FAIL)' "$out"; then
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
        bad "$label: missing '$marker' in $out"
        tail -n 20 "$out" >&2 || true
        continue
    fi
    if (( ! alive )); then
        bad "$label: QEMU exited instead of halt loop"
        continue
    fi
    if grep -aqE 'KATANA: (PANIC|BOOT FAIL|TASK FAIL|SCHED FAIL|HW FAIL)' "$out"; then
        bad "$label: unexpected failure text"
        tail -n 20 "$out" >&2 || true
        continue
    fi

    boot_count="$(grep -aoF 'KATANA: BOOT OK' "$out" | wc -l | tr -d ' ')"
    ok_count="$(grep -aoF "$marker" "$out" | wc -l | tr -d ' ')"
    if [[ "$boot_count" != "1" ]]; then
        bad "$label: BOOT OK count $boot_count != 1"
        continue
    fi
    if [[ "$ok_count" != "1" ]]; then
        bad "$label: OK marker count $ok_count != 1"
        continue
    fi
    if grep -aqE 'KATANA: (EXC|IRQ )' "$out"; then
        bad "$label: unexpected exception or IRQ diagnostic"
        tail -n 20 "$out" >&2 || true
        continue
    fi
    katana_count="$(grep -aoF 'KATANA:' "$out" | wc -l | tr -d ' ')"
    if [[ "$katana_count" != "2" ]]; then
        bad "$label: KATANA diagnostic count $katana_count != 2"
        tail -n 20 "$out" >&2 || true
        continue
    fi

    if [[ "$extra" == "disk" ]]; then
        if ! check_test_disk_written; then
            bad "$label: host-side disk verification failed"
            continue
        fi
    fi

    ok "$label: $marker (once) from $out"
done

if (( fail == 0 )); then
    echo "hw: all devices passed"
else
    echo "hw: FAILED"
fi
exit "$fail"
