#!/usr/bin/env bash
# Build the small static ELF64 fixtures used by the ELF and filesystem tests,
# then pack them together with text fixtures into the read-only initramfs.
set -euo pipefail
cd "$(dirname "$0")/../.."

out="build/elf-fixtures"
mkdir -p "$out"

cflags=(
    --target=x86_64-unknown-none -ffreestanding -fno-pic -fno-pie
    -mno-red-zone -mgeneral-regs-only -fno-stack-protector -fno-builtin
    -fno-asynchronous-unwind-tables -ffunction-sections -fdata-sections -O2
    -mcmodel=large
)

build_one() { # name source [opt]
    local name="$1" src="$2" opt="${3:--O2}"
    clang "${cflags[@]}" "$opt" -c "$src" -o "$out/$name.o"
    ld.lld -nostdlib -static -z max-page-size=0x1000 -z noexecstack \
        -T tools/fixtures/elf.ld "$out/$name.o" -o "$out/$name.elf"
}

build_one child   tools/fixtures/child.S
build_one parent  tools/fixtures/parent.S
build_one fault   tools/fixtures/fault.S
build_one fsprobe tools/fixtures/fsprobe.S
build_one orphan  tools/fixtures/orphan.S
build_one init    tools/fixtures/init.c
build_one cwdprobe tools/fixtures/cwdprobe.S
build_one fs2probe tools/fixtures/fs2probe.c
build_one nameprobe tools/fixtures/nameprobe.c
build_one linkprobe tools/fixtures/linkprobe.c
build_one hardlinkprobe tools/fixtures/hardlinkprobe.c
build_one permprobe tools/fixtures/permprobe.c -Oz
build_one execprobe tools/fixtures/execprobe.c
build_one forkprobe tools/fixtures/forkprobe.c
build_one termprobe tools/fixtures/termprobe.c
build_one fdprobe tools/fixtures/fdprobe.c -Oz
build_one pipeprobe tools/fixtures/pipeprobe.c -Oz
build_one ttyprobe  tools/fixtures/ttyprobe.c -Oz
build_one jobprobe  tools/fixtures/jobprobe.c -Oz
build_one fullprobe tools/fixtures/fullprobe.c -Oz
build_one queryprobe tools/fixtures/queryprobe.c -Oz
build_one utf8probe tools/fixtures/utf8probe.c -Oz
build_one envprobe tools/fixtures/envprobe.c -Oz

for name in child parent fault fsprobe orphan init cwdprobe fs2probe nameprobe linkprobe hardlinkprobe permprobe execprobe forkprobe termprobe fdprobe pipeprobe ttyprobe jobprobe fullprobe queryprobe utf8probe envprobe; do
    elf="$out/$name.elf"
    header="$(readelf -hW "$elf")"
    grep -qE 'Class:[[:space:]]+ELF64' <<<"$header"
    grep -qE 'Type:[[:space:]]+EXEC([[:space:]]|$)' <<<"$header"
    grep -qE 'Machine:[[:space:]]+Advanced Micro Devices X86-64' <<<"$header"
    if readelf -rW "$elf" | grep -qE 'Relocation section|R_X86_64_'; then
        echo "build-elf-fixtures: $elf has runtime relocations" >&2
        exit 1
    fi
    if readelf -lW "$elf" | awk '$1 == "LOAD" { flags=""; for (i=7;i<NF;i++) flags=flags $i; if (flags ~ /W/ && flags ~ /E/) bad=1 } END { exit !bad }'; then
        echo "build-elf-fixtures: $elf has a writable executable segment" >&2
        exit 1
    fi
    size="$(stat -c %s "$elf")"
    if (( size > 65536 )); then
        echo "build-elf-fixtures: $elf exceeds MaxElfImageBytes ($size bytes)" >&2
        exit 1
    fi
done

tools/boot/build-initramfs.sh
