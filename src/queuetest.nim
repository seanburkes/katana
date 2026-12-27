## Deterministic queue/slot model tests and live multi-inflight virtio-blk
## tests.
##
## Variant 0 exercises the pure vqmodel ring/slot/handle rules. Variant 1 runs
## live multi-sector I/O, four in-flight chains, ring wraparound, flush,
## stalled-completion timeout/reset recovery, and repeated shutdown against a
## disposable 1 MiB disk.

import ./exceptions
import ./apic
import ./pci
import ./memory
import ./virtioblk
import ./vqmodel
import ./serial

const
  KatanaQueueTest {.intdefine.} = -1
  ExpectedTestDiskSectors = 2048'u64
  VirtioSectorSize = 512
  MaxRequestBytes = 8 * 512

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc queueTestFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: QUEUE FAIL: ")
  discard serial.writeString(reason)
  discard serial.writeString("\n")
  katanaHalt()

template require(cond: untyped, reason: string) =
  if not cond:
    queueTestFail(reason)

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

var
  workBuf: array[MaxRequestBytes, uint8]
  verifyBuf: array[MaxRequestBytes, uint8]
  sector0: array[VirtioSectorSize, uint8]
  sector7: array[VirtioSectorSize, uint8]

proc testSlotModel() =
  var t: VqTable
  require(vqActiveCount(t) == 0 and vqOccupiedCount(t) == 0,
    "new slot table was not empty")
  var handles: array[VqMaxInflight, VqHandle]
  for i in 0 ..< VqMaxInflight:
    require(vqAllocSlot(t, handles[i]), "slot allocation failed")
    require(int(handles[i].slot) == i,
      "slot allocation did not return the expected slot")
  require(vqActiveCount(t) == VqMaxInflight and
    vqOccupiedCount(t) == VqMaxInflight, "slot counts mismatch after fill")
  var extra: VqHandle
  require(not vqAllocSlot(t, extra), "accepted an extra in-flight slot")
  require(vqHandleValid(t, handles[0]) and vqHandleActive(t, handles[0]),
    "allocated handle was invalid")

  var staleGen = handles[0]
  staleGen.generation = staleGen.generation + 1'u16
  require(not vqHandleValid(t, staleGen),
    "mismatched handle generation was accepted")
  require(vqCompleteSlot(t, handles[0]), "slot completion failed")
  require(not vqHandleActive(t, handles[0]) and
    vqHandleCompleted(t, handles[0]), "completion state mismatch")
  require(not vqCompleteSlot(t, handles[0]),
    "double slot completion was accepted")
  require(not vqReleaseSlot(t, handles[1]),
    "released an active slot")
  require(vqReleaseSlot(t, handles[0]), "completed slot release failed")
  require(not vqHandleValid(t, handles[0]),
    "released handle remained valid")
  require(not vqReleaseSlot(t, handles[0]),
    "double slot release was accepted")

  var reused: VqHandle
  require(vqAllocSlot(t, reused), "slot reuse allocation failed")
  require(reused.slot == handles[0].slot and
    reused.generation != handles[0].generation,
    "reused slot did not refresh its generation")
  require(not vqHandleValid(t, handles[0]),
    "stale handle was accepted after slot reuse")
  require(vqHandleActive(t, reused), "reused handle was invalid")

  require(vqNextGeneration(0xFFFF'u16) == 1'u16 and
    vqNextGeneration(0'u16) == 1'u16, "generation wrap mismatch")
  var wrapTable = VqTable()
  wrapTable.nextGeneration = 0'u16
  var wrapHandle: VqHandle
  require(vqAllocSlot(wrapTable, wrapHandle) and
    wrapHandle.generation == 1'u16, "zero generation was not normalized")

  t.vqClearTable()
  require(vqActiveCount(t) == 0 and vqOccupiedCount(t) == 0 and
    not vqHandleValid(t, reused), "clear table left state behind")

proc testRingModel() =
  require(vqRingSlot(0'u16, 16'u16) == 0'u16 and
    vqRingSlot(15'u16, 16'u16) == 15'u16 and
    vqRingSlot(16'u16, 16'u16) == 0'u16 and
    vqRingSlot(17'u16, 16'u16) == 1'u16 and
    vqRingSlot(0xFFFF'u16, 16'u16) == 15'u16, "ring slot masking mismatch")
  require(vqNextIndex(0'u16) == 1'u16 and
    vqNextIndex(0xFFFF'u16) == 0'u16, "ring index wrap mismatch")
  for i in 0 ..< 20:
    require(vqRingSlot(uint16(i), VqMaxQueueSize) == uint16(i mod 16),
      "ring wrap sequence mismatch")

  var outSlot = -1
  for slot in 0 ..< VqMaxInflight:
    let head = vqChainHead(slot)
    require(head == uint16(slot * 3), "descriptor chain head mismatch")
    require(vqChainSlotFromUsedId(uint32(head), VqMaxQueueSize, outSlot) and
      outSlot == slot, "valid used id did not map back to its slot")
  require(not vqChainSlotFromUsedId(1'u32, VqMaxQueueSize, outSlot),
    "unaligned used id was accepted")
  require(not vqChainSlotFromUsedId(12'u32, VqMaxQueueSize, outSlot),
    "out-of-range chain slot was accepted")
  require(not vqChainSlotFromUsedId(15'u32, VqMaxQueueSize, outSlot),
    "truncated descriptor chain was accepted")
  require(not vqChainSlotFromUsedId(0x10000'u32, VqMaxQueueSize, outSlot),
    "used id above 16 bits was accepted")
  require(not vqChainSlotFromUsedId(9'u32, 8'u16, outSlot),
    "chain beyond a smaller queue was accepted")

  require(vqSectorSpanValid(0'u64, 8'u32, 2048'u64),
    "valid 8-sector span was rejected")
  require(not vqSectorSpanValid(0'u64, 0'u32, 2048'u64),
    "zero-sector span was accepted")
  require(not vqSectorSpanValid(0'u64, 9'u32, 2048'u64),
    "oversized span was accepted")
  require(not vqSectorSpanValid(2048'u64, 1'u32, 2048'u64),
    "span starting at capacity was accepted")
  require(vqSectorSpanValid(2040'u64, 8'u32, 2048'u64),
    "span ending at capacity was rejected")
  require(not vqSectorSpanValid(2041'u64, 8'u32, 2048'u64),
    "span crossing capacity was accepted")

proc testModel() =
  testSlotModel()
  testRingModel()
  discard serial.writeString("QUEUE: model ok\n")

proc fillPattern(buf: pointer, bytes, seed: int) =
  let p = cast[ptr UncheckedArray[uint8]](buf)
  for i in 0 ..< bytes:
    p[i] = uint8((i * 13 + seed * 29 + 7) and 0xFF)

proc checkPattern(buf: pointer, bytes, seed: int, reason: string) =
  let p = cast[ptr UncheckedArray[uint8]](buf)
  for i in 0 ..< bytes:
    if p[i] != uint8((i * 13 + seed * 29 + 7) and 0xFF):
      queueTestFail(reason)

proc checkFill(buf: pointer, value: uint8, reason: string) =
  let p = cast[ptr UncheckedArray[uint8]](buf)
  for i in 0 ..< VirtioSectorSize:
    if p[i] != value:
      queueTestFail(reason)

proc makeMagicSector(buf: pointer, magic: string) =
  let p = cast[ptr UncheckedArray[uint8]](buf)
  for i in 0 ..< VirtioSectorSize:
    p[i] = uint8((i * 19 + 9) and 0xFF)
  for i in 0 ..< magic.len:
    p[i] = uint8(ord(magic[i]))

proc checkMagicSector(buf: pointer, magic: string, reason: string) =
  let p = cast[ptr UncheckedArray[uint8]](buf)
  for i in 0 ..< magic.len:
    if p[i] != uint8(ord(magic[i])):
      queueTestFail(reason)
  for i in magic.len ..< VirtioSectorSize:
    if p[i] != uint8((i * 19 + 9) and 0xFF):
      queueTestFail(reason)

proc checkSettledLeases(reason: string) =
  require(dmaLeaseCountInState(dlsQueued) == VirtioBlkQueuedAtInit and
    dmaLeaseCountInState(dlsLeased) == VirtioBlkLeasedAtInit and
    dmaLeaseCountInState(dlsRetiring) == 0 and
    dmaLeaseCount() == VirtioBlkQueuedAtInit + VirtioBlkLeasedAtInit,
    reason)

proc isVirtioBlockDevice(dev: PciDevice): bool =
  if dev.vendorId != 0x1AF4'u16:
    return false
  dev.deviceId == 0x1001'u16 or dev.deviceId == 0x1042'u16 or
    dev.classCode == 0x01'u8

proc runLiveQueueTest(dev: PciDevice) =
  var blk: VirtioBlkDevice
  require(virtioBlkInit(dev, blk) == vbOk, "queue init failed")
  require(blk.ready and blk.qsize == VirtioBlkMaxQueueSize,
    "queue did not come up with 16 descriptors")
  require(blk.mode == vbmPoll and not blk.irqOwned and not blk.msix.mapped,
    "poll queue claimed IRQ or MSI-X state")
  checkSettledLeases("lease mismatch after init")
  require(virtioBlkInflightCount(blk) == 0 and
    virtioBlkOccupiedCount(blk) == 0, "new queue had occupied slots")

  # Multi-sector chained request (8 sectors inside one 4 KiB data frame).
  fillPattern(addr workBuf[0], MaxRequestBytes, 3)
  require(virtioBlkWrite(blk, 16'u64, VirtioBlkMaxRequestSectors,
    addr workBuf[0]) == vbOk, "multi-sector write failed")
  fillPattern(addr verifyBuf[0], MaxRequestBytes, 9)
  require(virtioBlkRead(blk, 16'u64, VirtioBlkMaxRequestSectors,
    addr verifyBuf[0]) == vbOk, "multi-sector read failed")
  checkPattern(addr verifyBuf[0], MaxRequestBytes, 3,
    "multi-sector readback mismatch")
  checkSettledLeases("lease mismatch after multi-sector I/O")

  require(virtioBlkRead(blk, 16'u64, 0'u32, addr verifyBuf[0]) == vbOutOfRange,
    "zero-sector read was accepted")
  require(virtioBlkRead(blk, 16'u64, 9'u32, addr verifyBuf[0]) == vbOutOfRange,
    "oversized sector count was accepted")
  require(virtioBlkRead(blk, 2041'u64, 8'u32, addr verifyBuf[0]) ==
    vbOutOfRange, "read crossing capacity was accepted")
  require(virtioBlkWrite(blk, 2048'u64, 1'u32, addr workBuf[0]) ==
    vbOutOfRange, "write at capacity was accepted")
  require(virtioBlkRead(blk, 0'u64, 1'u32, nil) == vbBadRequest,
    "nil read buffer was accepted")
  require(virtioBlkOccupiedCount(blk) == 0,
    "rejected request left an occupied slot")
  checkSettledLeases("rejected request leaked leases")

  require(virtioBlkReadSector(blk, 0'u64, addr sector0[0]) == vbOk,
    "single-sector sector 0 read failed")
  checkFill(addr sector0[0], 0xA5'u8, "sector 0 pattern mismatch")
  require(virtioBlkReadSector(blk, 7'u64, addr sector7[0]) == vbOk,
    "single-sector sector 7 read failed")
  checkFill(addr sector7[0], 0x5A'u8, "sector 7 pattern mismatch")

  # Four simultaneous in-flight chains.
  var handles: array[VirtioBlkMaxInflight, VirtioBlkHandle]
  require(virtioBlkSubmitRead(blk, 0'u64, 1'u32, handles[0]) == vbOk,
    "inflight submit 0 failed")
  require(virtioBlkSubmitRead(blk, 7'u64, 1'u32, handles[1]) == vbOk,
    "inflight submit 1 failed")
  require(virtioBlkSubmitRead(blk, 16'u64, VirtioBlkMaxRequestSectors,
    handles[2]) == vbOk, "inflight submit 2 failed")
  require(virtioBlkSubmitRead(blk, 16'u64, 1'u32, handles[3]) == vbOk,
    "inflight submit 3 failed")
  require(virtioBlkInflightCount(blk) == VirtioBlkMaxInflight and
    blk.maxInflightSeen == VirtioBlkMaxInflight and
    virtioBlkOccupiedCount(blk) == VirtioBlkMaxInflight,
    "in-flight tracking mismatch")
  require(dmaLeaseCountInState(dlsQueued) ==
    VirtioBlkQueuedAtInit + 2 * VirtioBlkMaxInflight and
    dmaLeaseCountInState(dlsLeased) == 0,
    "in-flight chains did not queue all their frames")
  var busyHandle: VirtioBlkHandle
  require(virtioBlkSubmitRead(blk, 0'u64, 1'u32, busyHandle) == vbBusy,
    "accepted a fifth in-flight chain")

  require(virtioBlkWaitHandle(blk, handles[0]) == vbOk,
    "inflight wait 0 failed")
  require(virtioBlkWaitHandle(blk, handles[1]) == vbOk,
    "inflight wait 1 failed")
  require(virtioBlkWaitHandle(blk, handles[2]) == vbOk,
    "inflight wait 2 failed")
  require(virtioBlkWaitHandle(blk, handles[3]) == vbOk,
    "inflight wait 3 failed")

  var buf0, buf1, buf3: array[VirtioSectorSize, uint8]
  require(virtioBlkCopyReadData(blk, handles[0], addr buf0[0]) == vbOk,
    "inflight copy 0 failed")
  checkFill(addr buf0[0], 0xA5'u8, "inflight sector 0 mismatch")
  require(virtioBlkCopyReadData(blk, handles[1], addr buf1[0]) == vbOk,
    "inflight copy 1 failed")
  checkFill(addr buf1[0], 0x5A'u8, "inflight sector 7 mismatch")
  require(virtioBlkCopyReadData(blk, handles[2], addr verifyBuf[0]) == vbOk,
    "inflight copy 2 failed")
  checkPattern(addr verifyBuf[0], MaxRequestBytes, 3,
    "inflight multi-sector mismatch")
  require(virtioBlkCopyReadData(blk, handles[3], addr buf3[0]) == vbOk,
    "inflight copy 3 failed")
  for i in 0 ..< VirtioSectorSize:
    require(buf3[i] == verifyBuf[i],
      "inflight single-sector copy mismatch")

  require(blk.usedTraceCount >= 4'u64 and blk.completedTotal >= 4'u64,
    "used-ring trace did not record completions")
  var seenSlots: array[VirtioBlkMaxInflight, bool]
  for i in 0 ..< 4:
    let idx = int((blk.usedTraceCount - 4'u64 + uint64(i)) mod 16'u64)
    let usedId = blk.usedIdTrace[idx]
    var slot = -1
    require(vqChainSlotFromUsedId(usedId, blk.qsize, slot),
      "used trace held an invalid chain head")
    require(not seenSlots[slot], "used trace repeated a chain slot")
    seenSlots[slot] = true
  for slot in 0 ..< VirtioBlkMaxInflight:
    require(seenSlots[slot], "used trace missed a chain slot")

  for i in 0 ..< VirtioBlkMaxInflight:
    require(virtioBlkReleaseHandle(blk, handles[i]) == vbOk,
      "inflight handle release failed")
  require(virtioBlkOccupiedCount(blk) == 0,
    "released handles left occupied slots")
  checkSettledLeases("lease mismatch after inflight completions")

  # Ring/slot wraparound: more requests than queue entries.
  let beforeAvail = blk.availIdx
  let beforeUsed = blk.lastUsedIdx
  for i in 0 ..< 20:
    require(virtioBlkReadSector(blk, 0'u64, addr sector0[0]) == vbOk,
      "wrap read failed")
    checkFill(addr sector0[0], 0xA5'u8, "wrap read pattern mismatch")
  require(blk.availIdx == uint16(beforeAvail + 20'u16),
    "avail index did not advance across queue wrap")
  require(blk.lastUsedIdx == uint16(beforeUsed + 20'u16),
    "used index did not advance across queue wrap")
  require(blk.invalidUsedCount == 0'u64,
    "used ring produced an invalid chain id")
  require(virtioBlkOccupiedCount(blk) == 0,
    "wrap requests left occupied slots")
  checkSettledLeases("lease mismatch after ring wrap")

  # Flush request plus an unflushed write for host-side observation.
  var flushSig: array[VirtioSectorSize, uint8]
  makeMagicSector(addr flushSig[0], "KATANA-FLUSH-12")
  require(virtioBlkWriteSector(blk, 40'u64, addr flushSig[0]) == vbOk,
    "flush setup write failed")
  require(virtioBlkFlush(blk) == vbOk, "flush request failed")
  var noFlushSig: array[VirtioSectorSize, uint8]
  makeMagicSector(addr noFlushSig[0], "KATANA-NOFLUSH-12")
  require(virtioBlkWriteSector(blk, 41'u64, addr noFlushSig[0]) == vbOk,
    "unflushed write failed")
  var verifySig: array[VirtioSectorSize, uint8]
  require(virtioBlkReadSector(blk, 40'u64, addr verifySig[0]) == vbOk,
    "flushed sector readback failed")
  checkMagicSector(addr verifySig[0], "KATANA-FLUSH-12",
    "flushed sector readback mismatch")
  require(virtioBlkReadSector(blk, 41'u64, addr verifySig[0]) == vbOk,
    "unflushed sector readback failed")
  checkMagicSector(addr verifySig[0], "KATANA-NOFLUSH-12",
    "unflushed sector readback mismatch")
  checkSettledLeases("lease mismatch after flush")

  # Deterministic stalled-completion timeout: publish descriptors and leases
  # but skip the notify; the shortened poll limit forces timeout/reset/reinit.
  virtioBlkSetPollLimitForTest(blk, 256'u32)
  virtioBlkStallNextForTest(blk)
  var stalled: VirtioBlkHandle
  require(virtioBlkSubmitRead(blk, 0'u64, 1'u32, stalled) == vbOk,
    "stalled submit failed")
  require(virtioBlkInflightCount(blk) == 1 and
    virtioBlkOccupiedCount(blk) == 1, "stalled request was not tracked")
  require(dmaLeaseCountInState(dlsQueued) == VirtioBlkQueuedAtInit + 2 and
    dmaLeaseCountInState(dlsLeased) == VirtioBlkLeasedAtInit - 2,
    "stalled request did not publish chain authority")
  require(not virtioBlkDeviceCompleted(blk),
    "stalled request completed without notification")
  let beforeRecover = blk.recoveryCount
  let beforeStats = virtioBlkNotifySnapshot(blk)
  require(virtioBlkWaitHandle(blk, stalled) == vbTimeout,
    "stalled request did not time out")
  require(blk.recoveryCount == beforeRecover + 1'u64 and
    blk.timeoutRecoverCount == 1'u64 and blk.ready and
    blk.qsize == VirtioBlkMaxQueueSize,
    "timeout did not reset and reinitialize the device")
  require(virtioBlkOccupiedCount(blk) == 0,
    "recovery left occupied slots")
  checkSettledLeases("recovery leaked or left leases unsettled")
  let afterStats = virtioBlkNotifySnapshot(blk)
  require(afterStats.timeoutCount == beforeStats.timeoutCount + 1'u64,
    "timeout counter was not preserved across recovery")
  require(afterStats.requestCount == beforeStats.requestCount and
    afterStats.completedCount == beforeStats.completedCount,
    "recovery wiped prior completion stats")
  require(virtioBlkWaitHandle(blk, stalled) == vbNotReady,
    "stale handle survived timeout recovery")
  require(virtioBlkReadSector(blk, 0'u64, addr sector0[0]) == vbOk,
    "read after timeout recovery failed")
  checkFill(addr sector0[0], 0xA5'u8, "post-recovery read pattern mismatch")
  checkSettledLeases("lease mismatch after recovery read")

  discard serial.writeString("QUEUE: live qsize=")
  writeDec(uint64(blk.qsize))
  discard serial.writeString(" maxInflight=")
  writeDec(uint64(blk.maxInflightSeen))
  discard serial.writeString(" timeout=")
  writeDec(afterStats.timeoutCount)
  discard serial.writeString(" recover=")
  writeDec(blk.recoveryCount)
  discard serial.writeString("\n")

  # Explicit recovery on an idle device, then idempotent double shutdown.
  let recBefore = blk.recoveryCount
  require(virtioBlkRecover(blk) == vbOk, "explicit recovery failed")
  require(blk.recoveryCount == recBefore + 1'u64 and blk.ready,
    "explicit recovery did not reinitialize")
  checkSettledLeases("explicit recovery leaked leases")
  require(virtioBlkReadSector(blk, 0'u64, addr sector0[0]) == vbOk,
    "read after explicit recovery failed")
  checkFill(addr sector0[0], 0xA5'u8, "explicit-recovery read mismatch")
  virtioBlkShutdown(blk)
  require(dmaLeaseCount() == 0 and dmaLeaseCountInState(dlsRetiring) == 0,
    "shutdown leaked DMA leases")
  require(not blk.ready and not blk.irqOwned and not blk.msix.mapped,
    "shutdown left device state behind")
  virtioBlkShutdown(blk)
  require(dmaLeaseCount() == 0, "second shutdown leaked DMA leases")

  # Multi-inflight interrupt mode uses the same submit/wait/reap contract.
  var iblk: VirtioBlkDevice
  require(virtioBlkInit(dev, iblk, vbmInterrupt) == vbOk,
    "interrupt multi-inflight init failed")
  require(iblk.irqOwned and iblk.msix.mapped,
    "interrupt mode did not claim IRQ/MSI-X")
  checkSettledLeases("interrupt init lease mismatch")
  let ivector = virtioBlkIrqVector(iblk)
  var ihandles: array[2, VirtioBlkHandle]
  require(virtioBlkSubmitRead(iblk, 0'u64, 1'u32, ihandles[0]) == vbOk,
    "interrupt inflight submit 0 failed")
  require(virtioBlkSubmitRead(iblk, 7'u64, 1'u32, ihandles[1]) == vbOk,
    "interrupt inflight submit 1 failed")
  require(virtioBlkInflightCount(iblk) == 2,
    "interrupt in-flight count mismatch")
  require(virtioBlkWaitHandle(iblk, ihandles[0]) == vbOk,
    "interrupt inflight wait 0 failed")
  require(virtioBlkWaitHandle(iblk, ihandles[1]) == vbOk,
    "interrupt inflight wait 1 failed")
  require(virtioBlkCopyReadData(iblk, ihandles[0], addr sector0[0]) == vbOk,
    "interrupt inflight copy 0 failed")
  checkFill(addr sector0[0], 0xA5'u8, "interrupt inflight sector 0 mismatch")
  require(virtioBlkCopyReadData(iblk, ihandles[1], addr sector7[0]) == vbOk,
    "interrupt inflight copy 1 failed")
  checkFill(addr sector7[0], 0x5A'u8, "interrupt inflight sector 7 mismatch")
  for i in 0 ..< 2:
    require(virtioBlkReleaseHandle(iblk, ihandles[i]) == vbOk,
      "interrupt inflight release failed")
  require(iblk.deferredCompletionCount >= 1'u64 and
    iblk.irqTopHalfCount >= 1'u64, "interrupt path did not complete work")
  let isnap = virtioBlkNotifySnapshot(iblk)
  require(isnap.completedCount == 2'u64 and
    isnap.interruptPathCount == 2'u64 and isnap.pollPathCount == 0'u64 and
    isnap.errorCount == 0'u64,
    "interrupt completion accounting mismatch")
  virtioBlkShutdown(iblk)
  require(dmaLeaseCount() == 0 and not iblk.irqOwned and not iblk.msix.mapped,
    "interrupt shutdown leaked state")
  require(ivector == 0'u8 or not apicVectorPending(ivector),
    "interrupt shutdown left the device vector pending")
  virtioBlkShutdown(iblk)
  require(dmaLeaseCount() == 0, "interrupt double shutdown leaked leases")

proc runLiveTests() =
  require(pciInit() == pcOk, "PCI ECAM init failed")
  var devices: array[MaxPciDevices, PciDevice]
  var count = 0
  var total = 0'u64
  require(pciEnumerate(devices, count, total) == pcOk,
    "PCI enumeration failed")
  var selected = -1
  for i in 0 ..< count:
    if not isVirtioBlockDevice(devices[i]):
      continue
    var capacity = 0'u64
    if virtioProbeBlkCapacity(devices[i], capacity) == vbOk and
        capacity == ExpectedTestDiskSectors:
      selected = i
      break
  require(selected >= 0, "no 1 MiB virtio-blk test disk found")
  runLiveQueueTest(devices[selected])

proc runQueueSelfTest() =
  testModel()
  if KatanaQueueTest == 1:
    runLiveTests()
  discard serial.writeString("KATANA: QUEUE OK\n")
  katanaHalt()

proc queueTestVariant*(): int =
  when KatanaQueueTest >= 0:
    KatanaQueueTest
  else:
    -1

proc runQueueTest*(which: int) =
  case which
  of 0:
    if irqsEnabled():
      queueTestFail("IF is set before queue model test")
    runQueueSelfTest()
  of 1:
    if irqsEnabled():
      queueTestFail("IF is set before queue live test")
    require(apicInitialized(), "Local APIC is not initialized")
    runQueueSelfTest()
  else:
    queueTestFail("bad queue test variant")
