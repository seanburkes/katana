# 13 — Write-combining framebuffer, kernel VA windows, and a text console

## The question

Up to this point Katana looked at device memory in two uncomfortable ways.
The framebuffer was mapped *uncacheable* at one hard-coded virtual address,
while PCIe ECAM, the Local APIC, VirtIO BARs, MSI-X tables, and even the paging
self-test pages each had their own carved-out constants:

```text
0x0000004000000000  paging test pages
0x0000005000000000  framebuffer
0x0000005100000000  PCIe ECAM
0x0000005200000000  VirtIO BARs
0x0000005400000000  MSI-X tables
0xFFFFF00000000000  Local APIC
```

Those addresses worked because nothing collided yet. They do not tell us who
owns a window, they leave huge unused gaps, and every new device is another
chance to pick an address that already belongs to something else. The
framebuffer has a matching performance problem: mapping a scanout uncacheable
means every pixel store goes straight to the device path instead of being
combined in a cache line. Correct, but a poor way to draw text.

So this milestone asks three linked questions. How does x86 decide that a
particular page is write-combining, and how do we verify that the bootloader
actually configured it that way? How do we hand out kernel virtual ranges
without a heap, while keeping ownership and rollback honest? And once the
framebuffer is write-combining and its VA comes from an allocator, can we put a
small bitmap-font console on it without disturbing normal boot?

The answer is a page-table cache policy, a bounded VA window table, and an
8x16 font renderer with a serial fallback.

## PAT is part of the page-table contract

x86 has two layers for memory type: the fixed MTRRs and the Page Attribute
Table (PAT). Katana does not program MTRRs; it follows Limine's contract and
uses the PAT entries the bootloader establishes. For a 4 KiB leaf PTE, the
cache type is selected by three bits:

```text
PAT index = (PTE bit 7 PAT) * 4 + (PTE bit 4 PCD) * 2 + (PTE bit 3 PWT)
```

The bit-7 slot is overloaded: in a page-directory entry it means `Huge`, but in
a 4 KiB leaf PTE it is the PAT selector. `src/paging.nim` already defined the
PCD and PWT flags, and now adds `FlagPat` for bit 7. The three policies map to:

```text
CachePolicy     PTE cache bits             PAT entry
cpWriteBack     PAT=0 PCD=0 PWT=0          PAT0 = WB  (0x06)
cpUncacheable   PAT=0 PCD=1 PWT=0          PAT2 = UC- (0x07)
cpWriteCombining PAT=1 PCD=0 PWT=1         PAT5 = WC  (0x01)
```

Notice that write-combining is not merely "turn on the PAT bit". It is the
specific combination `PAT=1, PWT=1, PCD=0`, which selects entry 5. If Limine
had left the reset PAT layout in place, entry 5 would be WT, not WC, and our
"write-combining" mapping would quietly be something else.

The first implementation assumed the wrong Limine table and failed at boot with:

```text
KATANA: BOOT FAIL: unexpected IA32_PAT layout
```

Reading `IA32_PAT` (MSR `0x277`) on the QEMU reference host showed:

```text
0x0000010500070406
```

Split into bytes from PAT0 upward, that is:

```text
PAT0 0x06 WB     PAT4 0x05 WP
PAT1 0x04 WT     PAT5 0x01 WC
PAT2 0x07 UC-    PAT6 0x00 UC
PAT3 0x00 UC     PAT7 0x00 UC
```

Limine uses WP at index 4, not WB. `patLayoutMatchesLimine()` in
`src/paging.nim:129` now validates all eight bytes against that observed layout,
and `pagingInit()` checks CPUID leaf 1 EDX bit 16 for PAT support before
accepting the MSR. Both failures are explicit `PagingError` values (`pgNoPat`,
`pgBadPat`): the kernel refuses to continue rather than accepting a mapping
whose cache bits mean the wrong thing. `leafCacheFlags()` (`src/paging.nim:169`) encodes the cache
bits so the model tests and the live paging self-test can assert the exact
combination.

`mapMmioRangePolicy()` (`src/paging.nim:527`) is the general entry point; `mapMmioRange()` remains the
uncacheable wrapper used by device registers. It rejects `cpWriteBack` for MMIO
and keeps the existing rollback loop: if page N fails, pages 0..N-1 are
unmapped, and the caller releases its VA window.

## A bounded VA window allocator

`src/va.nim:11` owns a 64 GiB canonical arena starting at `0x0000004000000000`.
The layout is deliberately static: a table of 32 live windows (`MaxVaWindows`),
each describing base, size, used state, and a generation number. There is no
linked list, no heap, and no sorted interval tree. `vaAllocIn()` (`src/va.nim:68`) does a
deterministic first-fit scan:

```text
arena 0x0000004000000000 .................................... 0x0000005000000000
      | APIC | framebuffer | ECAM | VirtIO BARs | MSI-X | ... |
      ^ 4 KiB ^ 4 MiB ...
```

When asked for a page-aligned size and power-of-two alignment, it starts at the
arena base, aligns the candidate, and scans the live window table. If the
candidate overlaps a live window, it moves to that window's end, re-aligns, and
starts again. When a gap is found, the allocator takes the first free table
slot, stamps a fresh generation, and returns a `VaWindow` handle containing the
base, size, slot, and generation.

Release checks the slot, size, base, and generation before marking the slot
free. That makes double release and stale handles safe: the next allocation in
that slot gets a new generation, so an old handle cannot free the new owner.
`vaAllocPages()` is the page-count convenience wrapper.

The device code now stores the handle instead of a constant:

- `framebufferInit()` reserves `mappedBytes`, maps it with
  `mapMmioRangePolicy(..., cpWriteCombining)`, and records `fbWindow`.
- `pciInit()` reserves the ECAM span; `apicInit()` reserves one page.
- `virtioTransportOpen()` gives each mapped BAR its own window and releases it
  in `closeOpenBars()`.
- `msixOpen()` reserves the table pages and releases them in `msixClose()`.
- The paging self-test allocates its map, MMIO, and unmapped windows instead of
  using `0x4000000000`..`0x4000004000`.

Because the Local APIC is initialized before the framebuffer self-test and
before the paging test variants, the APIC takes the first page at
`0x0000004000000000` and the next allocation starts at
`0x0000004000001000`. That is why the framebuffer reports

```text
va=0x0000004000001000
```

and why the paging test's deliberate faults now land at
`cr2=0x0000004000001000` instead of the old constants. `tools/boot/test-paging.sh`
was updated to expect the deterministic allocator placement.

## A bitmap console over the write-combining framebuffer

`src/font8x16.nim` holds 95 printable ASCII glyphs (32 through 126), each 16
rows of 8 bits with the leftmost pixel in bit 7. The bitmaps were generated
from Noto Sans Mono at 11 px and embedded as a constant array; `glyphRow()`
returns zero for anything outside the table.

`src/console.nim:43` separates the cursor arithmetic from the drawing. The pure
state machine `consolePutCharLayout()` turns one character into an action:

```text
coNone            no drawing (control character, CR, tab within line)
coDraw            draw the glyph at (col, row)
coScrollThenDraw  scroll one text row up, then draw at the new bottom row
coScroll          scroll one text row up only (newline/tab at bottom)
```

The layout has `cols = framebuffer.width / 8` and
`rows = framebuffer.height / 16` (160 x 50 on QEMU's 1280x800 mode). A printable
character advances the column; reaching `cols` wraps to the next row, and
falling past `rows` scrolls. Newline resets the column and advances a row;
carriage return resets the column; tab moves to the next multiple of 8 columns
or wraps/scrolling if that would pass the right edge. All rendering is clipped
by the layout dimensions and uses the framebuffer's existing bounds-checked
pixel helpers.

Drawing uses the foreground and background colours to paint all 8x16 pixels of
a cell, so the glyph is readable on any background. Scrolling is implemented
as `scrollUpPixels()` in `src/framebuffer.nim`: it copies rows upward with
ordinary 32-bit stores and fills the newly exposed bottom row with the
background colour. `putPixel` and `fillRect` also switched from per-call MMIO
helpers to direct typed writes, because the mapping is now write-combining;
`readPixel` issues a memory fence before its readback so the verification path
observes the completed stores.

`consoleInit()` (`src/console.nim:126`) is explicit. It requests the framebuffer; if the framebuffer
cannot be initialized it selects serial mode instead. `consoleInitSerialFallback()`
exists for the self-test to force that path. Normal boot never calls either
function, so it still prints only `KATANA: BOOT OK` on COM1 and never probes the
framebuffer. Console calls must come from task context, not an interrupt
handler: they perform unbounded-in-time pixel loops, not locks.

## Running the tests

`src/consoletest.nim` has three compile-selected variants, driven by
`tools/boot/test-console.sh` and `just test-console`:

- **Variant 0 — model:** checks the PAT byte decoder and layout rejection, the
  leaf cache-bit encoding, VA allocator alignment/overlap/exhaustion/gap
  reuse/generation-staleness, and console cursor wrap/tab/CR/scroll arithmetic.
- **Variant 1 — live framebuffer:** initializes the WC framebuffer, asserts the
  mapped PTE's cache bits are `FlagPat|FlagPwt`, reads the live `IA32_PAT`, and
  renders known glyphs. It verifies every pixel of `"KATANA"`, checks that a
  full row wraps to the next row, then writes `"A\nB"`, scrolls one text row
  via newlines, and checks that `B` moved to row 0.
- **Variant 2 — serial fallback:** selects serial-only mode and emits a line
  through the console API to prove the fallback path writes COM1.

Observed serial output for the live variant:

```text
KATANA: BOOT OK
CONSOLE: pat=0x0000010500070406 wc=0x0088 va=0x0000004000001000
CONSOLE: cols=160 rows=50
CONSOLE: fb ok
KATANA: CONSOLE OK
```

`wc=0x0088` is `FlagPat (0x80) | FlagPwt (0x08)`, the WC bit pair. The full run:

```sh
just test-console
```

```text
  ok    model: 'CONSOLE: model ok' and KATANA: CONSOLE OK once
  ok    framebuffer-console: 'CONSOLE: fb ok' and KATANA: CONSOLE OK once
  ok    serial-fallback: 'CONSOLE: serial fallback ok!' and KATANA: CONSOLE OK once
console: all variants passed
```

The existing framebuffer/pci/virtio self-test remains green with the allocated
WC mapping:

```sh
just test-hw
```

```text
  ok    framebuffer: KATANA: FB OK (once)
  ok    pci: KATANA: PCI OK (once)
  ok    virtio-blk: KATANA: VIRTIO OK (once)
hw: all devices passed
```

And the paging suite confirms the moved test windows and new `#PF` addresses:

```sh
just test-paging
```

```text
  ok    variant 1: 'KATANA: PAGING OK' once, halted
  ok    variant 10: 'KATANA: EXC 14 0x0000000000000000 cr2=0x0000004000001000' once
  ok    variant 11: 'KATANA: EXC 14 0x0000000000000003 cr2=0xffffffff80001000' once
  ok    variant 12: 'KATANA: EXC 14 0x0000000000000011 cr2=0x0000004000001000' once
  ok    variant 13: 'KATANA: EXC 14 0x0000000000000000 cr2=0x0000004000001000' once
paging: all variants passed
```

`just check` still builds, validates the ELF contract, and boots the normal
kernel with exactly one `KATANA: BOOT OK`; `just test-all` runs every suite.

## What this milestone verified and what it did not

Verified under QEMU/OVMF:

- The live `IA32_PAT` value is `0x0000010500070406`, matching the eight-entry
  layout asserted by `patLayoutMatchesLimine()`.
- The framebuffer PTE at its allocated VA has `FlagPat|FlagPwt` and no `FlagPcd`,
  so it decodes as PAT5 (WC); the paging self-test also checks explicit WC and
  UC mappings and rejects WB MMIO.
- The VA allocator's model rejects zero/unaligned/non-power-of-two/invalid
  requests, exhausts its table cleanly, reuses gaps, and refuses stale/double
  releases.
- Rendered glyph pixels match the embedded bitmap cell-for-cell, wrapping and
  one-row scrolling move the expected rows, and serial fallback emits its text
  on COM1.
- Normal boot remains silent on framebuffer devices and emits one `BOOT OK`.

Deliberately not verified or implemented:

- Real display hardware, MTRR/PAT conflict interactions, or write-combining
  performance measurements. QEMU's memory model does not distinguish WC from
  WB timing the way physical hardware does.
- Keyboard/input, line editing, ANSI escape sequences, Unicode, dynamic fonts,
  hardware cursors, or changing display modes.
- A normal-boot console policy or logging API; that belongs with the first
  shell/user-facing consumer.
- Any IOMMU, additional devices, or heap-backed VA allocation.

## Summary

1. `src/paging.nim` adds `cpWriteCombining`, validates PAT support and the
   actual Limine `IA32_PAT` layout, and exposes `mapMmioRangePolicy()` with WC
   and UC leaf encodings.
2. `src/va.nim` replaces fixed MMIO/test addresses with a 32-window,
   generation-tagged first-fit allocator over a 64 GiB arena; framebuffer, PCIe,
   APIC, VirtIO, MSI-X, and paging tests own their windows and release them.
3. `src/font8x16.nim` and `src/console.nim` add a bounded ASCII console with
   clipping, wrapping, tab/CR/newline, row scrolling, and serial fallback.
4. `src/consoletest.nim` / `tools/boot/test-console.sh` / `just test-console`
   prove the PAT/VA/console invariants; existing hw, paging, and normal-boot
   checks remain green.

## Things to try

- Print `currentPatValue()` after temporarily changing PAT5 to WT in a scratch
  build. Which mapping would silently stop being write-combining if the layout
  check were removed?
- Allocate a 4 KiB window, release it, allocate again, and try to release the
  old `VaWindow` handle. Why does the generation check matter even though the
  address is identical?
- Change the console to draw a glyph with a non-black background and verify
  that a scroll moves whole cells rather than only the set bits of the text.
- Try writing 160 `#` characters in the live console variant and then a `W`.
  Which row and column receive the `W`, and where would a 161st character land?
