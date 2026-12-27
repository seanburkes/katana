# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — Hardware subsystems: framebuffer, PCIe ECAM & virtio-blk

**Learning goal.** Learn how a kernel owns device-facing memory one device at a
time: validate bootloader device metadata, map MMIO explicitly with the right
cache policy, discover a PCIe function through ACPI MCFG and ECAM, and complete a
poll-first modern VirtIO 1.x block request using explicitly owned DMA frames.
Keep interrupts out of this milestone: the device path must work by polling
first, and normal boot must remain unchanged.

**Policy decisions to pin before coding.**
- **Normal boot unchanged.** Framebuffer, PCIe, and virtio-blk initialization
  are explicit module entry points exercised only by self-test variants in this
  milestone. Normal boot prints one `BOOT OK`, arms no scheduler timer, and
  probes no new device. A later milestone can wire a framebuffer console or
  driver manager.
- **Framebuffer.** Add the Limine framebuffer request/response in
  `src/boot/limine.nim` matching the pinned `limine.h`, with static size
  assertions. Validate the response pointer/count/framebuffer pointers as
  HHDM-mapped Limine data and validate mode fields (non-zero width/height,
  pitch/height overflow, RGB memory model, supported bpp, coherent masks and
  shifts). Treat the response's address as an HHDM pointer and compute the
  physical base by subtracting `hhdmOffset()`; use type-7 memory-map entries only
  as a sanity cross-check, never as the address source. Map the scanout at a
  fixed kernel VA via `mapMmioRange()` with `cpUncacheable` for this milestone;
  record PAT/write-combining as deferred. Support 32bpp RGB initially and reject
  other formats with explicit error codes. Drawing primitives are bounded
  fill/clear/put-pixel; no font, terminal, or wall-clock UI.
- **PCIe ECAM.** Extend the existing ACPI XSDT/RSDT walk minimally to locate and
  validate MCFG (signature, length, checksum, allocation entries, bus range,
  alignment/overflow). New `src/pci.nim` maps the ECAM allocation at a fixed
  kernel VA uncacheable, validates bus/device/function/offset bounds, implements
  8/16/32-bit config accesses, and walks a bounded capability list. Enumerate
  devices and match by vendor/device/class; do not hardcode a BDF. BAR parsing
  handles 32-bit and 64-bit memory BAR pairs; I/O-port BARs and bridge-window
  configuration are out of scope. Do not enable bus mastering until a driver
  explicitly claims the device.
- **VirtIO transport and block device.** Require modern VirtIO 1.x PCI vendor
  capabilities (`common_cfg`, `notify_cfg`, `isr_cfg`, `device_cfg`) and
  `VIRTIO_F_VERSION_1`; accept transitional devices only when modern
  capabilities are present, and reject legacy-only devices. Map the MMIO BAR(s)
  uncacheable. Device init: reset status, `ACKNOWLEDGE`, `DRIVER`, negotiate
  features, configure one bounded queue, verify `FEATURES_OK`, then `DRIVER_OK`.
  Use split virtqueue rings with one physical frame per ring (page-aligned,
  zeroed) and a fixed small queue size; no indirect descriptors, no
  scatter-gather, no multiqueue, and no interrupts — poll the used ring with
  explicit `lfence`/`mfence` ordering, check used index/id/length and request
  status, and clear/ignore the ISR byte. Use 512-byte sectors, one request at a
  time, little-endian request header/status, and a separate data buffer frame.
- **DMA ownership.** Frames handed to a device are leased from `memory.nim`
  (or a small fixed lease table): allocate/zero, translate to physical address,
  remain owned until completion or device reset, and cannot be freed during
  device ownership. Every error path resets the device and releases leases
  before returning. There is no IOMMU enabled; document that these checks are
  software discipline, not hardware enforcement.
- **Test disk.** Test scripts attach a 1 MiB disposable raw disk as an additional
  QEMU `drive if=virtio` (the boot image is already attached that way). Drivers
  select the data disk by expected sector capacity rather than enumeration
  order. The host pre-fills known sector contents; the kernel verifies reads,
  writes a distinct signature, reads it back, and the script re-checks the file
  on the host after QEMU exits.

**Ordered checkpoints.**
1. Add Limine framebuffer request/response plus `src/framebuffer.nim` with
   metadata validation, MMIO mapping, bounded pixel helpers, and error codes.
   Add self-test variant 0 reporting mode/pitch/bpp, exercising fill/put-pixel
   readback, edge bounds, and an out-of-range refusal; print `KATANA: FB OK`.
2. Add validated MCFG discovery to the ACPI walk and `src/pci.nim` with ECAM
   mapping, config read/write, capability walk, BAR decode, and device listing.
   Add self-test variant 1 that prints discovered devices/IDs/BARs, asserts the
   expected QEMU virtio devices are present, and prints `KATANA: PCI OK`.
3. Add DMA lease state/helpers and error-path reset/release tests.
4. Add VirtIO PCI transport and virtio-blk modern poll-first driver with feature
   negotiation, one static queue, read and write requests, completion polling,
   and device reset on failure. Add self-test variant 2 on the second QEMU
   virtio disk: verify pre-filled sectors, write/read back a signature sector,
   report capacity/queue size/status, and print `KATANA: VIRTIO OK`.
5. Add `tools/boot/test-hw.sh` / `just test-hw` (and hook into `test-all`)
   building each variant with a test define, creating/checking the 1 MiB raw
   image, running QEMU with the extra virtio drive for variant 2, and asserting
   exactly one boot OK plus the variant OK marker and no failure diagnostics.
   Record framebuffer/PCI/virtio observations and out-of-scope decisions in
   `docs/tutorial/08-hardware-subsystems-and-virtio.md`.

**Reproducible commands.**
```sh
just build
just check-elf
just test-hw
just test-all
just check
```

**Acceptance criterion.**
- Normal boot still prints exactly one `KATANA: BOOT OK\n`, enters the tickless
  idle loop, and performs no framebuffer/PCI/virtio initialization or drawing.
- `just test-hw` runs the framebuffer, PCIe ECAM, and virtio-blk scenarios and
  each boot prints its single `KATANA: FB OK`, `KATANA: PCI OK`, or
  `KATANA: VIRTIO OK` after `KATANA: BOOT OK`, then halts, with no `PANIC`,
  `BOOT FAIL`, `TASK FAIL`, `HW FAIL`, `EXC`, or `IRQ` diagnostic.
- Framebuffer test validates the Limine mode, maps the scanout through our page
  tables, writes and reads back pixels through masks/pitch, and rejects an
  out-of-range coordinate.
- PCI test finds an MCFG ECAM window, enumerates the QEMU virtio devices with
  expected vendor/device/class, decodes BARs/capabilities, and rejects
  out-of-range BDF/offset access.
- VirtIO test reads host-prefilled sectors from the 1 MiB test disk, writes and
  reads back a signature sector with completion status OK, and the host script
  confirms the signature is present in the image file after QEMU exits.
- DMA lease test rejects freeing a device-owned frame and double release, and
  failed init/reset paths release leases.
- All earlier `just test-*` suites remain green, and `just check-elf` still shows
  no FP/SIMD operands, TLS, or dynamic sections.

**Verification checks.**
- `just check` (build, ELF contract, boot smoke).
- `just test-hw`, `just test-all`.
- Inspect new symbols with `nm build/kernel.elf`; record observed framebuffer
  mode/pitch/bpp, PCI device list/BARs, virtio queue size/capacity/status, and
  host-side disk image verification in the tutorial.
- Write `docs/tutorial/08-hardware-subsystems-and-virtio.md` from observed
  serial output and register/memory evidence.

**Out of scope.** Framebuffer font/terminal or normal-boot drawing,
write-combining/PAT policy and a kernel VA allocator, legacy VirtIO I/O-port
transport, I/O-port PCI config access, PCI bridges/window assignment beyond
scanning MCFG buses, MSI/MSI-X, I/O APIC routing, device interrupts and
notification/coalescing policy, deferred-work queues, multiqueue/indirect
descriptors/scatter-gather, virtio-net/virtio-rng, IOMMU setup and hardware DMA
enforcement, partition/filesystem parsing, and capability enforcement.

## Later
