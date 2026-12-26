# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Now — finish the inner loop (brakes before accelerators)

- [x] Add a local pre-commit hook (or one `just check` target wired into a hook) that
      runs the fast checks before a commit.

## Next milestone — physical memory & paging

Two ordered checkpoints: finish and verify **physical ownership** before installing
**kernel-owned page tables**. The early-exception `#PF` path is the debugging tool;
normal boot must stay unchanged after each checkpoint.

**Learning goal.** Own physical memory before owning virtual translation.

- **A. Physical ownership.** Learn how Limine reports the memory map, HHDM offset,
  and executable physical/virtual addresses; validate those responses against the
  linked kernel image; and track 4 KiB physical frame ownership so usable RAM is
  distinguishable from firmware, bootloader, kernel, and allocator metadata.
- **B. Virtual mapping.** Learn x86-64 four-level paging (PML4/PDPT/PD/PT), create
  kernel-owned page tables with explicit permissions, replace Limine's address
  space via `CR3` without losing the running kernel or direct map, invalidate stale
  TLB entries, and map MMIO with an uncacheable device policy.

**Deliverables — A. Physical ownership**

- Request and validate the Limine memory map, HHDM offset, and executable address
  responses at base revision 6. Missing, malformed, overflowing, overlapping, or
  inconsistent responses fail closed through the existing `BOOT FAIL` path.
- Place the new requests in the existing `.limine_requests` section and extend
  `just check-elf` to assert their order, IDs, revisions, and placement.
- Derive the page-aligned physical footprint of the kernel image and reserve it,
  along with bootloader/request structures still in use and allocator metadata.
  Do not reclaim bootloader-reclaimable or ACPI memory yet.
- Build a 4 KiB frame allocator initialized from usable memory-map ranges: allocate
  zeroed, page-aligned frames; free with validity and double-free checks; fail
  explicitly on exhaustion or invalid frees. Physical RAM is accessed only through
  the HHDM after checking that the range is mapped; never assume arbitrary physical
  or MMIO ranges are HHDM-mapped.

**Deliverables — B. Virtual mapping**

- Build a four-level page-table manager with 4 KiB leaves and explicit permission
  flags (present, writable, user/supervisor, no-execute, cache policy). Enable
  `EFER.NXE` and `CR0.WP` before relying on NX/read-only enforcement; reject invalid
  flag combinations and malformed addresses.
- Build and install a kernel-owned address space: map the kernel ELF segments with
  their actual permissions (text RX, rodata R, data/bss and HHDM RW+NX, no
  unexpected execute or user bits), preserve the active stack and serial state
  across the `CR3` switch, and stop depending on Limine-owned page tables.
- Provide map/unmap/remap operations with verified leaf and intermediate-entry
  permissions and TLB invalidation (`invlpg` for individual changes, `CR3` reload on
  address-space switch).
- Provide an MMIO mapping path with an uncacheable/device cache policy, NX,
  supervisor-only access, alignment checks, and validation that the requested
  physical range is not usable RAM.

**Reproducible commands**

- `just build` — unchanged build entry point.
- `just check-elf` — updated request/ELF checks still pass.
- `just check` — normal boot still emits exactly one `KATANA: BOOT OK\n` and halts.
- `just test-memory` — boot and assert the checkpoint A physical-ownership self-test
  and invalid-map checks from COM1 output.
- `just test-paging` — boot and assert the checkpoint B page-table self-test plus
  compile-selected expected-`#PF` variants.
- `just test-exceptions` — existing exception vectors still pass.
- `just debug` — GDB inspection of `CR0`, `CR3`, `EFER`, and the page-table walk.

**Observable acceptance criterion**

- **A.** Normal boot validates all physical-memory responses after
  `exceptionsInit()` and before `KATANA: BOOT OK`; a missing or bad response prints
  one `KATANA: BOOT FAIL: ...` and halts with no success line. `just test-memory`
  prints exactly one `KATANA: MEM OK\n` and halts after proving allocated frames are
  aligned, zeroed, distinct, outside reserved/kernel regions, and that exhaustion,
  release, double-free, and synthetic overlapping/overflowing memory maps are
  handled deterministically.
- **B.** Normal boot installs kernel-owned page tables before `KATANA: BOOT OK`;
  GDB shows `CR3` holding a kernel-allocated PML4 address, `CR0.WP = 1`, and
  `EFER.NXE = 1`. GDB walks PML4/PDPT/PD/PT entries and confirms kernel segment
  permissions, HHDM mappings, non-executable data, and supervisor-only access.
  `just test-paging` prints exactly one `KATANA: PAGING OK\n` and halts after
  mapping/unmapping fresh frames at an unused canonical address, verifying read,
  write, and execute permissions, rejecting invalid mappings, observing a remapped
  frame after TLB invalidation, rejecting stale access after unmap, and confirming
  uncacheable MMIO PTE policy and rejection of usable-RAM MMIO requests.
- **B fault variants.** Compile-selected negative variants each halt on one
  `KATANA: EXC 14 <error-code> cr2=<address>` line with no completion line: reading
  an unmapped address (`P=0`), writing a mapped read-only page (`P=1, W=1`, expected
  error code `0x3`), and executing a mapped NX page (`P=1, I/D=1`, expected error
  code `0x11`).

**Verification checks**

- `just check-elf` checks the updated request bytes and still rejects undefined
  symbols, forbidden sections, relocations, writable+executable segments, and
  FP/SIMD operands.
- `just check`, `just test-memory`, `just test-paging`, and `just test-exceptions`
  pass with exact serial line-count assertions and no `PANIC`/`BOOT FAIL`.
- `readelf -lW build/kernel.elf` segment permissions are cross-checked against the
  installed page-table entries; GDB inspects `CR0`, `CR3`, page-table entries, and
  the post-switch code/stack path.
- TLB invalidation is checked behaviorally: remap the same virtual page from frame
  A to frame B, execute `invlpg`, and read B rather than stale A; unmap and
  `invlpg`, then access faults with `CR2` equal to the unmapped virtual address.

**Out of scope**

- User mode/ring 3, user-accessible mappings, per-process address spaces, `SYSCALL`,
  demand paging, resolving `#PF` by allocating, swapping, copy-on-write, and
  `mmap`/`brk`-style interfaces.
- 2 MiB/1 GiB huge pages, PCID/`INVPCID`, TLB shootdown, SMP, and global-page
  optimizations.
- Reclaiming bootloader-reclaimable, ACPI, or firmware memory; freeing page-table
  hierarchies; buddy/coalescing allocators; kernel heap; frame capabilities or
  revocation tokens.
- Full PAT/MTRR cache-policy management beyond a single uncacheable device mapping;
  device discovery, framebuffer, PCIe ECAM, VirtIO, ACPI, APIC, timers, and
  interrupts (still disabled).
- Replacing the early-exception behavior beyond reporting expected `#PF` results;
  kernel stack allocation/guard pages beyond whichever stack the kernel runs on.

## Later
