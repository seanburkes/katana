# Hardware Subsystems & VirtIO Research Notes

Working research log for device discovery, MMIO ownership, and DMA-based I/O in
Katana. This is not a roadmap commitment: the near-term targets below are the
shortlist most relevant now, while the far-horizon entries record work that
needs a concrete prerequisite first.

Last prioritized: 2026-12-27.

## Current Katana baseline

The completed milestones leave us with a small single-CPU kernel that has
memory protection and scheduling, but no device model:

- Limine base revision 6 provides the HHDM, validated memory map, and
  executable address. `src/memory.nim` tracks frames below 4 GiB with a static
  bitmap; `src/paging.nim` builds kernel-owned four-level page tables and maps
  only the kernel image and the HHDM types it recognises. `MemmapFramebuffer`
  (type 7) is deliberately excluded from `isHhdmMappingType()` and has no
  mapping in our page tables after `pagingInit()`.
- `mapMmioRange()` maps non-usable physical ranges into a caller-chosen virtual
  range with `cpUncacheable` (PWT/PCD bits) and rejects usable RAM. There is no
  write-combining policy, PAT setup, or general kernel virtual-address allocator
  yet; callers pick fixed VAs.
- ACPI support validates RSDP/XSDT/RSDT and parses MADT for the single BSP and
  local APIC. There is no MCFG parsing, no PCIe ECAM mapping, and no PCI
  configuration-space access.
- Local APIC/xAPIC, IDT external vectors, one-shot timer scheduling, and
  preemptive single-CPU tasks work. The legacy PICs are masked; there is no
  I/O APIC routing, MSI/MSI-X programming, deferred-work queue, or per-device
  IRQ ownership.
- `src/ipc.nim` already has `store_release`/`load_acquire` u32 helpers in
  assembly, but no general DMA buffer API, no IOMMU ownership, and no way to
  hand a physical frame to a device with an explicit lifetime.
- Test boots use QEMU `q35` + OVMF and attach the boot image with
  `-drive if=virtio`. No other device is probed by the kernel.

Good near-term targets must stay allocation-light, testable under QEMU using
disposable image files, and explicit about who owns an MMIO window, a DMA
frame, or a device queue.

## Prioritization lens

Rank research against these goals first:

1. **Explicit ownership & bounds** — every device, MMIO window, DMA buffer, and
   completion ring has one owner; physical addresses crossing into a device are
   checked, aligned, and not freed while the device may still touch them.
2. **Verifiability** — configuration values (device ID, BARs, framebuffer mode,
   queue addresses, completion status) are observable in serial output and
   self-tests; host-side scripts can inspect the disposable disk image after a
   boot.
3. **Incremental mechanism** — one device at a time, polling completions before
   enabling interrupts, with small deterministic failure paths.
4. **Simplicity of the transport** — prefer modern VirtIO 1.x PCI capability
   layout over legacy I/O-port setup; no dynamic driver loading or framework
   before one real block device works.

Secondary lenses for later: interrupt coalescing/notification policy, queue
multiplexing, and IOMMU-backed DMA isolation.

## Near-term targets (ranked)

| Rank | Target | Horizon | Suitability now | First seam in Katana |
| ---: | :--- | :--- | :--- | :--- |
| 1 | Limine framebuffer discovery, MMIO mapping, and validated pixel surface | Next milestone | High | Add framebuffer request/response to `src/boot/limine.nim`; new `src/framebuffer.nim` mapping the scanout through `mapMmioRange()` |
| 2 | ACPI MCFG parsing and PCIe ECAM configuration access | Next milestone | High | Extend ACPI table walk to expose MCFG; new `src/pci.nim` for ECAM reads/writes and capability walking |
| 3 | Poll-first modern virtio-blk transport and block read/write | Next milestone | High | New `src/virtio.nim`/`src/virtioblk.nim` over modern PCI capabilities, static virtqueue rings, explicit DMA frame ownership |
| 4 | Explicit DMA buffer/ownership tokens | With target 3 | Medium–High | Lease frames from `memory.nim` with device-ownership state; require release/reset before free; keep no-IOMMU caveat explicit |
| 5 | Device interrupts and notification policy (MSI-X, deferred completion) | After poll-first virtio-blk | Medium | Add vector ownership from the IRQ-safety seam; one virtio-blk queue interrupt; then hybrid interrupt/poll policy |
| 6 | Reusable VirtIO PCI transport for other devices | After blk works | Medium | Split transport setup from virtio-blk; add one second device only when needed (e.g. `virtio-rng`) |

### 1. Limine framebuffer discovery and pixel surface

**Idea.** Request the Limine framebuffer feature, validate the response as
untrusted bootloader data, and treat the framebuffer as a device MMIO mapping
rather than ordinary RAM. At entry Limine maps framebuffer regions through the
HHDM with write-combining caching, but Katana installs its own page tables and
currently leaves type 7 unmapped. A driver must recover the physical range,
map it explicitly with an appropriate cache policy, validate mode/pitch/masks,
and provide bounded pixel-write primitives.

**Why Katana.** The roadmap's device sequence starts here because it exercises
MMIO mapping and bootloader metadata validation without DMA. It also avoids
inheriting the bootloader's mapping assumptions: the kernel must own the
mapping it writes through. A geometric, mask-based pixel writer is enough for
patterns and later text rendering; a full font/terminal or graphical shell is
not needed yet.

**Concrete probes.**

- Add the framebuffer request ID and response structures in
  `src/boot/limine.nim`, matching the pinned `limine.h`, including static size
  assertions.
- Validate the response pointer, count, each framebuffer pointer, and the mode
  fields: non-zero width/height, pitch bounds and overflow, RGB memory model,
  supported bits-per-pixel, and self-consistent channel masks/shifts. Treat the
  response as living in HHDM-mapped bootloader-reclaimable memory.
- Derive the physical base by removing `hhdmOffset()` from the Limine-provided
  pointer; cross-check it against a type-7 memory-map entry only as sanity data
  (the protocol says the framebuffer feature, not the memory map, is
  authoritative). Map the scanout with `mapMmioRange()` at a fixed kernel VA,
  initially `cpUncacheable`, and document PAT/write-combining as a follow-up.
- Implement bounded clear/fill/put-pixel helpers using the channel masks and
  pitch. The self-test fills a known rectangle, reads it back through the
  mapping, verifies edge bounds and one out-of-range refusal, and reports the
  observed mode/pitch/bpp over COM1.
- Keep normal boot free of framebuffer drawing and console output; the test
  variant proves bring-up first, and a later milestone can add a text console.

**Reading.**

- **Limine Boot Protocol** — Framebuffer feature, memory-map type 7, and the
  x86-64 caching section (WB HHDM, WC framebuffer, PAT layout), pinned from the
  project's Limine revision.
- **UEFI Specification** — Graphics Output Protocol (GOP) linear framebuffer
  modes and pixel format concepts behind the firmware handoff.
- **OSTEP, Chapter 36: I/O Devices** — memory-mapped device registers, device
  drivers, and why MMIO cache policy and bounds checks are part of the driver
  contract.

**Gate to promote.** Promote when a framebuffer console or graphical output is
wanted on normal boot; that later work should add PAT/write-combining and a
bounded glyph renderer instead of widening this bring-up test.

### 2. ACPI MCFG parsing and PCIe ECAM configuration access

**Idea.** PCI configuration space is a memory-mapped, per-function 4 KiB window
inside an ECAM region described by the ACPI MCFG table. Extend the existing
validated ACPI walk to find MCFG, validate its header/checksum and allocation
entries, map the ECAM window uncacheable, and expose small config read/write
operations plus a capability-list walker. Enumerate devices and match by
vendor/device/class rather than hardcoding a BDF.

**Why Katana.** PCIe ECAM is the cleanest way to discover the virtio-blk device
that later needs MMIO BARs and bus-master DMA. It also turns the existing ACPI
table validation from MADT-only into a reusable table lookup, while keeping
hardware addresses behind bounds-checked helpers. QEMU `q35` supplies an MCFG
table and ECAM, so the path is fully testable with the current UEFI boot.

**Concrete probes.**

- Refactor the ACPI XSDT/RSDT walk minimally so validated tables can be matched
  by signature; parse MCFG entries (`base_address`, `start_pci_bus`,
  `end_pci_bus`) with alignment/overflow/bounds checks and reject malformed
  tables.
- Map the ECAM allocation with `mapMmioRange()` at a fixed kernel VA, validate
  `bus`/`device`/`function` bounds and offsets, and implement 8/16/32-bit config
  reads/writes. Return an explicit "no device" for `0xFFFF` vendor reads.
- Walk the capability list (status bit 4, bounded chain length, aligned
  offsets) and decode vendor/device, class/subclass, BARs including 64-bit
  memory BAR pairs, and command-register memory/bus-master bits. Keep I/O-port
  BAR legacy configuration out of scope.
- Self-test prints all discovered devices in compact form, asserts the QEMU
  boot disk (and later the test data disk) is found with expected vendor/class,
  rejects out-of-range BDF/offset access, and produces `KATANA: PCI OK`.

**Reading.**

- **ACPI Specification** — MCFG table description and PCI Express MMCONFIG/ECAM
  address layout.
- **PCI Express Base Specification** — configuration-space header, BAR types,
  capability list, command register (memory space, bus master), and MSI/MSI-X
  capabilities as the next step.
- **OSDev wiki, PCI / PCI Express ECAM** — worked config-space offsets and
  conventional enumeration flow.
- **QEMU `q35` machine docs** — default root complex topology and VirtIO PCI
  device placement under OVMF.

**Gate to promote.** Promote when a device driver needs BAR mapping, MSI/MSI-X,
or bridge-window traversal; add those behaviors behind the same config-access
module rather than in a device driver.

### 3. Poll-first modern virtio-blk over PCI

**Idea.** Bring up one modern VirtIO 1.x PCI block device without interrupts:
reset the device, negotiate features, configure one virtqueue, hand physically
addressed descriptor/available/used rings and a request buffer to the device,
submit a read or write request, and poll the used ring with explicit memory
barriers. Use a disposable raw disk image with a host-known pattern so the test
proves both the request path and actual persistence.

**Why Katana.** A block device is the first real DMA consumer and exercises the
full chain—ECAM discovery, BAR MMIO mapping, DMA frame ownership, barriers, and
completion handling—before interrupts complicate the picture. VirtIO 1.x PCI
capability layout is a small, documented transport and is the natural device
for QEMU. Polling first gives a deterministic baseline for the later
interrupt/notification-policy work noted in the hardware-interrupts research
log.

**Concrete probes.**

- Pin the modern transport: find the VirtIO PCI vendor capabilities
  (`common_cfg`, `notify_cfg`, `isr_cfg`, `device_cfg`), map the MMIO BAR(s)
  uncacheable, and require `VIRTIO_F_VERSION_1`. Document that transitional
  devices are accepted only when their modern capabilities are present; legacy
  I/O-port transport is out of scope.
- Pin device initialization: reset status to 0, set `ACKNOWLEDGE`, `DRIVER`,
  read/negotiate features, configure one queue (bounded size, static/fixed
  frame-backed rings), set queue PFN/addresses, set `FEATURES_OK` and verify it
  sticks, then set `DRIVER_OK`. Keep interrupts disabled and poll/clear the ISR
  byte or ignore INTx entirely.
- Pin DMA ownership: allocate each ring and request buffer as physical frames
  from `memory.nim`, zero them, translate to physical addresses for the device,
  keep them reserved until completion or device reset, and never free while the
  device owns them. Because no IOMMU is enabled, state clearly that bounds are
  a software discipline, not hardware enforcement.
- Pin request format: 512-byte sectors, one request at a time, 16-byte header +
  status byte in a frame or page with a separate data buffer, little-endian
  fields, and explicit `lfence`/`mfence` ordering around avail publication and
  used consumption.
- Add a QEMU test disk (1 MiB raw image) attached as a second `-drive if=virtio`
  and select it by expected capacity rather than by assuming enumeration order.
  The host script pre-fills known sector patterns; the kernel verifies reads,
  writes a distinct signature sector, reads it back, and the script checks the
  file after QEMU exits. Report queue size, capacity, and completion status on
  COM1 and print `KATANA: VIRTIO OK` only on success.

**Reading.**

- **OASIS Virtual I/O Device (VIRTIO) Specification 1.2** — modern PCI transport
  (vendor capabilities), device status/feature negotiation, split virtqueue
  layout, memory ordering requirements, and block request format.
- **Russell, "Virtio: An I/O virtualization framework for Linux" (IBM, 2009)**
  — original motivation and design of the virtqueue split-ring interface.
- **QEMU `hw/virtio/virtio-pci.c` and `hw/block/virtio-blk.c`** — reference
  transport/device behavior and the exact IDs exposed under QEMU.
- **OSTEP, Chapter 37: Hard Disk Drives / Chapter 36: I/O Devices** — request
  setup, DMA transfer, and completion notification basics.
- **Arrakis (OSDI 2014) and Shenango (NSDI 2019)** — context for polling-based
  I/O and later notification/CPU trade-offs; not direct implementation targets.

**Gate to promote.** Promote to target 5 (interrupts/notification policy) only
after the polling read/write path is deterministic, failures reset the device,
and DMA ownership rules are checked by tests.

### 4. Explicit DMA buffer ownership

**Idea.** A deferred-free rule for device-owned physical frames: allocation
returns a lease with a physical address, length, and direction (device-read,
device-write, bidirectional); freeing requires the lease to be released or the
device/queue to be reset. Keep the lease static or count-bounded so no allocator
is added to DMA paths.

**Why Katana.** The seL4-inspired direction in the roadmap wants explicit
physical-memory authority. Even without an IOMMU, recording ownership prevents
use-after-free while a virtqueue still references a frame and gives the later
capability work a concrete object to mediate. Small checks now are cheaper than
auditing every driver after multiple transports exist.

**Concrete probes.**

- Add an ownership state to the frame allocator or a small fixed lease table;
  reject `freeFrame()` on a frame currently leased to a device and reject
  double-release.
- Test lifecycle rules: allocate/lease/map to a fake device/poll completion/
  release/free; reset path releases all queue-owned frames; failed init restores
  frames before returning an error.
- Keep the API narrow: no copy-on-write, no scatter-gather abstraction, and no
  claim of hardware isolation without an IOMMU.

**Reading.**

- **seL4 manual** — capability-shaped physical memory and explicit retyping as a
  design contrast (Katana is not implementing kernel objects yet).
- **Theseus (OSDI 2020)** — cell/state ownership boundaries and what spillage to
  avoid between a driver and allocator.
- **Limine x86-64 Keep IOMMU feature** — explains the default "IOMMUs disabled"
  assumption that makes software DMA bounds necessary here.

**Gate to promote.** Promote when a second DMA device or shared device-queue
ownership exists; revisit with an actual IOMMU/capability design then.

### 5. Device interrupts and notification policy (MSI-X, deferred completion)

**Idea.** After polling works, allocate one MSI-X vector/table entry for the
virtio-blk queue, route it to the local APIC, enable queue interrupt suppression
via avail-flags, and handle completion by top-half acknowledgement plus a
bounded deferred completion path rather than doing all work in the ISR. Then
compare interrupt, polling, and hybrid notification modes with explicit policy.

**Why Katana.** The hardware-interrupt research note already identifies device
interrupt delivery and notification policy as the next stage after poll-first
VirtIO. Current IRQ registration is a bare vector handler; MSI-X and queue
ownership make vector lifetime and EOI authority explicit. Deferring full
completion work avoids extending ISR work unboundedly and protects the
preemptive scheduler's latency invariants.

**Concrete probes.**

- Add an IRQ descriptor/vector-allocation seam before programming MSI-X; record
  owner, mask, ack/EOI, and lifetime. Mask INTx and use MSI-X only.
- Keep avail/used notification suppression flags explicit so polling and
  interrupt modes share queue setup; test a completion racing with a poll.
- Measure poll latency/completions per slice versus interrupt wakeups; add a
  minimal notification-mode knob only after both paths pass.

**Reading.**

- **PCI Express Base Specification** — MSI/MSI-X capability and table/PBA
  programming.
- **Optimizing Storage Performance with Calibrated Interrupts (OSDI 2021)** —
  software hints vs device coalescing heuristics.
- **Adios to Busy-Waiting for Microsecond-scale Memory Disaggregation
  (EuroSys 2025)** — polling vs yielding/notification tail-latency trade-off.
- The existing `docs/research/hardware-interrupts-time.md` targets 4 and 6.

**Gate to promote.** Promote only after poll-first block I/O and the IRQ
ownership seam are both implemented; keep interrupts disabled in the initial
virtio-blk milestone.

### 6. Reusable VirtIO PCI transport

**Idea.** Factor the common PCI capability discovery, status/feature
negotiation, virtqueue ring management, and completion polling out of
virtio-blk so another virtio device (for example `virtio-rng`) can reuse it.

**Why Katana.** Avoid building a one-off block driver that duplicates transport
logic when a second device arrives, but do not invent the abstraction before
virtio-blk has exercised it. A second device is also a cheap way to test
transport reuse and queue isolation.

**Concrete probes.**

- Extract transport operations behind static dispatch/structs with no heap
  allocation; keep device-specific config (sector size, capacity, request
  encoding) in the driver layer.
- Add at most one second consumer when needed and test that two devices can
  coexist with separate queues and DMA leases.

**Reading.**

- **VIRTIO Specification 1.2** — transport vs device layers and device-specific
  configuration spaces.
- **Linux `virtio_ring`/`virtio_pci_modern` sources** — a large-scale reference
  for split-ring helpers and the costs of a generic abstraction.

**Gate to promote.** Promote with the first concrete second VirtIO device;
otherwise keep the block-only code readable and small.

## Explicitly deferred

- PAT/write-combining framebuffer policy and a bitmap font/console or shell UI.
- Legacy VirtIO (I/O-port BAR) transport, PCI bridges/window allocation beyond
  scanning ECAM buses, and I/O-port configuration access.
- MSI/MSI-X, I/O APIC routing, interrupt coalescing, and deferred-work queue
  design (target 5 above).
- Virtio-net, virtio-rng, multiqueue, indirect descriptors, and scatter-gather.
- IOMMU setup/ownership, DMA address translation, and capability enforcement.
- Filesystem/partition parsing on top of the block device; this milestone stops
  at raw sector read/write and persistence proof.
