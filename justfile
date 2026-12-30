# Katana OS build interface.
#
# See docs/phase0-contract.md for pinned tools and artifact hashes.

# Pinned toolchain and artifact contract (see docs/phase0-contract.md).
export nim_version       := "2.2.12"
export clang_version     := "23.1.7"
export lld_version       := "23.1.7"
export binutils_version  := "2.47"
export just_min_version    := "1.59.0"
export qemu_min_version    := "11.1.4"
export gdb_version       := "18.1"
export mtools_version    := "4.0.50"
export parted_version    := "3.8"
export limine_version    := "12.12.0"

export limine_efi          := "third_party/limine/BOOTX64.EFI"
export limine_efi_sha256   := "b44200c2eea9016fbe4df96b532a2f76dcd46401ea41c381cb9e9b965052b75c"
export ovmf_code           := "/usr/share/edk2/ovmf/OVMF_CODE.fd"
export ovmf_code_sha256    := "0f62d68d0f840bce54fdf006c450453cc35b38bcaf3abbcaf7f9ee1e8e70ba3e"
export ovmf_vars           := "/usr/share/edk2/ovmf/OVMF_VARS.fd"
export ovmf_vars_sha256    := "6ed987af3a3c155be71665f510eae3e007eda9b8b94afd59d45e91c4a11565cc"

default:
    @just --list

# Verify the pinned toolchain, firmware/artifact checksums, and Nim recipe.
doctor:
    #!/usr/bin/env bash
    set -uo pipefail

    fail=0
    ok()   { printf '  ok    %s\n' "$*"; }
    bad()  { printf '  FAIL  %s\n' "$*"; fail=1; }
    hdr()  { printf '\n%s\n' "$*"; }

    want() { # label expected command...
        local label="$1" exp="$2"; shift 2
        local out
        out="$("$@" 2>&1)" || { bad "$label not runnable"; return; }
        if grep -qF -- "$exp" <<<"$out"; then
            ok "$label $exp"
        else
            bad "$label expected $exp, got: $(head -n1 <<<"$out")"
        fi
    }

    want_ge() { # label minimum command...
        local label="$1" min="$2"; shift 2
        local out got
        out="$("$@" 2>&1)" || { bad "$label not runnable"; return; }
        got="$(grep -oE '[0-9]+(\.[0-9]+)+' <<<"$out" | head -n1)"
        if [[ -n "$got" ]] && printf '%s\n%s\n' "$min" "$got" | sort -V -C; then
            ok "$label $got (>= $min)"
        else
            bad "$label expected >= $min, got: $(head -n1 <<<"$out")"
        fi
    }

    check_hash() { # path expected label
        local path="$1" exp="$2" label="$3"
        if [[ ! -f "$path" ]]; then
            bad "$label missing: $path"; return
        fi
        local got
        got="$(sha256sum "$path" | cut -d' ' -f1)"
        if [[ "$got" == "$exp" ]]; then
            ok "$label sha256"
        else
            bad "$label sha256 mismatch: $got"
        fi
    }

    hdr "Toolchain"
    want "Nim"      "$nim_version"      nim --version
    want_ge "Clang"    "$clang_version"    clang --version
    want_ge "LLD"      "$lld_version"      ld.lld --version
    want_ge "binutils" "$binutils_version" readelf --version
    want_ge "just"   "$just_min_version" just --version
    want_ge "QEMU"   "$qemu_min_version" qemu-system-x86_64 --version
    want_ge "GDB"      "$gdb_version"      gdb --version
    want_ge "mtools"   "$mtools_version"   mformat --version
    want_ge "parted"   "$parted_version"   parted --version
    if command -v limine >/dev/null 2>&1; then
        want "Limine" "$limine_version" limine version
    elif grep -aqF "Limine $limine_version" "$limine_efi"; then
        ok "Limine $limine_version (vendored BOOTX64.EFI)"
    else
        bad "Limine $limine_version not found"
    fi

    hdr "Pinned artifacts"
    check_hash "$limine_efi" "$limine_efi_sha256" "Limine BOOTX64.EFI"
    check_hash "$ovmf_code"  "$ovmf_code_sha256"  "OVMF_CODE.fd"
    check_hash "$ovmf_vars"  "$ovmf_vars_sha256"  "OVMF_VARS.fd"
    [[ -f "third_party/limine/limine.h" ]] \
        && ok "vendored limine.h present" \
        || printf '  note  vendored limine.h absent\n'

    hdr "Freestanding Nim recipe"
    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT

    nim_bin="$(command -v nim)"
    if command -v mise >/dev/null 2>&1; then
        resolved="$(mise which nim 2>/dev/null || true)"
        [[ -n "$resolved" ]] && nim_bin="$resolved"
    fi
    nimlib="$(cd "$(dirname "$nim_bin")/../lib" && pwd 2>/dev/null || true)"
    if [[ -n "$nimlib" && -f "$nimlib/nimbase.h" ]]; then
        ok "Nim lib: $nimlib"
    else
        bad "Nim lib/nimbase.h not found (looked under $nimlib)"
    fi

    cp tools/doctor/panicoverride.nim tools/doctor/probe.nim "$work/"

    if nim c --os:standalone --cpu:amd64 --mm:none --noMain:on --compileOnly:on \
        -d:nimNoLibc --threads:off --panics:on --cc:clang \
        --nimcache:"$work/nimcache" "$work/probe.nim" >"$work/nim.log" 2>&1; then
        ok "Nim generates freestanding C"
    else
        bad "Nim freestanding C generation"; sed 's/^/        /' "$work/nim.log"
    fi

    if grep -rqE 'NIM_THREADVAR|__thread|_Thread_local' "$work/nimcache"/*.nim.c 2>/dev/null; then
        bad "TLS references in generated C"
    else
        ok "no TLS in generated C"
    fi

    for f in "$work"/nimcache/*.nim.c; do
        [[ -e "$f" ]] || continue
        if clang --target=x86_64-unknown-none -ffreestanding -fno-pic -fno-pie \
            -mno-red-zone -mcmodel=kernel -mgeneral-regs-only -fno-stack-protector \
            -fno-builtin -fno-asynchronous-unwind-tables -ffunction-sections \
            -fdata-sections -O2 -I"$nimlib" -I"$work" -c "$f" -o "$f.o" \
            >"$f.log" 2>&1; then
            ok "clang compiles $(basename "$f")"
        else
            bad "clang failed on $(basename "$f")"; sed 's/^/        /' "$f.log"
        fi
    done

    for o in "$work"/nimcache/*.o; do
        [[ -e "$o" ]] || continue
        undef="$(nm -u "$o")"
        if [[ -n "$undef" ]]; then
            bad "undefined symbols in $(basename "$o"): $undef"
        else
            ok "no undefined symbols in $(basename "$o")"
        fi
    done

    if nm "$work"/nimcache/@mprobe.nim.c.o 2>/dev/null | grep -q ' T kmain$'; then
        ok "kmain exported as a global symbol"
    else
        bad "kmain not exported as a global symbol"
    fi

    hdr "Summary"
    if [[ "$fail" -eq 0 ]]; then
        printf '  all checks passed\n'
    else
        printf '  one or more checks failed\n'
        exit 1
    fi

# Build ELF fixtures and initramfs, generate freestanding Nim C, compile with
# Clang, link kernel.elf, and build the boot image.
build:
    #!/usr/bin/env bash
    set -euo pipefail

    nim_bin="$(command -v nim)"
    if command -v mise >/dev/null 2>&1; then
        resolved="$(mise which nim 2>/dev/null || true)"
        [[ -n "$resolved" ]] && nim_bin="$resolved"
    fi
    nimlib="$(cd "$(dirname "$nim_bin")/../lib" && pwd)"
    [[ -f "$nimlib/nimbase.h" ]] || { echo "build: nimbase.h not found under $nimlib" >&2; exit 1; }

    rm -rf build/nimcache build/*.o build/kernel.elf build/kernel.map build/katana.img
    mkdir -p build
    tools/boot/build-elf-fixtures.sh

    nim_defs=()
    if [[ -n "${KATANA_NIM_DEFINES:-}" ]]; then
        read -r -a nim_defs <<<"$KATANA_NIM_DEFINES"
    fi

    "$nim_bin" c --os:standalone --cpu:amd64 --mm:none --noMain:on --compileOnly:on \
        -d:nimNoLibc --threads:off --panics:on --cc:clang \
        --nimcache:build/nimcache "${nim_defs[@]}" src/kernel.nim

    cflags=(--target=x86_64-unknown-none -ffreestanding -fno-pic -fno-pie
        -mno-red-zone -mcmodel=kernel -mgeneral-regs-only -fno-stack-protector
        -fno-builtin -fno-asynchronous-unwind-tables -ffunction-sections
        -fdata-sections -O2 -g -I"$nimlib")

    for src in build/nimcache/*.nim.c; do
        clang "${cflags[@]}" -c "$src" -o "${src%.c}.o"
    done

    asm_sources=(src/boot/start.S)
    for src in src/boot/*.S; do
        [[ "$src" == "src/boot/start.S" ]] && continue
        asm_sources+=("$src")
    done
    asm_objs=()
    for src in "${asm_sources[@]}"; do
        obj="build/$(basename "${src%.S}").o"
        clang --target=x86_64-unknown-none -ffreestanding -fno-pic -fno-pie \
            -mno-red-zone -mcmodel=kernel -fno-asynchronous-unwind-tables -g \
            -c "$src" -o "$obj"
        asm_objs+=("$obj")
    done

    ld.lld -nostdlib -static -z max-page-size=0x1000 -z noexecstack --gc-sections \
        -T linker.ld --Map=build/kernel.map "${asm_objs[@]}" \
        build/nimcache/*.o -o build/kernel.elf

    tools/boot/mkimage.sh

# Boot build/katana.img under QEMU/OVMF with COM1 on stdio.
run: build
    @tools/boot/run-qemu.sh

# Validate build/kernel.elf (header, segments, requests, symbols, map).
check-elf:
    @tools/check/check-elf.sh

# Boot build/katana.img under QEMU and require KATANA: BOOT OK exactly once.
test-boot: build
    @tools/boot/smoke.sh

# Build and boot the deliberate-exception test variants, asserting each line.
test-exceptions:
    @tools/boot/test-exceptions.sh

# Build and boot the physical-ownership self-test, asserting KATANA: MEM OK once.
test-memory:
    @tools/boot/test-memory.sh

# Build and boot paging self-test and expected-#PF variants, asserting each line.
test-paging:
    @tools/boot/test-paging.sh

# Build and boot ACPI/APIC interrupt self-test, asserting KATANA: INTR OK once.
test-interrupts:
    @tools/boot/test-interrupts.sh

# Build and boot timer calibration/time self-test, asserting KATANA: TIME OK once.
test-time:
    @tools/boot/test-time.sh

# Build and boot interrupt-safety/telemetry self-test, asserting IRQSAFE OK once.
test-irqsafety:
    @tools/boot/test-irqsafety.sh

# Build and boot concurrency/IPC self-test, asserting TASK OK once.
test-tasks:
    @tools/boot/test-tasks.sh

# Build and boot scheduler policy self-test for both boot-time policies.
test-sched:
    @tools/boot/test-sched.sh

# Build and boot framebuffer, PCIe ECAM, and virtio-blk hardware self-tests.
test-hw:
    @tools/boot/test-hw.sh

# Build and boot IRQ ownership, deferred-work, and MSI-X virtio-blk self-tests.
test-irq:
    @tools/boot/test-irq.sh

# Build and boot the DMA lease authority model/allocator self-test.
test-leases:
    @tools/boot/test-leases.sh

# Build and boot the notification policy, counters, and live virtio-blk mode tests.
test-notify:
    @tools/boot/test-notify.sh

# Build and boot the multi-entry virtqueue, flush, and timeout recovery self-tests.
test-queue:
    @tools/boot/test-queue.sh

# Build and boot PAT/VA allocator/console self-tests, asserting CONSOLE OK once.
test-console:
    @tools/boot/test-console.sh

# Build and boot ring-3 syscall/fault/preemption self-tests and canary variant.
test-user:
    @tools/boot/test-user.sh

# Build and boot per-task FPU/SIMD state self-test (FXSAVE isolation/fork/exec).
test-fpu:
    @tools/boot/test-fpu.sh

# Build and boot XSAVE/AVX per-task state self-test under QEMU max CPU.
test-xsave:
    @tools/boot/test-xsave.sh

# Build and boot fast SYSCALL/SYSRET path self-test.
test-fastsyscall:
    @tools/boot/test-fastsyscall.sh

# Build and boot fault-safe user-copy self-test and kernel-#PF negative variant.
test-uaccess:
    @tools/boot/test-uaccess.sh

# Build and boot ELF64 loader and process lifecycle self-test.
test-elf:
    @tools/boot/test-elf.sh

# Build and boot read-only initramfs and filesystem syscall self-test.
test-fs:
    @tools/boot/test-fs.sh

# Build and boot console shell and init self-test, driving COM1 interactively.
test-shell:
    @tools/boot/test-shell.sh

# Build and boot KATFS2 writable filesystem self-test (two boots, same disk).
test-fs2:
    @tools/boot/test-fs2.sh

# Build and boot KATFS2 journal/crash-recovery self-test (four boots, same disk).
test-journal:
    @tools/boot/test-journal.sh

# Build and boot KATFS2 block-cache model + VFS self-test.
test-cache:
    @tools/boot/test-cache.sh

# Build and boot rename/rmdir namespace self-test (two boots, same disk).
test-namespace:
    @tools/boot/test-namespace.sh

# Build and boot symbolic-link/path-resolution self-test (two boots, same disk).
test-symlink:
    @tools/boot/test-symlink.sh

# Build and boot hard-link/link-count self-test (two boots, same disk).
test-hardlink:
    @tools/boot/test-hardlink.sh

# Build and boot permissions/ownership/timestamp self-test (two boots, same disk).
test-perm:
    @tools/boot/test-perm.sh

# Build and boot environment strings and argv[0] synthesis self-test.
test-env:
    @tools/boot/test-env.sh

# Build and boot exec/writable-ELF self-test (two boots, same disk).
test-exec:
    @tools/boot/test-exec.sh

# Build and boot fork/COW process-creation self-test.
test-fork:
    @tools/boot/test-fork.sh

# Build and boot keyboard/terminal self-tests with QEMU monitor key injection.
test-terminal:
    @tools/boot/test-terminal.sh

# Build and boot terminal-descriptor, dup/dup2, and shell-redirection tests.
test-fd:
    @tools/boot/test-fd.sh

# Build and boot pipe, fcntl, O_CLOEXEC, and shell pipeline/input-redirection tests.
test-pipe:
    @tools/boot/test-pipe.sh

# Build and boot line-discipline, termios, and terminal-signal tests.
test-tty:
    @tools/boot/test-tty.sh

# Build and boot sessions and job-control tests (background jobs, fg/bg, Ctrl-Z).
test-jobs:
    @tools/boot/test-jobs.sh

# Build and boot full-screen terminal operations with /bin/fullprobe + screendump.
test-fullscreen:
    @tools/boot/test-fullscreen.sh

# Build and boot terminal query-reply/input-mode tests with /bin/queryprobe.
test-query:
    @tools/boot/test-query.sh

# Build and boot UTF-8 decoding and wide-character rendering tests with /bin/utf8probe.
test-utf8:
    @tools/boot/test-utf8.sh

# Run every tools/boot/test-*.sh self-test suite.
test-all:
    #!/usr/bin/env bash
    set -euo pipefail
    for test_script in tools/boot/test-*.sh; do
        printf '\n== %s ==\n' "$test_script"
        "$test_script"
    done

# Run the fast checks before a commit: build, ELF contract, boot smoke.
check:
    #!/usr/bin/env bash
    set -euo pipefail
    now_ms() { date +%s%3N; }
    t0="$(now_ms)"
    just build
    t1="$(now_ms)"
    tools/check/check-elf.sh
    t2="$(now_ms)"
    tools/boot/smoke.sh
    t3="$(now_ms)"
    printf 'check: build %d ms, elf %d ms, boot %d ms, total %d ms\n' \
        "$((t1 - t0))" "$((t2 - t1))" "$((t3 - t2))" "$((t3 - t0))"

# Install the tracked pre-commit hook into this checkout's .git/hooks.
install-hooks:
    @install -m 0755 tools/hooks/pre-commit .git/hooks/pre-commit
    @echo "installed .git/hooks/pre-commit"

# Boot under QEMU/OVMF paused with a GDB stub on 127.0.0.1:1234.
debug: build
    @tools/boot/run-qemu.sh -S -gdb tcp:127.0.0.1:1234
