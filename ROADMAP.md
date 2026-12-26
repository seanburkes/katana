# Katana OS: Architectural Direction

## Vision

Katana is a 64-bit operating system kernel written in freestanding **Nim**, booting via the **Limine** protocol on **x86_64**. The compilation pipeline is **Nim → generated C → Clang → object files → LLD → kernel ELF**.

Rather than solely recreating classic 1970s–1990s monolithic Unix patterns, Katana synthesizes the theoretical rigor of **OSTEP**, the hands-on bare-metal construction of modern tutorial kernels, and architectural ideas from operating systems research.

Completed milestones and their observed evidence live in `docs/tutorial/`. The verified toolchain and compiler contract live in `docs/phase0-contract.md`.

## Theoretical Frameworks: OSTEP vs. RustOS vs. Katana

| Dimension | OSTEP Model | Classic Tutorial (RustOS) | Katana Direction |
| :--- | :--- | :--- | :--- |
| **Primary Focus** | Conceptual foundations (Virtualization, Concurrency, Persistence). | Practical bare-metal construction on x86_64. | Synthesis: OSTEP concepts implemented with modern research patterns. |
| **Kernel Model** | Traditional monolithic Unix / xv6 (centralized `proc` table, traps). | Monolithic micro-core with safe Rust wrappers. | **Modular, Capability-Inspired & Message-Passing**. |
| **Boot Mechanism** | Abstracted / assumes existing bootloader or simulator. | Custom BIOS MBR bootloader crate, legacy 0xb8000 VGA text. | **Limine Protocol**: UEFI/BIOS agnostic, 64-bit Long Mode, native HHDM. |
| **Memory Management** | Paging theory, multi-level page tables, TLBs, replacement policies. | Recursive or offset-based page-table access, depending on tutorial. | **HHDM (Higher-Half Direct Map)** + explicit physical frame ownership. |
| **State & Modularity** | Centralized kernel structures (`task_struct`, global locks). | Centralized structs wrapped in `Spinlock<T>`. | **Theseus-inspired Cell/State Isolation**: Minimize state spill between subsystems. |
| **Concurrency & IPC** | Posix threads, locks, condition variables, semaphores. | Cooperative yielding / basic thread scheduling with spinlocks. | **Barrelfish Multikernel & Async Rings**: Lock-free shared-memory ring buffers (`io_uring` style). |
| **Implementation Language** | C. | Rust (`no_std`, borrow checker). | **Nim (`--os:standalone`, `--mm:none`, distinct types) → C → Clang/LLD**. |

## Core Architectural Pillars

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

## Candidate Next Milestones (Fog of War)

These are directions, not approved plans. Each becomes a milestone only when its learning goal, acceptance criterion, and verification checks are agreed and written down; expect later items to change as earlier work reveals the real constraints.

* **Early exceptions** — learn hardware exception frames before manipulating page tables. Install a kernel-owned GDT, TSS with a dedicated Double Fault IST stack, and IDT. Define assembly-to-Nim handler conventions, register preservation, stack alignment, error-code normalization, and `iretq` behavior. Keep external interrupts disabled.
* **Physical memory & paging** — learn physical ownership separately from virtual mapping. Request and validate the memory map, HHDM offset, and executable addresses; build a frame allocator and four-level page-table manager with verified permissions, TLB invalidation, and MMIO cache policy.
* **Hardware interrupts & time** — learn asynchronous interrupt delivery. Discover ACPI, validate and parse MADT, configure the local APIC, and calibrate a timer against a documented clock source. Enable interrupts only after handlers and controller state are ready.
* **Concurrency & IPC** — learn context ownership first with cooperative tasks, then timer preemption. Define saved state, stack lifetime, and FP/SIMD policy before context switching. Implement bounded message-passing queues with explicit memory ordering, then consider SMP only with a separate correctness argument.
* **Hardware subsystems & VirtIO** — learn device discovery and DMA ownership one device at a time: framebuffer, PCIe ECAM, then virtio-blk on a disposable disk image. Poll completions first, then add interrupts.

## Userspace Goals (Later)

Destination markers, not yet specified milestones. They assume user mode, system calls, a process model, and a filesystem direction; each gets its own brief and acceptance criterion when the preceding work makes it concrete.

* **Minimal shell** — a console shell that can launch programs, report errors, and keep a current working directory.
* **`cd <dir>`** — shell builtin that changes the shell's working directory (no child process); exercises path resolution and per-process working-directory state.
* **`ls [path]`** — list directory entries with a predictable, script-friendly format; exercises directory iteration and read access.
* **`mkdir <dir>`** — create a directory; exercises namespace mutation and permission checks.
* **`cp <src> <dst>`** — copy file contents and metadata expectations; exercises open/read/write/close and multi-step error handling.
* **`rm <path>`** — remove a file; exercises unlink semantics, open-file lifetime, and refusal/behavior on directories.

## Implementation References

Use these primary references, pinning moving branches to specific revisions when a milestone depends on them:

* [Limine protocol and machine-state contract](https://github.com/Limine-Bootloader/limine-protocol/blob/trunk/PROTOCOL.md)
* [Limine C template: compiler flags, linker layout, and image construction](https://github.com/Limine-Bootloader/limine-c-template) — the authoritative reference for sections, `KEEP` rules, link flags, and image assembly; its `get-deps` pins the matching `limine-protocol` and `cc-runtime` commits.
* [osdev0/cc-runtime](https://github.com/osdev0/cc-runtime): reference freestanding implementations of compiler-generated memory helpers.
* [Nim compiler guide](https://nim-lang.org/docs/nimc.html) and [generated-declaration pragmas](https://nim-lang.org/docs/manual.html#implementation-specific-pragmas-codegendecl-pragma)

For each completed milestone, record the actual tool versions, commands, observed evidence, and architecture decisions in `docs/tutorial/`. Later research goals such as user-mode isolation, capability enforcement, persistence, and a multikernel design need their own acceptance criteria before becoming implementation commitments.
