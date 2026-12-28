#!/usr/bin/env bash
# Build a disposable GPT image with a FAT32 ESP containing Limine, limine.conf
# and build/kernel.elf. No host disk is touched.
set -euo pipefail
cd "$(dirname "$0")/../.."

limine_efi="${limine_efi:-third_party/limine/BOOTX64.EFI}"
img="build/katana.img"
size_mib=64

mkdir -p build
rm -f "$img"
truncate -s "${size_mib}M" "$img"

parted -s "$img" mklabel gpt
parted -s "$img" mkpart ESP fat32 1MiB 100%
parted -s "$img" set 1 esp on

esp_offset="$(parted -s "$img" unit B print | awk '$1 == 1 { gsub("B", "", $2); print $2 }')"
if [[ ! "$esp_offset" =~ ^[0-9]+$ ]]; then
    echo "mkimage: could not determine ESP offset" >&2
    exit 1
fi
echo "mkimage: $img ${size_mib} MiB, ESP offset ${esp_offset} bytes" >&2

mformat -i "$img@@$esp_offset" -F -c 1 -v KATANA ::
mmd -i "$img@@$esp_offset" ::/EFI ::/EFI/BOOT ::/boot
mcopy -i "$img@@$esp_offset" "$limine_efi" ::/EFI/BOOT/BOOTX64.EFI
mcopy -i "$img@@$esp_offset" build/kernel.elf ::/boot/kernel.elf
mcopy -i "$img@@$esp_offset" limine.conf ::/limine.conf

# Fresh KATFS2 writable data disk (16 MiB) attached as a second virtio drive.
python3 tools/boot/katfs2.py format build/data.img >&2
