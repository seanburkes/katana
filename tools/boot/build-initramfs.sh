#!/usr/bin/env bash
# Stage the read-only initramfs tree and pack it into build/initramfs.img.
set -euo pipefail
cd "$(dirname "$0")/../.."

stage="build/initramfs-root"
out="build/initramfs.img"
rm -rf "$stage"
mkdir -p "$stage/bin" "$stage/data/nested"

cp build/elf-fixtures/child.elf "$stage/bin/child"
cp build/elf-fixtures/fsprobe.elf "$stage/bin/fsprobe"
cp build/elf-fixtures/orphan.elf "$stage/bin/orphan"
cp build/elf-fixtures/init.elf "$stage/bin/init"
cp build/elf-fixtures/cwdprobe.elf "$stage/bin/cwdprobe"
cp build/elf-fixtures/fs2probe.elf "$stage/bin/fs2probe"
cp build/elf-fixtures/nameprobe.elf "$stage/bin/nameprobe"
cp build/elf-fixtures/linkprobe.elf "$stage/bin/linkprobe"
cp build/elf-fixtures/hardlinkprobe.elf "$stage/bin/hardlinkprobe"
cp build/elf-fixtures/permprobe.elf "$stage/bin/permprobe"
cp build/elf-fixtures/execprobe.elf "$stage/bin/execprobe"
cp build/elf-fixtures/forkprobe.elf "$stage/bin/forkprobe"
cp build/elf-fixtures/termprobe.elf "$stage/bin/termprobe"
cp build/elf-fixtures/fdprobe.elf "$stage/bin/fdprobe"
cp build/elf-fixtures/pipeprobe.elf "$stage/bin/pipeprobe"
cp build/elf-fixtures/ttyprobe.elf "$stage/bin/ttyprobe"
cp build/elf-fixtures/jobprobe.elf "$stage/bin/jobprobe"
cp build/elf-fixtures/fullprobe.elf "$stage/bin/fullprobe"
cp build/elf-fixtures/queryprobe.elf "$stage/bin/queryprobe"
cp build/elf-fixtures/utf8probe.elf "$stage/bin/utf8probe"
cp build/elf-fixtures/envprobe.elf "$stage/bin/envprobe"
printf 'KATANA initramfs\n' > "$stage/data/hello.txt"
: > "$stage/data/empty"
printf 'deep\n' > "$stage/data/nested/deep.txt"

python3 tools/boot/mkinitramfs.py "$stage" "$out"

size="$(stat -c %s "$out")"
if (( size > 524288 )); then
    echo "build-initramfs: archive exceeds 512 KiB ($size bytes)" >&2
    exit 1
fi
