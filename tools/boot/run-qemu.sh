#!/usr/bin/env bash
# Boot build/katana.img under QEMU with the 2 MiB OVMF pair and COM1 on stdio.
# Extra arguments (e.g. -S -gdb tcp:127.0.0.1:1234) are passed to QEMU.
set -euo pipefail
cd "$(dirname "$0")/../.."

ovmf_code="${ovmf_code:-/usr/share/edk2/ovmf/OVMF_CODE.fd}"
ovmf_vars="${ovmf_vars:-/usr/share/edk2/ovmf/OVMF_VARS.fd}"
vars_copy="build/OVMF_VARS.fd"

[[ -f build/katana.img ]] || { echo "run-qemu: missing build/katana.img (run just build)" >&2; exit 1; }
[[ -f build/data.img ]] || { echo "run-qemu: missing build/data.img (run just build)" >&2; exit 1; }
cp "$ovmf_vars" "$vars_copy"

monitor_args=(-monitor none)
if [[ -n "${KATANA_QEMU_MONITOR:-}" ]]; then
    monitor_args=(-monitor "$KATANA_QEMU_MONITOR")
fi

exec qemu-system-x86_64 \
    -machine q35 \
    -cpu qemu64 \
    -smp 1 \
    -m 256M \
    -display none \
    -drive if=pflash,format=raw,unit=0,readonly=on,file="$ovmf_code" \
    -drive if=pflash,format=raw,unit=1,file="$vars_copy" \
    -drive if=virtio,format=raw,file=build/katana.img \
    -drive if=virtio,format=raw,file=build/data.img \
    -serial stdio \
    "${monitor_args[@]}" \
    -no-reboot \
    -no-shutdown \
    "$@"
