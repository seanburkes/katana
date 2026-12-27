## Hardware subsystems self-tests: Limine framebuffer, PCIe ECAM discovery,
## and poll-first modern virtio-blk over a disposable raw disk image.

import ./serial
import ./memory
import ./pci
import ./framebuffer
import ./virtio
import ./virtioblk

const
  KatanaHwTest {.intdefine.} = -1
  ExpectedTestDiskSectors = 2048'u64 # 1 MiB / 512

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc hwTestFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: HW FAIL: ")
  discard serial.writeString(reason)
  discard serial.writeString("\n")
  katanaHalt()

proc writeDec(value: uint64) =
  var digits: array[20, uint8]
  var count = 0
  var x = value
  if x == 0'u64:
    discard serial.writeByte(uint8(ord('0')))
    return
  while x > 0'u64:
    digits[count] = uint8(ord('0') + int(x mod 10'u64))
    inc count
    x = x div 10'u64
  while count > 0:
    dec count
    discard serial.writeByte(digits[count])

proc writeHex(value: uint64, digits: int) =
  const HexDigits = "0123456789abcdef"
  discard serial.writeString("0x")
  var i = digits - 1
  while i >= 0:
    let nibble = int((value shr (i * 4)) and 0xF'u64)
    discard serial.writeByte(uint8(ord(HexDigits[nibble])))
    dec i

proc testFramebuffer() =
  let err = framebufferInit()
  if err != fbOk:
    hwTestFail("framebuffer init failed")
  let info = framebufferInfo()
  discard serial.writeString("HW: fb width=")
  writeDec(info.width)
  discard serial.writeString(" height=")
  writeDec(info.height)
  discard serial.writeString(" pitch=")
  writeDec(info.pitch)
  discard serial.writeString(" bpp=")
  writeDec(uint64(info.bpp))
  discard serial.writeString(" phys=")
  writeHex(info.physicalBase, 16)
  discard serial.writeString(" va=")
  writeHex(info.baseVa, 16)
  discard serial.writeString(" shift=")
  writeDec(uint64(info.redShift))
  discard serial.writeByte(uint8(ord(',')))
  writeDec(uint64(info.greenShift))
  discard serial.writeByte(uint8(ord(',')))
  writeDec(uint64(info.blueShift))
  discard serial.writeString("\n")

  const RectX = 8'u64
  const RectY = 8'u64
  const RectSize = 16'u64
  const RectColor = 0x00FF8040'u32
  if not fillRect(RectX, RectY, RectSize, RectSize, RectColor):
    hwTestFail("framebuffer fillRect failed")
  let expected = encodePixel(RectColor)
  var y = 0'u64
  while y < RectSize:
    var x = 0'u64
    while x < RectSize:
      var raw = 0'u32
      if not readPixel(RectX + x, RectY + y, raw):
        hwTestFail("framebuffer readback out of bounds")
      if raw != expected:
        hwTestFail("framebuffer pixel readback mismatch")
      x = x + 1'u64
    y = y + 1'u64

  let lastX = info.width - 1'u64
  let lastY = info.height - 1'u64
  const EdgeColor = 0x00123456'u32
  if not putPixel(lastX, lastY, EdgeColor):
    hwTestFail("framebuffer last pixel write failed")
  var edgeRaw = 0'u32
  if not readPixel(lastX, lastY, edgeRaw):
    hwTestFail("framebuffer last pixel read failed")
  if edgeRaw != encodePixel(EdgeColor):
    hwTestFail("framebuffer last pixel mismatch")
  if putPixel(info.width, 0'u64, RectColor):
    hwTestFail("framebuffer accepted x out of bounds")
  if putPixel(0'u64, info.height, RectColor):
    hwTestFail("framebuffer accepted y out of bounds")
  if fillRect(lastX, lastY, 2'u64, 1'u64, RectColor):
    hwTestFail("framebuffer accepted rectangle past right edge")
  var ignored = 0'u32
  if readPixel(info.width, 0'u64, ignored):
    hwTestFail("framebuffer read accepted x out of bounds")

  discard serial.writeString("KATANA: FB OK\n")
  katanaHalt()

proc isVirtioBlockDevice(dev: PciDevice): bool =
  if dev.vendorId != 0x1AF4'u16:
    return false
  dev.deviceId == 0x1001'u16 or dev.deviceId == 0x1042'u16 or
    dev.classCode == 0x01'u8

proc writeDev(prefix: string, d: PciDevice) =
  discard serial.writeString(prefix)
  writeDec(uint64(d.bus))
  discard serial.writeByte(uint8(ord(':')))
  writeDec(uint64(d.dev))
  discard serial.writeByte(uint8(ord('.')))
  writeDec(uint64(d.fn))
  discard serial.writeString(" vendor=")
  writeHex(uint64(d.vendorId), 4)
  discard serial.writeString(" device=")
  writeHex(uint64(d.deviceId), 4)
  discard serial.writeString(" class=")
  writeHex(uint64(d.classCode), 2)
  discard serial.writeByte(uint8(ord('/')))
  writeHex(uint64(d.subclass), 2)
  discard serial.writeString("\n")

proc testPci() =
  if pciInit() != pcOk:
    hwTestFail("PCI ECAM init failed")
  var devices: array[MaxPciDevices, PciDevice]
  var count = 0
  var total = 0'u64
  if pciEnumerate(devices, count, total) != pcOk:
    hwTestFail("PCI enumeration failed")
  discard serial.writeString("HW: pci total=")
  writeDec(total)
  discard serial.writeString(" stored=")
  writeDec(uint64(count))
  discard serial.writeString("\n")

  var virtioIndex = -1
  for i in 0 ..< count:
    let d = devices[i]
    writeDev("HW: pci ", d)
    if virtioIndex < 0 and isVirtioBlockDevice(d):
      virtioIndex = i

  if virtioIndex < 0:
    hwTestFail("no virtio-blk device found")

  let vdev = devices[virtioIndex]
  var bars: array[6, PciBar]
  if pciProbeBars(vdev, bars) != pcOk:
    hwTestFail("PCI BAR probe failed")
  for i in 0 ..< 6:
    if bars[i].present:
      discard serial.writeString("HW: pci bar")
      writeDec(uint64(i))
      if bars[i].isIo:
        discard serial.writeString(" io ")
      else:
        discard serial.writeString(" mem ")
      writeHex(bars[i].address, 16)
      discard serial.writeString(" size=")
      writeHex(bars[i].size, 8)
      discard serial.writeString("\n")
  var caps: array[MaxPciCaps, PciCapability]
  var capCount = 0
  if pciGetCapabilities(vdev, caps, capCount) != pcOk:
    hwTestFail("PCI capability walk failed")
  for i in 0 ..< capCount:
    let c = caps[i]
    if c.capId == VirtioPciCapIdVendor:
      discard serial.writeString("HW: pci vcap type=")
      writeDec(uint64(c.cfgType))
      discard serial.writeString(" bar=")
      writeDec(uint64(c.bar))
      discard serial.writeString(" offset=")
      writeHex(uint64(c.capOffset), 8)
      discard serial.writeString(" len=")
      writeHex(uint64(c.capLength), 8)
      discard serial.writeString(" mult=")
      writeHex(uint64(c.notifyMultiplier), 8)
      discard serial.writeString("\n")

  var capacity = 0'u64
  if virtioProbeBlkCapacity(vdev, capacity) != vbOk:
    hwTestFail("virtio modern capability probe failed")
  discard serial.writeString("HW: pci virtio-capacity=")
  writeDec(capacity)
  discard serial.writeString("\n")

  var value = 0'u32
  if pciRead32(0'u8, 32'u8, 0'u8, 0'u16, value) != pcBadBdf:
    hwTestFail("PCI accepted device 32")
  if pciRead32(0'u8, 0'u8, 8'u8, 0'u16, value) != pcBadBdf:
    hwTestFail("PCI accepted function 8")
  if pciRead32(0'u8, 0'u8, 0'u8, 2'u16, value) != pcBadOffset:
    hwTestFail("PCI accepted unaligned read32 offset")
  if pciRead32(0'u8, 0'u8, 0'u8, 0x1000'u16, value) != pcBadOffset:
    hwTestFail("PCI accepted out-of-range config offset")

  discard serial.writeString("KATANA: PCI OK\n")
  katanaHalt()

proc testVirtioBlk() =
  var lease: DmaLease
  if not dmaLeaseAlloc(lease):
    hwTestFail("DMA lease allocation failed")
  if freeFrame(lease.phys):
    hwTestFail("freeFrame accepted a device-owned frame")
  if dmaLeasePublish(lease, 0'u16) != dleOk:
    hwTestFail("DMA lease publish failed")
  if dmaLeaseRelease(lease):
    hwTestFail("DMA lease released while a chain was queued")
  if dmaLeaseBeginRetire(lease) != dleOk:
    hwTestFail("DMA lease begin-retire failed")
  if dmaLeaseRelease(lease):
    hwTestFail("DMA lease released while reset was in flight")
  if dmaLeaseComplete(lease, 0'u16) != dleOk:
    hwTestFail("late DMA completion rejected while retiring")
  if dmaLeaseRelease(lease):
    hwTestFail("late completion allowed release before reset barrier")
  if dmaLeaseConfirmReset(lease) != dleOk:
    hwTestFail("DMA lease reset confirmation failed")
  if not dmaLeaseRelease(lease):
    hwTestFail("DMA lease release failed after reset barrier")
  if dmaLeaseRelease(lease):
    hwTestFail("DMA lease double release accepted")
  if not freeFrame(lease.phys):
    hwTestFail("released DMA frame could not be freed")

  var reused: DmaLease
  if not dmaLeaseAlloc(reused):
    hwTestFail("DMA lease reuse allocation failed")
  if reused.epoch == lease.epoch:
    hwTestFail("DMA lease epoch was not refreshed on reuse")
  if dmaLeasePublish(lease, 1'u16) != dleStaleEpoch:
    hwTestFail("stale DMA lease epoch was accepted")
  if not dmaLeaseRelease(reused) or not freeFrame(reused.phys):
    hwTestFail("DMA lease reuse cleanup failed")

  if pciInit() != pcOk:
    hwTestFail("PCI ECAM init failed")
  var devices: array[MaxPciDevices, PciDevice]
  var count = 0
  var total = 0'u64
  if pciEnumerate(devices, count, total) != pcOk:
    hwTestFail("PCI enumeration failed")

  var selected = -1
  for i in 0 ..< count:
    let d = devices[i]
    if not isVirtioBlockDevice(d):
      continue
    var cap = 0'u64
    let err = virtioProbeBlkCapacity(d, cap)
    if err == vbOk:
      discard serial.writeString("HW: virtio candidate ")
      writeDev("", d)
      discard serial.writeString("HW: virtio candidate capacity=")
      writeDec(cap)
      discard serial.writeString("\n")
      if cap == ExpectedTestDiskSectors:
        selected = i
        break
  if selected < 0:
    hwTestFail("no 1 MiB virtio-blk test disk found")

  # Force a partial-allocation init failure by exhausting all but three DMA
  # lease slots, then confirm the cleanup path releases what it took.
  let freeBefore = freeFrameCount()
  var held: array[MaxDmaLeases, DmaLease]
  var heldCount = 0
  while heldCount < MaxDmaLeases - 3:
    var heldLease: DmaLease
    if not dmaLeaseAlloc(heldLease):
      hwTestFail("could not pre-fill DMA lease table")
    held[heldCount] = heldLease
    inc heldCount
  var failedBlk: VirtioBlkDevice
  let failErr = virtioBlkInit(devices[selected], failedBlk)
  if failErr != vbDmaAllocFailed:
    hwTestFail("virtio-blk init did not report DMA lease exhaustion")
  if dmaLeaseCount() != heldCount:
    hwTestFail("failed virtio-blk init leaked DMA leases")
  if freeFrameCount() != freeBefore - uint64(heldCount):
    hwTestFail("failed virtio-blk init leaked physical frames")
  for i in 0 ..< heldCount:
    if not dmaLeaseRelease(held[i]) or not freeFrame(held[i].phys):
      hwTestFail("could not release pre-filled DMA leases")
  if dmaLeaseCount() != 0:
    hwTestFail("DMA lease count did not return to zero")

  var blk: VirtioBlkDevice
  let initErr = virtioBlkInit(devices[selected], blk)
  if initErr != vbOk:
    discard serial.writeString("KATANA: HW FAIL: virtio-blk init failed code=")
    writeDec(uint64(ord(initErr)))
    discard serial.writeString("\n")
    katanaHalt()
  discard serial.writeString("HW: virtio capacity=")
  writeDec(blk.capacitySectors)
  discard serial.writeString(" qsize=")
  writeDec(uint64(blk.qsize))
  discard serial.writeString("\n")
  if dmaLeaseCount() !=
      VirtioBlkQueuedAtInit + VirtioBlkLeasedAtInit:
    hwTestFail("virtio-blk did not hold the expected DMA leases")
  if dmaLeaseCountInState(dlsQueued) != VirtioBlkQueuedAtInit or
      dmaLeaseCountInState(dlsLeased) != VirtioBlkLeasedAtInit:
    hwTestFail("virtio-blk lease authority state mismatch after init")

  var sector0: array[VirtioSectorSize, uint8]
  var sector7: array[VirtioSectorSize, uint8]
  var readErr = virtioBlkReadSector(blk, 0'u64, addr sector0[0])
  if readErr != vbOk:
    hwTestFail("virtio-blk sector 0 read failed")
  for i in 0 ..< VirtioSectorSize:
    if sector0[i] != 0xA5'u8:
      hwTestFail("virtio-blk sector 0 pattern mismatch")
  if dmaLeaseCountInState(dlsQueued) != VirtioBlkQueuedAtInit or
      dmaLeaseCountInState(dlsLeased) != VirtioBlkLeasedAtInit:
    hwTestFail("virtio-blk lease authority state mismatch after read")
  readErr = virtioBlkReadSector(blk, 7'u64, addr sector7[0])
  if readErr != vbOk:
    hwTestFail("virtio-blk sector 7 read failed")
  for i in 0 ..< VirtioSectorSize:
    if sector7[i] != 0x5A'u8:
      hwTestFail("virtio-blk sector 7 pattern mismatch")

  var signature: array[VirtioSectorSize, uint8]
  const Magic = "KATANA-VIRTIO-01"
  for i in 0 ..< Magic.len:
    signature[i] = uint8(ord(Magic[i]))
  for i in Magic.len ..< VirtioSectorSize:
    signature[i] = uint8((i * 13 + 7) and 0xFF)
  let writeErr = virtioBlkWriteSector(blk, 1'u64, addr signature[0])
  if writeErr != vbOk:
    hwTestFail("virtio-blk sector 1 write failed")

  var verify: array[VirtioSectorSize, uint8]
  readErr = virtioBlkReadSector(blk, 1'u64, addr verify[0])
  if readErr != vbOk:
    hwTestFail("virtio-blk sector 1 readback failed")
  for i in 0 ..< VirtioSectorSize:
    if verify[i] != signature[i]:
      hwTestFail("virtio-blk sector 1 readback mismatch")
  if dmaLeaseCountInState(dlsQueued) != VirtioBlkQueuedAtInit or
      dmaLeaseCountInState(dlsLeased) != VirtioBlkLeasedAtInit:
    hwTestFail("virtio-blk lease authority state mismatch after write")

  readErr = virtioBlkReadSector(blk, 0'u64, addr sector0[0])
  if readErr != vbOk:
    hwTestFail("virtio-blk sector 0 second read failed")
  for i in 0 ..< VirtioSectorSize:
    if sector0[i] != 0xA5'u8:
      hwTestFail("virtio-blk sector 0 changed after write")

  discard serial.writeString("HW: virtio usedLen=")
  writeDec(uint64(blk.lastUsedLen))
  discard serial.writeString("\n")
  virtioBlkShutdown(blk)
  if dmaLeaseCount() != 0 or dmaLeaseCountInState(dlsQueued) != 0 or
      dmaLeaseCountInState(dlsRetiring) != 0:
    hwTestFail("virtio-blk shutdown leaked DMA leases")
  discard serial.writeString("KATANA: VIRTIO OK\n")
  katanaHalt()

proc hwTestVariant*(): int =
  when KatanaHwTest >= 0:
    KatanaHwTest
  else:
    -1

proc runHwTest*(which: int) =
  case which
  of 0:
    testFramebuffer()
  of 1:
    testPci()
  of 2:
    testVirtioBlk()
  else:
    hwTestFail("bad hardware test variant")
