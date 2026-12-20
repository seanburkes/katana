# Katana OS: Architectural Blueprint & Roadmap

## 1. Vision & Architectural Philosophy

Katana is a 64-bit operating system kernel written in freestanding **Nim**, booting via the **Limine** protocol on **x86_64**. The compilation pipeline is **Nim → generated C → Clang → object files → LLD → kernel ELF**.

Rather than solely recreating classic 1970s–1990s monolithic Unix patterns, Katana synthesizes the theoretical rigor of **OSTEP**, the hands-on bare-metal construction of modern tutorial kernels, and architectural breakthroughs from **cutting-edge academic OS research**.

---

## 2. Initial Milestone: Limine Boot

### Acceptance Criterion

The first milestone is intentionally narrow: Limine must boot the kernel under QEMU.

Success means:

1. `just build` produces a valid x86_64 kernel ELF and a bootable UEFI image.
2. `just run` launches QEMU with OVMF and connects COM1 to the terminal.
3. The kernel emits exactly `KATANA: BOOT OK` followed by a newline over serial after validating the boot contract.
4. The kernel enters a nonreturning halt loop with maskable interrupts disabled.
5. ELF metadata is checked with `readelf`/`objdump`: architecture, entry symbol, sections, loadable segments, permissions, and absence of accidental dynamic linking or libc dependencies.
6. GDB and disassembly establish whether Limine can enter the Nim procedure directly or whether an assembly shim is required. Record the evidence and decision.

UEFI is the first boot path. Verify local availability of OVMF, Limine’s `BOOTX64.EFI`, and FAT image tooling during Phase 0. BIOS support is deferred until this path works.

### Phase 0: Project Contract

Before implementation, document the milestone workflow, tool/version assumptions, architecture decisions, and rejected alternatives. Each milestone must include its learning goal, reproducible commands, observable acceptance criterion, and verification checks. Destructive host or disk operations are out of scope; use disposable image files.

Record Nim 2.2.12 from `mise.toml`, Clang/LLD, binutils, just, QEMU, GDB, OVMF, and image-tool versions. On the reference host these are Clang/LLD 22.1.8, binutils 2.47, just 1.58.0, QEMU 11.1.1, GDB 17.2, mtools 4.0.49, parted 3.7, and Limine 12.7.0. Pin a compatible Limine release and protocol-header commit, the requested base revision, and downloaded artifact checksums; record exact paths, versions, and SHA-256 values in `docs/phase0-contract.md`. Only the 4 MiB OVMF pair (`OVMF_CODE.4m.fd` / `OVMF_VARS.4m.fd`) is present locally, and `sgdisk` is absent, so plan the image and emulator commands around `parted` + mtools and those firmware files. Request base revision 6 (current; 0 through 5 are deprecated). Do not mix structures or configuration syntax from unrelated releases.

The commands below are the intended interface, not existing targets. Implement each target with its milestone and record its exact underlying commands. Keep generated C, object files, the linker map, ELF, firmware-variable copy, and disk image under `build/`. Phase 0 acceptance is a documented tool inventory and contract; its reproducible command will be `just doctor`.

### Phase 1 Implementation Sequence

1. Establish the source layout and build variables.
2. Establish the freestanding compiler contract, including `panicoverride.nim`; inspect generated C and object code and record the exact Nim/Clang flags.
3. Add the linker script, entry symbol, and statically initialized volatile Limine request bytes; inspect the ELF before booting.
4. Construct the smallest bootable entry experiment and stop at its first instruction in GDB.
5. Verify stack alignment, calling convention, and Nim initialization; decide whether an assembly shim is required.
6. Add COM1 initialization, boot-contract validation, success/failure messages, and the halt loop.
7. Construct the UEFI FAT boot image.
8. Add `just build`, `just run`, and `just debug` targets.
9. Pass `just check-elf`, boot under QEMU, and verify success and the halted instruction path.

### Phase 1 Boot Contract

**Compiler and runtime:** Use `--cpu:amd64`, `--os:standalone`, `--mm:none`, `--noMain:on`, `-d:nimNoLibc`, `--threads:off`, and `--panics:on`, with `--cc:clang`, as starting settings, not proof of freestanding behavior. `--threads:off` matters: the standalone default emits a thread-local `localRaiseHook` requiring TLS; `--panics:on` removes exception machinery. `--os:standalone` also requires a project-provided `panicoverride.nim` defining `proc panic(msg: string)` and `proc rawoutput(msg: string)`; wire both to the serial console instead of a hosted runtime. Do **not** pass `-nostdinc`: generated C includes `nimbase.h`, which needs the compiler's freestanding `<stdint.h>`, `<stddef.h>`, `<limits.h>`, and `<stdbool.h>`. Suppress host `main` with `--noMain:on`; prefer generated-C-only compilation (`--compileOnly:on`) followed by explicit freestanding Clang compilation and LLD linking, so kernel flags stay under project control. (`--noLinking:on` still invokes the C compiler with default flags, so it does not.) Use an explicit x86_64 freestanding Clang target (`--target=x86_64-unknown-none`). Compile every kernel object with the kernel code model, no red zone, no PIE/PIC, no stack protector, `-ffunction-sections -fdata-sections`, `-fno-asynchronous-unwind-tables`, and no FP/SIMD (`-mgeneral-regs-only`). Exclude host CRT objects and libraries. Disable LTO initially to simplify inspection.

Inspect generated C for module initialization, TLS, exception/panic machinery, allocation, and compiler-generated memory helpers. Decide which initialization must run before ordinary Nim code: `--noMain` still emits `NimMain`/`PreMain`/`NimMainModule`, so choose whether the entry calls `NimMain` (required once module-level initializers exist) or links without it. Verify generated C and objects contain no `__thread`/TLS references, no libc calls, and no unresolved symbols. Boot requests must already exist in the ELF; initialization must never overwrite bootloader responses. Begin with static storage and allocation-free serial output. Any required helper must have an explicit freestanding implementation; disabling memory management alone is insufficient. Record the policy for checks and panic paths instead of silently depending on a hosted runtime.

**Entry:** Default to a minimal assembly `_start` shim as the ELF entry: it normalizes `rsp`/ABI state, calls `NimMain` when module initialization is required, calls `kmain`, and falls into a nonreturning halt on return. Direct entry to a `{.exportc, cdecl.}` `kmain` is viable (the upstream Limine C template uses `ENTRY(kmain)`, and the protocol ABI is System V without FP/SIMD), but the shim guarantees the never-returning halt and gives the Nim runtime a defined initialization point. Whichever path is chosen, inspect the first instruction and prologue, entry `rsp` alignment, stack capacity, interrupt/direction flags, and compiler instruction requirements against the pinned handoff specification, and record the evidence. Entry must never return. Do not call UEFI Boot Services from the kernel after Limine's handoff.

**Requests:** Do not assume a `{.section.}` pragma exists; Nim exposes section placement through `{.codegenDecl.}` (with `exportc`) or a small interoperability layer. Assert field sizes, offsets, pointer widths, and alignment against the pinned protocol header. Use the upstream section names `.limine_requests_start`, `.limine_requests`, and `.limine_requests_end`, each retained with `KEEP` and given its own loadable segment. Emit the base revision 6 tag and request start/end markers as initialized, eight-byte-aligned bytes; request delimiters are mandatory, not hints, for base revision ≥ 2. Requests must be **statically initialized**: any initializer deferred to `NimMainModule` leaves zeros in the loaded image and makes the request invisible to Limine. Mark request variables `volatile` so neither compiler stage elides them, and re-read bootloader-written response fields without inappropriate constant folding. Distinguish the protocol base revision from individual feature revisions, and after boot verify `LIMINE_BASE_REVISION_SUPPORTED` (`[2] == 0`). Validate required responses before dereferencing them. Defer HHDM requests to Phase 2 unless explicitly tested in Phase 1.

**ELF:** Start with a static, non-PIE `ET_EXEC` at virtual base `0xffffffff80000000`, with an explicit `ENTRY` symbol. Define page-aligned loadable segments with RX code, R constants, and RW data/BSS/requests, and keep the request segment writable since the bootloader stores response pointers there; avoid writable executable segments. Mirror the upstream link flags `-nostdlib -static -z max-page-size=0x1000 -z noexecstack --gc-sections`. Verify request marker ordering and section-to-segment membership. Verify `.bss` coverage through segment memory size and zero-initialized state at entry. Review orphan sections rather than discarding them blindly, and discard `.eh_frame*`/`.note*` deliberately. Keep debug information and a linker map. Virtual link addresses do not prescribe physical load addresses.

**Serial and halt:** Configure COM1 (`0x3F8`) for 115200 baud, 8N1, polling output with UART interrupts disabled. Verify volatile port-I/O semantics and transmitter readiness polling; define a bounded failure path for an unavailable UART. Initialize serial before validating boot responses so failures can emit `KATANA: BOOT FAIL: <reason>`. Success follows validation, not merely entry. Use a repeated halt path with maskable interrupts disabled, and verify it in GDB; a single `hlt` is insufficient.

**Image and emulator:** Build a disposable GPT disk image with a FAT32 EFI System Partition using file-based tools without host disk writes. Since `sgdisk` is absent, create the GPT with `parted -s` and populate the ESP through an mtools offset (`mformat -i image@@offset`, `mmd`, `mcopy`) at a documented partition offset. The distro `limine` host tool is for BIOS installation and is not needed on the UEFI path; only copy `EFI/BOOT/BOOTX64.EFI`, a pinned-release-compatible `limine.conf`, and the kernel. Use QEMU `q35`, one CPU, 256 MiB RAM, and a documented baseline x86_64 CPU model. Record the full launch command. Use the 4 MiB OVMF pair (`/usr/share/edk2-ovmf/x64/OVMF_CODE.4m.fd` read-only and a disposable copy of `OVMF_VARS.4m.fd`), with Secure Boot disabled initially. Route COM1 with `-serial stdio -monitor none`, and add `-no-reboot -no-shutdown` so faults are not hidden. `just debug` adds `-S -gdb tcp:127.0.0.1:1234`; load `build/kernel.elf` symbols and break at the actual ELF entry.

**Verification:** `just build` produces `build/kernel.elf` and `build/katana.img`; `just check-elf` runs and checks the following inspections:

```sh
readelf -hW build/kernel.elf
readelf -lW build/kernel.elf
readelf -SW build/kernel.elf
readelf -xW .limine_requests build/kernel.elf
readelf -dW build/kernel.elf
readelf -rW build/kernel.elf
nm -u build/kernel.elf
objdump -drwC build/kernel.elf
```

Require ELF64/x86-64, the expected entry within an executable loadable segment, correct addresses/permissions, loaded request bytes, no `PT_INTERP` or dynamic dependencies, no unresolved required symbols, no TLS/`__thread` symbols, and no relocations needing a runtime loader. Inspect link inputs and the map for accidental static libc dependencies. Inspect request-section bytes separately: the base revision tag must have `[2] == 0` after boot support is established, request `id`/`revision` fields must be non-zero in the file, and the start/end markers must bound them in order. `just doctor` additionally compiles the pinned Nim recipe and asserts the generated objects contain no TLS or libc references. `just run` must emit the success line; `just debug` must establish the entry and halt evidence. A halted VM remaining alive is expected, so a future automated smoke check must use serial output and a bounded timeout rather than waiting for QEMU to exit.

## 3. Theoretical Frameworks: OSTEP vs. RustOS vs. Katana

| Dimension | OSTEP Model | Classic Tutorial (RustOS) | Katana Architecture |
| :--- | :--- | :--- | :--- |
| **Primary Focus** | Conceptual foundations (Virtualization, Concurrency, Persistence). | Practical bare-metal construction on x86_64. | Synthesis: OSTEP concepts implemented with modern research patterns. |
| **Kernel Model** | Traditional monolithic Unix / xv6 (centralized `proc` table, traps). | Monolithic micro-core with safe Rust wrappers. | **Modular, Capability-Inspired & Message-Passing**. |
| **Boot Mechanism** | Abstracted / assumes existing bootloader or simulator. | Custom BIOS MBR bootloader crate, legacy 0xb8000 VGA text. | **Limine Protocol**: UEFI/BIOS agnostic, 64-bit Long Mode, native HHDM. |
| **Memory Management** | Paging theory, multi-level page tables, TLBs, replacement policies. | Recursive or offset-based page-table access, depending on tutorial. | **HHDM (Higher-Half Direct Map)** + explicit physical frame ownership. |
| **State & Modularity** | Centralized kernel structures (`task_struct`, global locks). | Centralized structs wrapped in `Spinlock<T>`. | **Theseus-inspired Cell/State Isolation**: Minimize state spill between subsystems. |
| **Concurrency & IPC** | Posix threads, locks, condition variables, semaphores. | Cooperative yielding / basic thread scheduling with spinlocks. | **Barrelfish Multikernel & Async Rings**: Lock-free shared-memory ring buffers (`io_uring` style). |
| **Implementation Language** | C. | Rust (`no_std`, borrow checker). | **Nim (`--os:standalone`, `--mm:none`, distinct types) → C → Clang/LLD**. |

---

## 4. Core Architectural Pillars

### A. Boot & Addressing: Limine + Higher-Half Direct Map (HHDM)
* **Clean 64-bit Long Mode Handshake:** Limine enters Long Mode and configures early page tables before transferring control to the verified ELF entry.
* **Higher-Half Kernel Base:** Kernel executable mapped into the negative 2 GiB range (`-mcmodel=kernel`, `0xffffffff80000000`).
* **HHDM Physical Addressing:** Discover the offset from the response; coverage depends on the pinned base revision and memory-map type. `HHDM_OFFSET + P` is valid only for mapped physical ranges. Do not assume arbitrary MMIO is mapped. Response pointers generally already contain the offset; follow each field's protocol definition. The kernel image mapping is distinct from the HHDM mapping.

### B. State Management: The *Theseus* Model (OSDI 2020)
* Avoid a monolithic god-struct for tasks or global OS state.
* Components manage their own isolated state; references between components are explicit and mediated.
* Leverage Nim's strong typing:
  * `type PhysAddr = distinct uint64`
  * `type VirtAddr = distinct uint64`
  * `type FrameIndex = distinct uint64`
  * Physical and virtual addresses cannot be accidentally mixed or assigned without explicit casting.

### C. Capability-Inspired Memory: The *seL4* Model
* The kernel minimizes opaque, unchecked dynamic allocation in ring 0.
* Physical memory is tracked as discrete frame capabilities. Subsystems and tasks must explicitly own and pass physical memory tokens to allocate page tables or execution buffers.
* Treat this as a research direction: distinct address types do not enforce unique ownership, prevent token copying, or implement revocation. Define authority, transfer, aliasing, and enforcement before claiming capability isolation.

### D. Multicore & IPC: *Barrelfish* & Asynchronous Ring Buffers
* Minimize global cache-line-bouncing spinlocks across CPU cores.
* Treat cores and subsystems as message-passing nodes communicating via lock-free ring buffers (modeled after Linux's `io_uring` submission/completion queues).
* Message queues alone do not establish a multikernel. Defer that commitment until state ownership, cross-core coordination, and measured tradeoffs justify it. Theseus, seL4, and Barrelfish are inspirations, not guarantees inherited by using similar terminology.

---

## 5. Phase-by-Phase Roadmap

```mermaid
flowchart TD
    M1["Phase 1: Freestanding Skeleton<br/>• Linker script (higher-half)<br/>• Limine protocol headers<br/>• UART 16550 serial console<br/>• Justfile + Clang + LLD + QEMU"]
    --> M1B["Phase 1b: Early Exceptions<br/>• GDT, TSS, and IDT<br/>• Serial fault diagnostics"]
    --> M2["Phase 2: Physical Memory & Paging<br/>• Limine memmap parsing<br/>• Frame allocator<br/>• HHDM address conversion<br/>• 4-level page table manager"]
    --> M3["Phase 3: Hardware Interrupts<br/>• ACPI discovery<br/>• APIC routing and timer"]
    --> M4["Phase 4: Concurrency & IPC<br/>• Lock-free ring buffers (io_uring pattern)<br/>• Cooperative / preemptive tasks<br/>• Message-passing channels"]
    --> M5["Phase 5: Subsystems & I/O<br/>• GOP linear framebuffer console<br/>• PCIe ECAM enumeration<br/>• VirtIO drivers (serial/block/net)"]
```

### Phase 1: The Freestanding Skeleton (First Target)

Learn the bootloader/compiler/ELF boundary. Implement `linker.ld`, protocol bindings, serial output, and kernel entry according to the Phase 1 Boot Contract above. Acceptance commands: `just build`, `just check-elf`, `just run`, and `just debug`. Passing this milestone does not require an allocator, framebuffer, interrupts, or SMP.

### Phase 1b: Early Exceptions

Learn hardware exception frames before manipulating page tables. Install a kernel-owned GDT, TSS with a dedicated Double Fault IST stack, and IDT. Define assembly-to-Nim handler conventions, register preservation, stack alignment, error-code normalization, and `iretq` behavior. Keep external interrupts disabled.

Planned command: `just test-exceptions`. Deliberately trigger an invalid-opcode exception and a page fault in separate boots. Acceptance: serial reports vector, saved instruction address, error code where applicable, and `CR2` for page faults, then halts. Inspect frames in GDB. Exercise the Double Fault path separately once stack mappings permit a controlled test.

### Phase 2: Memory Virtualization & Physical Frames
* Learn physical ownership separately from virtual mapping. Request and validate the memory map, HHDM offset, and executable addresses when needed. Request four-level paging explicitly and verify `CR4.LA57` before interpreting tables.
* Initially allocate only complete usable frames. Reserve allocator metadata and all kernel allocations; treat unknown memory types as unavailable. Define alignment, exhaustion, and double-free behavior. Start with a bitmap; evaluate buddy allocation when a concrete need arises.
* Preserve boot responses or copy needed data before reclamation. Do not reclaim bootloader memory until its active stack, page tables, and descriptor tables have been replaced and no references remain. Preserve ACPI data until consumed or copied; never treat ACPI NVS as ordinary free memory.
* Build the four-level manager using verified HHDM ranges. Preserve executing code, stack, descriptor tables, and required boot data during `CR3` replacement. Define page permissions, huge-page handling, TLB invalidation, and MMIO cache policy. Add a guarded kernel stack when mappings are owned.

Planned commands: `just test-frames` and `just test-paging`. Acceptance: unique aligned allocations within usable ranges, correct exhaustion/reuse, and successful execution after a `CR3` switch. Map/write/read/unmap a scratch page, then observe the expected page fault. Inspect page-table entries and control registers in GDB; repeat with documented small and larger RAM configurations.

### Phase 3: Hardware Interrupts & Time

Learn asynchronous interrupt delivery. Discover ACPI through the boot protocol, validate table lengths/checksums, and parse MADT. Map APIC registers with appropriate cache attributes, select supported APIC mode, keep legacy PIC IRQs masked, and define vector allocation, spurious interrupt handling, EOI, and I/O APIC routing where needed. Calibrate the LAPIC timer against a documented available clock source. Enable interrupts only after handlers and controller state are ready.

Planned command: `just test-timer`. Acceptance: repeated ticks at an approximately verified interval while foreground code progresses, with no interrupt storm. Inspect saved frames and acknowledgments in GDB. Scheduling remains a separate step.

### Phase 4: Async Concurrency & IPC
* Learn context ownership first: cooperative tasks on one CPU, then timer preemption. Define saved registers, stack lifetime, interrupt state, and the FP/SIMD policy before context switching.
* Implement bounded SPSC queues with explicit atomic acquire/release ordering, wraparound, full/empty behavior, and payload ownership. Add MPSC only with a separate correctness argument and contention tests.
* Add an explicit SMP milestone using the pinned boot protocol's processor-startup mechanism: per-CPU stacks/state, GDT/TSS/IDT, local APIC setup, and startup synchronization. Define cross-core wakeups and TLB shootdowns before sharing mutable mappings.
* Keep execution contexts separate from authority/ownership metadata. Specify send/receive behavior, blocking, cancellation, and backpressure for asynchronous IPC.

Planned commands: `just test-tasks`, `just test-ipc`, and `just test-smp`. Acceptance: two tasks retain independent stack/register state through repeated cooperative and preemptive switches; queue tests show no loss, duplication, or reordering outside the documented contract, including wraparound/full conditions; a two-CPU boot reports distinct CPU identities and exchanges verified messages. Inspect switch frames in GDB and test queue algorithms on the host where practical.

### Phase 5: Hardware Subsystems & VirtIO
* Learn device discovery and DMA ownership one device at a time. Add a framebuffer request and handle pitch, pixel format, dimensions, and response lifetime; use the handed-off framebuffer without calling GOP firmware services.
* Discover PCIe ECAM through validated ACPI MCFG data. Define supported bus/segment ranges, BAR interpretation, and MMIO mappings/cache attributes. Document the selected QEMU PCI topology.
* Start with modern virtio-blk: device reset/status sequence, feature negotiation, queue setup, physical DMA addresses, memory ordering, descriptor ownership, completion, and timeout/error handling. Poll completions first, then add interrupts. Use only a disposable test disk; virtio-net and virtio-serial are later independent increments.

Planned commands: `just test-framebuffer`, `just test-pci`, and `just test-virtio-blk`. Acceptance: a known image renders correctly, expected emulated devices/BARs are enumerated, and a known block is read and verified from a disposable image. Add write/readback only on that image. Inspect descriptors and device state with GDB and QEMU diagnostics.

## 6. Implementation References

Use these primary references, resolving moving branches to pinned revisions during Phase 0:

* [Limine protocol and machine-state contract](https://github.com/Limine-Bootloader/limine-protocol/blob/trunk/PROTOCOL.md)
* [Limine C template: compiler flags, linker layout, and image construction](https://github.com/Limine-Bootloader/limine-c-template) — the authoritative reference for sections, `KEEP` rules, link flags, and image assembly; its `get-deps` pins the matching `limine-protocol` and `cc-runtime` commits.
* [osdev0/cc-runtime](https://github.com/osdev0/cc-runtime): reference freestanding implementations of compiler-generated memory helpers.
* [Nim compiler guide](https://nim-lang.org/docs/nimc.html) and [generated-declaration pragmas](https://nim-lang.org/docs/manual.html#implementation-specific-pragmas-codegendecl-pragma)

For each milestone, record the actual tool versions, commands, observed evidence, and architecture decisions here or in linked project documentation. Later research goals such as user-mode isolation, capability enforcement, persistence, and a multikernel design need their own acceptance criteria before becoming implementation commitments.
