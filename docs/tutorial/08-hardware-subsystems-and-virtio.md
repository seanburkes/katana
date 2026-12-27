# 08 — Hardware subsystems: framebuffer, PCIe ECAM, and virtio-blk

## The question

Up to this milestone, Katana has been talking only to things the CPU and
firmware hand it directly: COM1 at `0x3F8`, the Local APIC at `0xFEE00000`, the
ACPI tables Limine points at, and RAM behind the HHDM. Every device was either
polled through a fixed port or known by a fixed physical address.

Real devices do not arrive that way. A machine tells you what it has through a
set of tables and config spaces, and a device asks you for three things:

1. **A mapping.** Its registers are not RAM, and the cache policy you choose
   for that mapping is part of the driver contract.
2. **An address space view.** A PCIe device is found by walking a memory-mapped
   configuration space specified by ACPI, and its BARs are physical addresses
   that are not usable RAM.
3. **DMA memory it can trust.** A block device reads and writes memory by
   physical address, asynchronously, while the CPU is doing something else (or
   in this milestone, while the CPU spins waiting for it).

This milestone brings up three devices in order, without interrupts:

- the **Limine framebuffer**, which turns firmware metadata into an explicitly
  mapped 32bpp pixel surface;
- **PCIe ECAM**, which finds devices through MCFG and maps a VirtIO device's
  modern capabilities and BARs; and
- a **poll-first modern VirtIO 1.x block device**, which runs a read/write
  request ring with explicit DMA frame ownership.

Normal boot still prints one `KATANA: BOOT OK`, enters the tickless idle loop,
and does not draw or probe anything new. Each subsystem is exercised by a
compile-time self-test variant (`KatanaHwTest`) so the milestone can prove
bring-up before any normal-boot policy decides to use the devices.

## The new modules at a glance

```
src/boot/limine.nim   + framebuffer request, response structs, pointers
src/framebuffer.nim     framebuffer validation, MMIO map, 32bpp pixel surface
src/acpi.nim          + MCFG validation and McfgInfo (beside MADT)
src/pci.nim             ECAM mapping, config access, BAR probe, capabilities
src/virtio.nim          modern VirtIO PCI capability discovery and BAR maps
src/virtioblk.nim       static split virtqueue, DMA frames, block requests
src/memory.nim        + DMA lease table and freeFrame refusal for leased frames
src/boot/mem.S          freestanding memcpy/memset emitted by aggregate copies
src/hwtest.nim          variants 0 (framebuffer), 1 (PCIe), 2 (virtio-blk)
```

The symbols are ordinary static kernel code, for example:

```text
ffffffff800076c0 t framebufferInit__framebuffer_u85
ffffffff80001f70 t parseMcfg__acpi_u223
ffffffff8000d480 t pciInit__pci_u72
ffffffff800141e0 t virtioBlkInit__virtioblk_u134
ffffffff8000b290 t dmaLeaseAlloc__memory_u415
```

## Framebuffer: metadata is not a mapping

The first device is unusual because the bootloader has already been using it.
Limine base revision 6 maps framebuffer regions through the HHDM with
write-combining caching, and the framebuffer feature returns a pointer to the
screen. The trap is that Katana replaces the bootloader's page tables in
`pagingInit()`: `src/memory.nim`'s `isHhdmMappingType()` deliberately excludes
`MemmapFramebuffer` (type 7), because a driver that is going to touch the
scanout should choose its cache policy explicitly. So after `pagingInit()`,
the Limine framebuffer address is no longer mapped in our page tables.

`src/framebuffer.nim` treats the response like any other untrusted bootloader
input:

1. Check the response pointer and the framebuffer-pointer array are inside
   HHDM-mapped Limine memory using `isHhdmPointerMapped()`.
2. Validate the mode: non-zero width and height within a bound, a pitch that
   is at least `width * 4` and 4-byte aligned, no multiplication overflow, RGB
   memory model, 32bpp, and three 8-bit channel masks that do not overlap.
3. Convert the Limine HHDM pointer to a physical address by subtracting
   `hhdmOffset()`, require page alignment, and cross-check the range against a
   type-7 memory-map entry. The protocol says the framebuffer feature is
   authoritative and the memory map is illustrative, so the entry is a sanity
   check, not the source of the address.
4. Map the scanout at a fixed kernel VA (`FramebufferVa = 0x5000000000`) with
   `mapMmioRange()`. That maps it uncacheable (`PWT`/`PCD` bits) and rejects
   usable RAM. The translated mapping is now owned by our page tables.

The pixel helpers encode color through the channel shifts and use the pitch for
row stride:

```text
FramebufferVa + y * pitch + x * 4
pixel = (r << redShift) | (g << greenShift) | (b << blueShift)
```

The observed QEMU/OVMF boot gives:

```text
KATANA: BOOT OK
HW: fb width=1280 height=800 pitch=5120 bpp=32 phys=0x0000000080000000 va=0x0000005000000000 shift=16,8,0
KATANA: FB OK
```

The self-test fills a 16x16 rectangle at `(8, 8)` with `0x00FF8040`, reads every
pixel back through the mapping, writes and reads the last pixel on the screen,
and checks that x/y out-of-bounds and a rectangle crossing the right edge are
refused.

Two things are deliberately plain here. First, the mapping is uncacheable, not
write-combining: correctness does not depend on PAT tricks, and a full-screen
console is not in this milestone. Limine's boot tables used write-combining
(`PAT[5]`), so adding a `cpWriteCombining` policy and a kernel VA allocator is
a natural follow-up when drawing becomes performance-sensitive. Second, only
32bpp RGB is accepted; anything else fails with an explicit error instead of
falling back to a guessed layout.

## PCIe ECAM: finding devices before naming them

PCI configuration space is a 4 KiB window per function. In the ECAM model, the
window is memory-mapped inside an allocation described by the ACPI MCFG table:

```text
XSDT/RSDT -> MCFG table
               |
               +-- allocation: base 0xB0000000, buses 0..255
                              256 buses * 1 MiB per bus = 0x10000000 bytes
config address = base + (bus - startBus) << 20
                      + dev << 15 + fn << 12 + offset
```

`src/acpi.nim` extends the existing validated XSDT/RSDT walk to find a unique
MCFG table and parse each 16-byte allocation entry: base address, segment
group, start bus, end bus. Alignment, bounds, bus inversion, and overflow are
checked; a malformed MCFG fails boot through the existing ACPI path. The
synthetic ACPI self-test now builds valid and malformed MCFG tables too,
including duplicate MCFG detection and an inverted bus range.

`src/pci.nim` maps one MCFG allocation (the segment-0 allocation containing bus
0) at `EcamVa = 0x5100000000` uncacheable. Every config access passes through
one bounds check: bus inside the MCFG range, device `< 32`, function `< 8`,
offset aligned to the access size, and `offset + size <= 0x1000`. Range errors
return `pcBadBdf` or `pcBadOffset` before any MMIO is touched.

The self-test enumerates every function, skips vendor `0xFFFF`, and prints the
observed QEMU `q35` devices:

```text
KATANA: BOOT OK
HW: pci total=7 stored=7
HW: pci 0:0.0 vendor=0x8086 device=0x29c0 class=0x06/0x00
HW: pci 0:1.0 vendor=0x1234 device=0x1111 class=0x03/0x00
HW: pci 0:2.0 vendor=0x8086 device=0x10d3 class=0x02/0x00
HW: pci 0:3.0 vendor=0x1af4 device=0x1001 class=0x01/0x00
HW: pci 0:31.0 vendor=0x8086 device=0x2918 class=0x06/0x01
HW: pci 0:31.2 vendor=0x8086 device=0x2922 class=0x01/0x06
HW: pci 0:31.3 vendor=0x8086 device=0x2930 class=0x0c/0x05
```

That list includes the VGA adapter at `0:1.0`, the e1000 NIC at `0:2.0`, and
the transitional VirtIO block device at `0:3.0` (`0x1af4/0x1001`, class
`0x01/0x00`). Nothing is hardcoded to that BDF; the test finds the device by
vendor/class.

For a matched device, `pciProbeBars()` temporarily disables I/O, memory, and
bus-mastering in the command register, writes all-ones to each BAR, reads the
size mask, and restores the original values and command. The observed VirtIO
BARs are worth looking at:

```text
HW: pci bar0 io 0x0000000000006000 size=0x00000080
HW: pci bar1 mem 0x0000000081085000 size=0x00001000
HW: pci bar4 mem 0x0000008000000000 size=0x00004000
```

`bar0` is the legacy I/O BAR, `bar1` is the MSI-X table, and `bar4` is a 64-bit
memory BAR above 4 GiB. The modern transport lives in `bar4`. The capability
walker follows the status-register capability-list bit with a bounded chain
and loop detection; for vendor capability `0x09` it decodes the VirtIO fields:

```text
type 1 common_cfg  bar 4 offset 0x00000000 len 0x1000
type 2 notify_cfg  bar 4 offset 0x00003000 len 0x1000 mult=4
type 3 isr_cfg     bar 4 offset 0x00001000 len 0x1000
type 4 device_cfg  bar 4 offset 0x00002000 len 0x1000
type 5 pci_cfg     bar 0 offset 0 len 0 (ignored)
```

The PCI self-test also probes the modern transport's capacity (`131072` sectors
for the 64 MiB boot image) and rejects device 32, function 8, an unaligned
`read32` offset, and an offset past the 4 KiB window.

## VirtIO: rings, leases, and polling

### Modern PCI, one static queue

`src/virtio.nim` requires the modern transport: the four vendor capabilities
(common, notify, ISR, device) and `VIRTIO_F_VERSION_1` (overall feature bit 32,
i.e. bit 0 of feature-select word 1). Legacy I/O-port transport is rejected
with an error. BARs needed by capabilities are mapped once at fixed VAs
(`0x5200000000 + bar * 0x1000000`) through `mapMmioRange()`; the original PCI
command register is saved so shutdown can restore it.

`src/virtioblk.nim` follows the standard device status sequence:

```text
status = 0                     reset
status = ACK | DRIVER          driver present
negotiate VERSION_1            device_feature/guest_feature word 1 bit 0
queue_select = 0               one queue
queue_size = min(8, max)       observed max is large enough, qsize = 8
queue_msix_vector = 0xffff     no vector
queue_desc/avail/used = frames modern addresses, not a PFN
queue_enable = 1
status = ACK | DRIVER | FEATURES_OK   verify it sticks
enable PCI bus master         only now, when the device is claimed
status |= DRIVER_OK           after FEATURES_OK verification
```

The driver deliberately uses a small queue (`qsize = 8`) and one frame per
ring. A split virtqueue at `qsize = 8` fits comfortably in a 4 KiB page:

```text
+----------------------+  descriptor table: 8 * 16 bytes
| addr u64 | len u32 | flags u16 | next u16 |
+----------------------+
+----------------------+  available ring: flags u16, idx u16, ring[8] u16
+----------------------+
+----------------------+  used ring: flags u16, idx u16, used_elem[8] {id u32, len u32}
+----------------------+
```

A request uses a descriptor chain of three entries: a 16-byte block header
(device-readable), a 512-byte sector buffer (device-writable for reads,
device-readable for writes), and a one-byte status (device-writable). The
header/status frame and the data frame are separate leased frames. The
device-consumable status starts at `0xFF`; any device status other than `0`
maps to an explicit error (`vbDeviceIoError`, `vbDeviceUnsupported`, or
`vbDeviceError`).

### DMA frames are leased, not just allocated

The milestone also makes physical ownership visible at the allocator boundary.
`src/memory.nim` adds a fixed table of 64 DMA leases:

- `dmaLeaseAlloc(outPhys)` allocates and zeroes a frame, then records it as
  device-owned.
- `freeFrame(phys)` refuses to free a frame that is still leased.
- `dmaLeaseRelease(phys)` drops device ownership (and rejects a second
  release); the caller still has to `freeFrame()` when it is safe.

The self-test exercises the exact refusal sequence: lease, `freeFrame()` must
fail, release, double release must fail, then `freeFrame()` succeeds. It also
pre-fills all but three lease slots and calls `virtioBlkInit()` on the test
disk: the driver allocates three frames, hits lease exhaustion on the fourth,
and its failure path must return `vbDmaAllocFailed` with the lease and free
frame counts restored. On a successful run, `virtioBlkShutdown()` resets the
device (status `0`) before releasing and freeing its five frames, and the test
checks `dmaLeaseCount() == 0`, so the device is no longer allowed to DMA when
ownership returns to the kernel. There is no IOMMU enabled: this is software
discipline, not hardware enforcement.

### Polling and ordering

No interrupt vector is allocated and no INTx/MSI-X interrupt is enabled. The
CPU publishes the descriptor chain and avail entry, then does a release store
to `avail.idx`, then writes the queue index to the notify register. Completion
is observed by spinning on an acquire load of `used.idx` with a bounded spin
count, then reading the used element (`id` and `len`). In the observed run, a
read request returns `used.len = 513` (512 data bytes plus the 1-byte status),
and a write returns `1` (status only). The test also checks the descriptor id
is 0 and the status byte is `0`.

The helper assembly in `src/boot/apic.S` adds byte/word MMIO accessors,
`lfence`/`mfence` wrappers, and 16-bit acquire/release helpers beside the
existing 32-bit queue helpers. The driver does not claim these are enough for
an SMP queue protocol; the ring has one producer and one consumer, one request
at a time, and the CPU polls synchronously.

### The test disk and observed result

QEMU already attaches the 64 MiB boot image as a VirtIO block device. The test
script adds a second, disposable 1 MiB raw disk as another `-drive if=virtio`:

```text
0:3.0  virtio-blk  capacity 131072 sectors  (boot image)
0:4.0  virtio-blk  capacity   2048 sectors  (1 MiB test disk)
```

The driver selects the test disk by expected capacity (`2048`) rather than by
enumeration order. The host pre-fills sector 0 with `0xA5`, sector 7 with
`0x5A`, and the rest with zeros. The kernel verifies both known sectors,
writes sector 1 with the ASCII signature `KATANA-VIRTIO-01` plus a byte
pattern, reads it back, and re-reads sector 0. The observed serial output is:

```text
KATANA: BOOT OK
HW: virtio candidate 0:3.0 vendor=0x1af4 device=0x1001 class=0x01/0x00
HW: virtio candidate capacity=131072
HW: virtio candidate 0:4.0 vendor=0x1af4 device=0x1001 class=0x01/0x00
HW: virtio candidate capacity=2048
HW: virtio capacity=2048 qsize=8
HW: virtio usedLen=513
KATANA: VIRTIO OK
```

After QEMU is terminated, `tools/boot/test-hw.sh` checks the host file itself:
sector 1 must contain the signature and pattern, and sectors 0 and 7 must
still hold `0xA5` and `0x5A`. That is the proof the write reached the backing
image, not just the device's in-memory queue.

## Running the milestone

```sh
just check
just test-hw
just test-all
```

Observed results on the reference host (QEMU 11.2.0, OVMF, Limine 12.12.0):

```text
$ just check
...
all checks passed in 197 ms
smoke: KATANA: BOOT OK (once) from build/serial-smoke.bin in 2050 ms
check: build 2629 ms, elf 204 ms, boot 2063 ms, total 4896 ms

$ just test-hw
  ok    framebuffer: KATANA: FB OK (once) from build/serial-hw-0.bin
  ok    pci: KATANA: PCI OK (once) from build/serial-hw-1.bin
  ok    virtio-blk: KATANA: VIRTIO OK (once) from build/serial-hw-2.bin
hw: all devices passed
```

`just test-all` runs every existing `test-*.sh` suite, including `test-hw`;
all prior suites remained green.

## Deliberately not verified

- A physical machine, a non-QEMU display adapter, or a 24bpp/other-pixel-format
  framebuffer. Only QEMU `q35`/OVMF's 1280x800 32bpp mode was observed.
- Write-combining framebuffer performance or PAT setup; the mapping is
  uncacheable in this milestone.
- Real hard-disk flush/power-loss semantics. The test proves a completed
  virtio-blk write is visible in the host file after QEMU exits; it does not
  issue a flush request or test crash consistency.
- Legacy VirtIO I/O-port transport, MSI-X/MSI interrupts, multiple queues,
  indirect descriptors, scatter-gather, bridges beyond the MCFG bus scan, and
  IOMMU DMA isolation.
- Any filesystem or partition interpretation; the test uses raw 512-byte
  sectors.
- Runtime normal-boot use of these devices. No graphical console prints, and
  normal boot performs no device initialization or drawing.

## Summary

1. `src/framebuffer.nim` validates Limine's framebuffer response, recovers the
   physical scanout from the HHDM pointer, and maps it explicitly through
   `mapMmioRange()` as a bounded 32bpp RGB pixel surface.
2. `src/acpi.nim` + `src/pci.nim` validate MCFG, map ECAM uncacheable, and
   provide bounds-checked config access, BAR probing, and capability walking.
3. `src/virtio.nim` + `src/virtioblk.nim` discover modern VirtIO PCI
   capabilities, negotiate `VIRTIO_F_VERSION_1`, and complete polled read/write
   requests using leased DMA frames and one static split virtqueue.
4. `src/memory.nim` enforces device ownership of leased frames, and
   `just test-hw` proves framebuffer readback, device discovery, sector
   persistence, lease refusal, failed-init cleanup, and shutdown cleanup before
   all prior suites stay green.

## Things to try

- Change the framebuffer self-test to draw a larger gradient and inspect it
  with a QEMU monitor `screendump`. Does the pixel layout match the masks and
  pitch you read from Limine?
- Make `virtioBlkReadSector()` skip the acquire load on `used.idx` and use a
  plain cached load; explain why this still works on x86-64 but would need
  care on a weakly ordered architecture.
- Set `qsize` to 4 and submit two requests back-to-back without waiting for
  the first completion. What bookkeeping does the ring need before it is
  correct with more than one in-flight request?
- Free one of the virtio-blk ring frames before `virtioBlkShutdown()` resets
  the device. Where does the DMA lease refusal happen, and what would a real
  IOMMU add on top of that software check?
- Move the framebuffer initialization from the self-test into normal boot
  behind a "no framebuffer" fallback. What should `BOOT OK` mean on a machine
  without a Limine framebuffer response?
