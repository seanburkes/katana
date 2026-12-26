# 03 — Physical memory & paging

## The question

So far Katana has been living inside a world the bootloader built for it.
Limine chose the physical pages holding our kernel, put our ELF segments at
`0xffffffff80000000` under page tables we have never seen, and handed us a
stack and a higher-half direct map. We have an IDT now, so a bad page-table
mistake will at least produce a readable `#PF` instead of a silent reset. But
we still do not own any of the memory underneath us.

There are two separate questions hiding here, and they are best answered in
order:

1. **Which physical 4 KiB frames may we use?** Firmware, the bootloader, our
   kernel image, and the allocator's own data all occupy physical memory. If
   we hand out a frame that already holds a page table or a Limine response,
   the next write corrupts something unrelated.
2. **How do we translate virtual addresses to those frames?** x86-64 paging is
   four tables of 512 entries, each entry pointing at the next table or at a
   physical page. The CPU reads those tables on every miss in the TLB. Owning
   paging means building those tables ourselves, putting the right
   permission bits in them, and switching `CR3` without losing the code and
   stack we are currently using.

This milestone does physical ownership first, verifies it, then builds a
kernel-owned address space. Normal boot still prints one `KATANA: BOOT OK`
and halts; the self-tests are opt-in builds, just like the exception tests.

## Reading the Limine memory map

The first move in `src/boot/limine.nim` is to ask for three more responses.
The existing `.limine_requests` section now contains five objects in order:
the start marker, the base revision tag, the HHDM request, the memory-map
request, the executable-address request, and the end marker
(`src/boot/limine.nim:60-106`). Each request is a 48-byte block: four magic ID
words, a zero revision, and a response pointer slot that Limine fills in.
`just check-elf` now dumps the 216-byte section and checks every request ID
and the section size (`0xd8`), as well as the existing ELF rules.

The three responses carry different kinds of truth:

* **HHDM** gives an `offset`. The protocol says `offset + physical_address`
  is mapped in the kernel's direct map. The offset is chosen by the
  bootloader and is not fixed. Under base revision 6 the direct map covers
  usable RAM, bootloader-reclaimable memory, the executable/modules,
  framebuffer, reserved-mapped, ACPI reclaimable, and ACPI NVS regions. It
  does **not** cover plain `RESERVED` or `BAD_MEMORY` regions. So
  `HHDM_OFFSET + P` is not a license to read arbitrary physical addresses.
* **Memory map** gives `entry_count` and an array of pointers to entries of
  `{base, length, type}`. Base and length are physical addresses and sizes.
  The protocol guarantees entries are sorted by base. Usable and
  bootloader-reclaimable entries are page aligned and guaranteed not to
  overlap anything else. Non-usable entries (including executable and
  modules) have no such guarantee.
* **Executable address** gives `physical_base` and `virtual_base` for our
  loaded kernel image. This is distinct from the HHDM and from the memory-map
  entry that merely *illustrates* where the executable is. The authoritative
  answer is the executable-address response.

`memoryInit()` (`src/memory.nim:419-481`) validates all of this before
trusting it. It checks that all response pointers are non-null, that each
response and each memory-map entry lies within an HHDM-covered page range, and
that the map itself has no zero-length entries, no address overflow, no
unknown types, sorted bases, page-aligned usable/reclaimable entries, and no
usable or bootloader-reclaimable entry overlapping any other entry. It then
checks that `virtual_base` equals the linked symbol `__kernel_start`
(`0xffffffff80000000`), that the physical range is page aligned and does not
overflow, does not overlap usable RAM, and *is* covered by the HHDM. Any
failure returns a `MemoryError` and `kmain` prints
`KATANA: BOOT FAIL: <reason>` and halts before the success line.

On the observed QEMU q35 / OVMF boot with 256 MiB, GDB showed 35 memory-map
entries in `memmapEntries`. A few of the relevant ones were:

```text
entry  0: base=0x0000000000000000 length=0x87000     type=0 (usable)
entry  1: base=0x0000000000087000 length=0x1000      type=5 (bootloader reclaimable)
...
entry 12: base=0x0000000001780000 length=0x82b4000   type=0 (usable)
...
entry 18: base=0x000000000bbd3000 length=0x4d000     type=6 (executable/modules)
...
entry 25: base=0x000000000fdda000 length=0x80000     type=1 (reserved)
entry 31: base=0x0000000080000000 length=0x3e8000    type=7 (framebuffer)
entry 32: base=0x00000000e0000000 length=0x10000000  type=1 (reserved)
```

Note entry 18: the executable's physical base was `0xbbd3000` and the image
span, rounded up from `__kernel_end - __kernel_start`, was `0x4d000` bytes
(315392 bytes). The HHDM offset was `0xffff800000000000`. Those physical
addresses can vary between boots; the validation does not hardcode them.

## Tracking frame ownership

Physical memory is tracked at 4 KiB granularity. A frame is identified by its
physical base address; `src/address.nim` introduces distinct `PhysAddr`,
`VirtAddr`, and `FrameIndex` types so a physical address and a virtual
address cannot be passed to the same helper by accident.

The allocator in `src/memory.nim` uses two bitmaps of 1,048,576 bits each, one
bit per frame up to 4 GiB:

* `managedBitmap`: set only for frames that came from a `USABLE` entry and
  have not been reserved by us. A frame in firmware, bootloader, or kernel
  memory never gets a managed bit, so it can never be allocated or freed.
* `usedBitmap`: set for managed frames that have been handed out.

That split gives the free path a useful property: freeing a frame that was
never usable, or freeing the same frame twice, is rejected rather than
silently corrupting the map. Allocation scans from a moving cursor, finds a
managed-but-unused frame, zeroes it through the HHDM, and marks it used. The
zeroing is a requirement for page tables: a stale entry would be interpreted
by the CPU as a valid translation.

Initialization clears the bitmaps, marks every frame of every usable entry as
managed and free, then reserves frame zero (`0x0000`) and the kernel's
physical footprint. Frame zero is reserved so that `allocFrame()` can use
`0` as its failure sentinel. The kernel footprint is also covered by
entry 18 of the memory map, but reserving it explicitly makes the intent
clear. The static bitmaps themselves live in kernel `.bss`, inside the
kernel's reserved image range.

The 4 GiB tracking limit is deliberate for this milestone: a usable entry
that extends past it fails validation rather than being silently truncated.
The QEMU 256 MiB map is comfortably below that. Reclaiming bootloader or ACPI
memory, coalescing free runs into bigger blocks, and supporting more physical
memory are later problems.

## Building four-level page tables

x86-64 four-level paging splits a virtual address into four 9-bit table
indices and a 12-bit page offset:

```text
 63              48 47      39 38      30 29      21 20      12 11       0
+------------------+----------+----------+----------+----------+----------+
| sign extension   | PML4 idx | PDPT idx |   PD idx |   PT idx | offset   |
+------------------+----------+----------+----------+----------+----------+
       PML4 -> PDPT -> PD -> PT -> 4 KiB physical page
```

A PML4 entry points to a PDPT page, a PDPT entry to a PD page, a PD entry
to a PT page, and a PT entry to the physical frame. Each table is 512
`uint64` entries, so each table is one 4 KiB frame. The low bits of an entry
are flags, and the physical address is masked to bits 12..51. The bits we
care about are present (bit 0), writable (bit 1), user (bit 2), PWT (bit 3),
PCD (bit 4), accessed/dirty (bits 5/6), huge-page (bit 7), and no-execute
(bit 63).

In `src/paging.nim`, `pagingInit()` allocates a fresh zeroed PML4 frame from
the frame allocator, builds all mappings in it, then loads it into `CR3`.
The old Limine page tables are never modified or reused. Table pages are
allocated on demand by `nextTable()` (`src/paging.nim:161-180`) and every
table is reached through the HHDM: the CPU walks tables by physical address,
while our code writes them through `HHDM_OFFSET + table_phys`. No recursive
paging map is needed.

Before relying on permissions, `pagingInit()` verifies four-level mode and
sets two control bits:

* `CR4.PAE` must be set and `CR4.LA57` must be clear; this kernel implements
  4-level paging only.
* `EFER.NXE` (bit 11) is set so bit 63 of a PTE means no-execute instead of
  being ignored as reserved.
* `CR0.WP` (bit 16) is set so supervisor writes to read-only pages fault
  instead of silently succeeding.

Intermediate entries always get `Present | Writable` with `User` and `NX`
clear (`nextTable`). The leaf entry carries the actual permission and cache
policy, so a read-only leaf still blocks a supervisor write even though the
intermediate entries are writable. The leaf flags are built by
`leafFlags()` (`src/paging.nim:139-148`):

* writable and executable together are rejected (`pgInvalidFlags`), keeping
  W^X true for every mapping;
* user mappings are rejected for now (`pgUserUnsupported`) until there is a
  ring-3 privilege model;
* non-executable mappings set bit 63 (`NX`);
* the uncacheable policy sets `PCD=1, PWT=0`, selecting PAT entry 2 (`UC-`)
  under the PAT layout that Limine documents for x86-64.

`mapPage()` rejects a present leaf, `remapPage()` replaces the rest of an
existing leaf, and `unmapPage()` clears it. All three call `invlpg` on the
affected virtual address; `CR3` reload on the initial switch flushes the
whole TLB.

The kernel image is mapped section by section from the linker symbols added
in `linker.ld` (`__limine_requests_start/end`, `__text_start/end`,
`__rodata_start/end`, `__data_start/end`). Physical addresses are computed as
`physical_base + (virtual - virtual_base)`. The resulting permissions match
the ELF segments:

```text
.limine_requests   RW, NX
.text              RX, NX clear
.rodata            R,  NX
.data/.bss         RW, NX
```

`mapKernelImage()` (`src/paging.nim:365-406`) also checks that the section
symbols are ordered, page-rounded section ranges do not overlap, and all
sections fall inside the kernel span. `mapHhdm()` (`src/paging.nim:408-428`)
then maps every page of every HHDM-covered memory-map type (usable, ACPI,
bootloader reclaimable, executable/modules, reserved-mapped) at
`HHDM_OFFSET + phys` with `RW + NX` and user clear. Framebuffer mappings are
intentionally not rebuilt here because no driver consumes them yet and their
write-combining policy is out of scope.

The subtle part of switching `CR3` is that the instruction after the write
already uses the new tables. Three things must therefore be valid in the new
address space:

1. the code and data of the kernel itself, mapped at
   `0xffffffff80000000`;
2. the current stack, which Limine placed in bootloader-reclaimable memory
   (covered by the HHDM mapping of type 5);
3. the page-table frames, reachable through the HHDM mapping of usable RAM
   that we just built.

Exactly those were mapped before `writeCr3(root)` ran. After the switch, a
`readCr3()` check confirms the low physical-address bits equal the allocated
PML4 frame. Then `pagingInit()` returns `pgOk` and boot continues on the new
address space.

## TLB invalidation and MMIO policy

A TLB is a cache of virtual-to-physical translations, not a cache of the
page tables. Changing a PTE does not automatically evict an old translation,
so `unmapPage()` and `remapPage()` execute `invlpg` for the changed virtual
page. The paging self-test makes this observable: it maps frame A at
`0x4000000000`, touches it to populate the TLB, remaps the same virtual page
to frame B with a different marker, and reads B through the same virtual
address. It then unmaps a mapped page, touches it beforehand, unmaps and
`invlpg`s it, and a separate variant deliberately reads it again to prove
the access faults with `CR2` equal to that virtual address.

`mapMmioRange()` (`src/paging.nim:474-510`) is a separate path from normal
RAM mapping. It requires a page-aligned virtual address, physical address,
and size; rejects canonical/overflow failures; rejects any range that
overlaps a `USABLE` memory-map entry; and maps with `RW + NX + PCD`. The
self-test finds a reserved physical page, maps it through this path, checks
the PTE has `Present|Writable|Pcd|Nx` and no user bit, unmaps it, then
checks that asking for a usable-RAM physical page is rejected with
`pgUsableRam`. It verifies the policy by inspecting the PTE bits; it does not
measure device timing or program the PAT/MSRs.

## Deliberate `#PF` tests

The early-exception dispatcher from milestone 02 already prints

```text
KATANA: EXC 14 <error-code> cr2=<fault-address>
```

for vector 14 and halts. With kernel-owned page tables installed, the paging
test variants use that path to check the CPU enforcement bits:

* variant 10 reads the never-mapped `0x0000004000003000`: present bit is 0,
  error code `0x0000000000000000`.
* variant 11 writes to the first byte of `.text` at `0xffffffff80001000`,
  mapped read-only: present=1 and write=1, error code `0x0000000000000003`.
* variant 12 maps a writable, non-executable data page at
  `0x0000004000004000` and jumps to a `ret` byte in it: present=1 and
  instruction-fetch=1 (bit 4), error code `0x0000000000000011`.
* variant 13 maps `0x0000004000000000`, accesses it, unmaps it (which executes
  `invlpg`), then reads it again: non-present, error code `0`, `CR2` is the
  unmapped virtual address.

Each variant must produce exactly one diagnostic line after exactly one
`BOOT OK`, must not print a completion line, and must leave QEMU in the
kernel halt loop.

## Reproducible commands and observed output

```sh
just check          # build, ELF contract, normal boot smoke test
just test-memory    # frame allocator and map-validation self-test
just test-paging    # page-table self-test and the four #PF variants
just test-exceptions
just debug          # QEMU paused with GDB stub on 127.0.0.1:1234
```

`just check` passed; the observed tail was:

```text
  ok    .limine_requests size 0xd8
  ok    start marker, base revision tag (6), HHDM/memmap/executable-address requests, end marker in order
  ok    no undefined symbols
  ok    no FP/SIMD register operands in disassembly
  all checks passed in 138 ms
smoke: KATANA: BOOT OK (once) from build/serial-smoke.bin in 2045 ms
```

`just test-memory` booted the `-d:KatanaMemTest=1` build and observed:

```text
memory: KATANA: MEM OK (once) from build/serial-memory.bin
```

That self-test checks valid and invalid synthetic memory maps (overflow,
unaligned usable, zero length, unknown type, overlap, unsorted), allocates
two distinct aligned zeroed frames, writes a marker into one, frees and
reallocates it to confirm reuse and zeroing, rejects double/unaligned/kernel/
frame-zero frees, and allocates until exhaustion before freeing one frame and
allocating again.

`just test-paging` observed:

```text
  ok    variant 1: 'KATANA: PAGING OK' once, halted (build/serial-paging-1.bin)
  ok    variant 10: 'KATANA: EXC 14 0x0000000000000000 cr2=0x0000004000003000' once, halted (build/serial-paging-10.bin)
  ok    variant 11: 'KATANA: EXC 14 0x0000000000000003 cr2=0xffffffff80001000' once, halted (build/serial-paging-11.bin)
  ok    variant 12: 'KATANA: EXC 14 0x0000000000000011 cr2=0x0000004000004000' once, halted (build/serial-paging-12.bin)
  ok    variant 13: 'KATANA: EXC 14 0x0000000000000000 cr2=0x0000004000000000' once, halted (build/serial-paging-13.bin)
paging: all variants passed
```

Variant 1 also verifies the kernel mappings, the HHDM mapping, `CR0.WP`,
`EFER.NXE`, and `CR3`, allocates two frames, exercises map/remap/unmap and
TLB-visible remapping, rejects bad virtual/physical/flag combinations, and
checks MMIO cache bits and the usable-RAM rejection.

## Verifying the address space with GDB

After booting the paging test variant with `just debug`, we break at
`runPagingSelfTest` (after `pagingInit()` and the `CR3` switch) and inspect
QEMU's register view:

```text
$cr0  = 0x80010011        PG (bit 31), WP (bit 16), PE
$cr4  = 0x00000020        PAE, LA57 clear
$efer = 0x0000000000000d00 LME, LMA, NXE
$cr3  = 0x0000000000001000 kernel PML4 physical frame
$rsp  = 0xffff80000dbd5fa8 HHDM-mapped Limine stack
```

The runtime globals read from kernel memory confirm the rest of the story:

```text
hhdmOffset = 0xffff800000000000
kernelPhysBase = 0x000000000bbd3000
kernelSize = 0x4d000
rootPhys = 0x1000
```

Walking the new page tables through the HHDM (`hhdmOffset + phys`) showed
intermediate entries with `Present|Writable` and `User=0` (`0x2023`, `0x3023`,
`0x4023`), then leaf entries:

```text
.text   0xffffffff80001000 -> 0x000000000bbd4021  P+Accessed, NX=0  (RX)
.rodata 0xffffffff80005000 -> 0x800000000bbd8021  P+Accessed, NX, W=0 (R)
.data   0xffffffff80007000 -> 0x800000000bbda003  P+W+NX       (RW)
HHDM+kernelPhys 0xffff80000bbd3000 -> 0x800000000bbd3003 P+W+NX (RW)
```

Note the PML4 entry for the higher-half kernel (`0x2023`) and the PML4 entry
for the HHDM (`0x5023`) are separate branches; HHDM is not identity mapping,
and the kernel image mapping is not the same thing as its direct-map alias.
The page-table frames themselves (`root = 0x1000`) were allocated from usable
RAM by our frame allocator, not handed to us by Limine.

## What this milestone verified and what it did not

Verified under QEMU q35 / OVMF with the pinned toolchain:

- `just check`, `just test-memory`, `just test-paging`, and
  `just test-exceptions` all pass.
- Normal boot still emits exactly one `KATANA: BOOT OK\n` and halts after
  installing kernel-owned page tables.
- Invalid memory-map responses and allocator misuse are rejected; the frame
  allocator exhausts and recovers as tested.
- Page-table permissions enforce W^X and NX: writing `.text` and executing
  an NX page both fault with the expected error codes and `CR2` values.
- TLB invalidation is behaviorally exercised on remap and unmap.
- MMIO mappings carry the `PCD` cache-disable bit, are NX/supervisor-only,
  and reject usable-RAM physical ranges.

Not verified or deliberately out of scope for this milestone: real hardware
and the Limine BIOS path; reclamation of bootloader-reclaimable/ACPI memory;
freeing page-table hierarchies; huge pages; PCID/`INVPCID`/TLB shootdown/SMP;
user-accessible mappings or ring 3; demand paging, swap, copy-on-write, or
`mmap`; full PAT/MTRR management or actual device timing; framebuffer
mapping; ACPI/APIC/timers/interrupts (still disabled); and kernel stack
allocation or guard pages beyond the bootloader stack we keep mapped.

## Summary

1. `src/boot/limine.nim` now requests and validates the memory map, HHDM
   offset, and executable physical/virtual addresses; `memoryInit()` rejects
   malformed or inconsistent responses before any frame is handed out.
2. `src/memory.nim` tracks 4 KiB frame ownership with managed/used bitmaps,
   reserves frame zero and the kernel footprint, allocates zeroed frames
   through the HHDM, validates frees, and fails closed on exhaustion.
3. `src/paging.nim` builds a kernel-owned four-level address space with 4 KiB
   leaves, maps the kernel ELF sections and HHDM-covered regions, enables
   `EFER.NXE` and `CR0.WP`, switches `CR3`, and rejects invalid permissions.
4. `mapPage`/`remapPage`/`unmapPage` maintain TLB correctness with `invlpg`,
   `mapMmioRange` enforces an uncacheable device policy, and deliberate
   `#PF` variants plus GDB inspect the resulting tables and registers.

## Things to try

- Remove the `invlpg` call from `remapPage()` and run `just test-paging`.
  Does the remap test catch a stale translation on QEMU? What does the Intel
  manual say you are allowed to assume about the TLB?
- Map a page, then clear its present PTE bit directly through the HHDM instead
  of using `unmapPage()`. What `#PF` error code and `CR2` do you expect, and
  how does that compare with variant 13?
- Ask `mapMmioRange()` for a page inside the framebuffer entry (type 7) that
  currently has no HHDM mapping in our new tables. What PTE bits does it get,
  and why is that separate from the HHDM's write-back policy?
- Change `MaxTrackedPhys` to a smaller value and boot with more decoded
  usable RAM. How does the allocator fail, and where would you move the
  bitmap to remove the fixed limit?
