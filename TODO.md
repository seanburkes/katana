# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — PAT/write-combining framebuffer, static kernel VA allocator, and minimal text console

**Learning goal.** Treat cache policy and kernel virtual addresses as explicit
page-table state instead of hidden constants. Learn how x86 PAT selects
write-combining (WC) for a leaf mapping, verify the bootloader's PAT layout
before trusting it, replace scattered fixed MMIO/test VAs with one bounded
static allocator that has ownership and rollback, and use a WC framebuffer to
render a small bitmap-font text console with a serial fallback. The invariant
is that every device or test window comes from the allocator, is released when
unmapped, and never collides with the kernel image, HHDM, or another window.

**Policy decisions to pin before coding.**

- **Normal boot unchanged.** Normal boot still emits exactly one
  `KATANA: BOOT OK` on COM1 and does not initialize the framebuffer, PCIe, or
  console. The console is initialized only by an explicit entry point exercised
  by the new self-test variants (a later milestone can wire it to normal boot).
- **PAT verification is fail-closed.** Confirm CPUID PAT support and read
  `IA32_PAT` (MSR `0x277`) before accepting `cpWriteCombining`; decode the
  actual eight PAT entries and expose an explicit error if the layout expected
  by the encoding is absent. Do not assume the bootloader configured PAT
  without checking it. Document the QEMU/TCG result and state what was not
  verified on real hardware or under MTRR interaction.
- **VA window policy.** One static kernel arena (page-aligned, canonical, with
  a documented base/limit outside the kernel image and HHDM) serves all dynamic
  kernel MMIO and test windows. Keep allocation deterministic and bounded with
  a fixed-capacity window table: no heap, page-granular size/alignment, overlap
  rejection, overflow rejection, explicit release, and rollback when a mapping
  fails partway. Migrate `FramebufferVa`, `EcamVa`, `VirtioBarVaBase`,
  `MsixVaBase`, `ApicMmioVa`, and the paging test VAs; remove the old fixed
  constants rather than leaving aliases.
- **Cache policy split.** Keep `cpWriteBack` for normal RAM, `cpUncacheable`
  as the default for device registers, and use `cpWriteCombining` only for the
  framebuffer scanout. Add `mapMmioRangePolicy()` (or equivalent) while keeping
  `mapMmioRange()` as the uncacheable wrapper. Extend pattern/fill loops so
  WC writes are not defeated by diagnostic readback in the hot path.
- **Console scope.** Bounded ASCII-only bitmap font (8x8 or 8x16) for
  printable characters plus newline, carriage return, tab, and simple scrolling;
  clip every glyph against framebuffer bounds; ignore unsupported control
  characters deterministically. If framebuffer init is unavailable, the console
  falls back to serial rather than failing. No keyboard/input, ANSI escape
  parsing, dynamic font loading, or display-mode switching.

**Ordered checkpoints.**

1. Extend `src/paging.nim` with `cpWriteCombining`, a leaf PAT flag, and
   PAT-layout validation through CPUID/`IA32_PAT`. Add
   `mapMmioRangePolicy(va, phys, size, policy)` with `mapMmioRange()` remaining
   the uncacheable wrapper; keep rollback on partial map failure and extend
   `expectMapping()`/paging self-tests to assert the exact leaf flags for WB,
   UC, and WC.
2. Add `src/va.nim`: the static arena/window table with reserve/release,
   alignment, exhaustion, overlap, and invalid-range errors; expose window
   handles containing base and size and make release idempotent. Add pure model
   tests that exercise the table against injected boundaries.
3. Move the framebuffer, PCIe ECAM, APIC, VirtIO BAR, MSI-X table, and paging
   test mappings onto allocated `VaWindow` handles; store and release the
   handle wherever a mapping is torn down, and make `framebufferInit()` fail
   cleanly if its window cannot be reserved or mapped WC. Update the paging
   test's deliberate `#PF` addresses and `tools/boot/test-paging.sh` expected
   `CR2` values to match the deterministic allocations.
4. Add a bounded bitmap font (`src/font8x8.nim` or `font8x16.nim`) and
   `src/console.nim` with initialization, clear, character/string output,
   cursor wrap/scroll, clipping, and serial fallback. Keep all state static,
   allocation-free, and IRQ-unsafe by documentation: callers must be in task
   context while rendering.
5. Add `src/consoletest.nim`, `tools/boot/test-console.sh`, and
   `just test-console`. Use a pure model variant for VA/PAT/console arithmetic
   (including serial-sink fallback) and a live variant that initializes the
   framebuffer, verifies its PTE decodes to WC under the observed PAT layout,
   renders known text, checks glyph pixels/hash through `readPixel`, and proves
   clipping, wrapping, and scrolling. Keep `just test-hw`'s framebuffer variant
   and existing paging/hw markers green.
6. Update `docs/phase0-contract.md` with the new target, refresh the
   hardware-subsystems research baseline, and write
   `docs/tutorial/13-pat-va-console.md` from observed serial diagnostics, PAT
   MSR/PTE values, allocator traces, and pixel-readback results. State plainly
   what remains unverified on real display hardware.

**Reproducible commands.**

```sh
just doctor
just check
just test-console
just test-hw
just test-paging
just test-all
```

**Acceptance criterion.**

- `just check` stays green with normal boot emitting exactly one
  `KATANA: BOOT OK` and no framebuffer/console output.
- `just test-console` passes exactly one `KATANA: CONSOLE OK` per variant:
  the model variant proves allocator, PAT/leaf-flag, console cursor/clip/scroll,
  and serial-fallback invariants; the live variant proves WC PTE flags, PAT
  layout validation, and pixel-level glyph rendering/readback.
- `just test-hw` still prints `KATANA: FB OK`, `KATANA: PCI OK`, and
  `KATANA: VIRTIO OK`; `just test-paging` and `just test-all` stay green after
  the VA migration.

**Verification checks.**

- PAT: CPUID reports PAT, the read `IA32_PAT` bytes match the documented
  WB/WT/UC-/WC layout, `cpUncacheable` maps to the expected UC- entry, and
  `cpWriteCombining` maps to the expected WC PTE bits; an invalid/absent PAT
  layout is rejected rather than silently producing WB mappings.
- VA allocator: zero/overflow/unaligned requests are rejected; windows are
  page-aligned and non-overlapping; release allows reuse without waking stale
  handles; failed multi-page MMIO mapping rolls back to an unmapped range and
  returns its window.
- Console: known ASCII glyphs match the embedded bitmap bit-for-bit in
  framebuffer readback; drawing at the right/bottom edge clips without writing
  outside the framebuffer; newline/wrap/scroll preserve the expected rows;
  framebuffer-unavailable mode emits the same text through the serial sink.
- Regression: existing framebuffer bounds/readback checks, PCI/VirtIO/MSI-X
  tests, paging fault-address expectations, and all prior suites remain green.

**Out of scope.**

- Keyboard or mouse input, shell/line editing, ANSI escape or terminal
  emulation, rich fonts, Unicode, hardware cursor, and display-mode changes.
- User mode, syscalls, framebuffer consoles in normal boot, or user-facing
  logging policy.
- Real-hardware MTRR/PAT conflict testing, performance benchmarks, IOMMU,
  additional devices, or dynamic allocation of kernel VA windows.

## Later
