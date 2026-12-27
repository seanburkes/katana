## IRQ ownership, deferred-work queue, and MSI-X virtio-blk completion tests.

import ./exceptions
import ./apic
import ./irq
import ./deferred
import ./tasks
import ./scheduler
import ./serial
import ./pci
import ./memory
import ./virtioblk
import ./msix

const
  KatanaIrqTest {.intdefine.} = -1
  ExpectedTestDiskSectors = 2048'u64
  VirtioSectorSize = 512
  SpinWaitLimit = 50_000_000'u32

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc irqTestFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: IRQ FAIL: ")
  discard serial.writeString(reason)
  discard serial.writeString("\n")
  katanaHalt()

template require(cond: untyped, reason: string) =
  if not cond:
    irqTestFail(reason)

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

var
  ownerCtxCanary: uint32 = 0x5A5A1234'u32
  ownerHandlerCount {.volatile.}: uint64 = 0
  ownerHandlerVector {.volatile.}: uint64 = 0
  ownerHandlerCtxSeen {.volatile.}: bool = false
  maskHookCalls {.volatile.}: uint64 = 0
  maskHookLastMasked {.volatile.}: bool = false
  maskHookFailOnMask {.volatile.}: bool = false
  maskHookFailOnUnmask {.volatile.}: bool = false

proc ownershipHandler(frame: ptr ExceptionFrame, ctx: pointer) {.nimcall.} =
  ownerHandlerCount = ownerHandlerCount + 1'u64
  ownerHandlerVector = frame.vector
  if not ctx.isNil:
    let canary = cast[ptr uint32](ctx)
    if canary[] == ownerCtxCanary:
      ownerHandlerCtxSeen = true

proc testMaskHook(ctx: pointer, masked: bool): bool {.nimcall.} =
  discard ctx
  maskHookCalls = maskHookCalls + 1'u64
  maskHookLastMasked = masked
  if masked and maskHookFailOnMask:
    return false
  if not masked and maskHookFailOnUnmask:
    return false
  true

proc runOwnershipTest() =
  let a0 = irqOwnershipAudit()
  var h: IrqHandle
  require(irqAlloc(irqOwnerNone, ownershipHandler, nil, nil, nil, h) == ieBadOwner,
    "accepted an allocation with no owner")
  require(irqAlloc(irqOwnerTest, nil, nil, nil, nil, h) == ieBadHandler,
    "accepted a nil handler")
  require(irqAlloc(irqOwnerTest, ownershipHandler, addr ownerCtxCanary,
    testMaskHook, nil, h) == ieOk, "owner allocation failed")
  let vector = irqVector(h)
  require(vector >= IrqVectorFirst and
    vector < uint8(int(IrqVectorFirst) + int(IrqVectorCount)),
    "allocated vector outside the pool")
  require(irqStateOf(h) == irqStateMasked, "new allocation was not masked")
  let a1 = irqOwnershipAudit()
  require(a1.allocCount == a0.allocCount + 1'u64, "allocation was not counted")

  var duplicate: IrqHandle
  require(irqAlloc(irqOwnerTest, ownershipHandler, nil, nil, nil,
    duplicate) == ieOwnerBusy, "duplicate owner allocation accepted")
  require(irqOwnershipAudit().ownerBusyRefusals ==
    a1.ownerBusyRefusals + 1'u64, "owner busy refusal was not counted")

  maskHookCalls = 0'u64
  maskHookLastMasked = true
  require(irqUnmask(h) == ieOk, "unmask failed")
  require(irqStateOf(h) == irqStateActive, "unmask did not activate the IRQ")
  require(maskHookCalls == 1'u64 and not maskHookLastMasked,
    "unmask did not call the mask hook with masked=false")
  require(irqUnmask(h) == ieBadState, "double unmask accepted")
  require(irqRelease(h) == ieMustMask, "release of active IRQ accepted")
  require(irqStateOf(h) == irqStateActive, "refused release changed state")

  ownerHandlerCount = 0'u64
  ownerHandlerVector = 0'u64
  ownerHandlerCtxSeen = false
  require(apicSendSelfIpi(vector), "could not send self-IPI")
  waitForInterrupt()
  require(ownerHandlerCount == 1'u64, "IRQ handler did not run once")
  require(ownerHandlerVector == uint64(vector), "handler saw wrong vector")
  require(ownerHandlerCtxSeen, "handler did not receive its context")
  require(irqDeliveryCount(h) == 1'u64, "delivery count mismatch")
  require(not apicInServicePending(), "IRQ EOI was not sent")
  let a2 = irqOwnershipAudit()
  require(a2.handlerCalls == a1.handlerCalls + 1'u64,
    "handler call was not counted")
  require(a2.lastTopHalfTsc > 0'u64, "top-half duration was zero")

  maskHookCalls = 0'u64
  maskHookLastMasked = false
  require(irqMask(h) == ieOk, "mask failed")
  require(irqStateOf(h) == irqStateMasked, "mask did not park the IRQ")
  require(maskHookCalls == 1'u64 and maskHookLastMasked,
    "mask did not call the mask hook with masked=true")
  require(irqMask(h) == ieBadState, "double mask accepted")

  let a3 = irqOwnershipAudit()
  ownerHandlerCount = 0'u64
  require(apicSendSelfIpi(vector), "could not send masked self-IPI")
  waitForInterrupt()
  require(ownerHandlerCount == 0'u64,
    "masked IRQ dispatched to the owner handler")
  require(irqDeliveryCount(h) == 1'u64, "masked IRQ changed delivery count")
  require(not apicInServicePending(), "masked IRQ did not send EOI")
  let a4 = irqOwnershipAudit()
  require(a4.maskedIrqCount == a3.maskedIrqCount + 1'u64,
    "masked IRQ was not counted")
  require(a4.handlerCalls == a3.handlerCalls,
    "masked IRQ counted a handler call")

  require(irqRelease(h) == ieOk, "release after mask failed")
  require(irqStateOf(h) == irqStateFree, "released slot is not free")
  require(irqUnmask(h) == ieStaleHandle, "stale handle was accepted")
  let a5 = irqOwnershipAudit()
  require(a5.staleHandleRefusals > a4.staleHandleRefusals,
    "stale handle refusal was not counted")

  var h2: IrqHandle
  require(irqAlloc(irqOwnerTest, ownershipHandler, nil, nil, nil,
    h2) == ieOk, "could not reallocate owner")
  require(irqVector(h2) == vector, "released vector was not reused")
  require(h2.epoch != h.epoch, "reused vector kept the old epoch")
  require(irqUnmask(h2) == ieOk, "second unmask failed")
  require(irqMask(h2) == ieOk, "second mask failed")
  require(irqRelease(h2) == ieOk, "second release failed")

  maskHookFailOnUnmask = true
  var h3: IrqHandle
  require(irqAlloc(irqOwnerTest, ownershipHandler, nil, testMaskHook, nil,
    h3) == ieOk, "third allocation failed")
  let a6 = irqOwnershipAudit()
  require(irqUnmask(h3) == ieUnmaskFailed, "failed unmask hook not reported")
  require(irqStateOf(h3) == irqStateMasked, "failed unmask changed state")
  require(irqOwnershipAudit().unmaskHookFailures ==
    a6.unmaskHookFailures + 1'u64, "unmask hook failure not counted")
  maskHookFailOnUnmask = false
  require(irqUnmask(h3) == ieOk, "retry unmask failed")
  maskHookFailOnMask = true
  let a7 = irqOwnershipAudit()
  require(irqMask(h3) == ieMaskFailed, "failed mask hook not reported")
  require(irqStateOf(h3) == irqStateActive, "failed mask changed state")
  require(irqOwnershipAudit().maskHookFailures ==
    a7.maskHookFailures + 1'u64, "mask hook failure not counted")
  maskHookFailOnMask = false
  require(irqMask(h3) == ieOk, "retry mask failed")
  require(irqRelease(h3) == ieOk, "third release failed")

  var zero: IrqHandle
  require(irqMask(zero) == ieBadHandle, "zero handle was accepted")

var
  deferredOrder: array[DeferredCapacity + 4, uint32]
  deferredOrderLen {.volatile.}: int = 0
  deferredStampZero {.volatile.}: bool = false
  workerStarted {.volatile.}: bool = false
  workerDone {.volatile.}: bool = false
  workerWakeTsc {.volatile.}: uint64 = 0
  workerTaskId {.volatile.}: TaskId = 0'u32
  workerInIrq {.volatile.}: bool = false
  workerCallbackCount {.volatile.}: uint64 = 0
  callbackTaskId {.volatile.}: TaskId = 0'u32
  callbackInIrq {.volatile.}: bool = true
  callbackTsc {.volatile.}: uint64 = 0
  handlerEntryTsc {.volatile.}: uint64 = 0
  handlerSawContext {.volatile.}: bool = false
  handlerEnqueueOk {.volatile.}: bool = false
  handlerDrainResult {.volatile.}: uint64 = 99'u64

proc deferredOrderCallback(ctx: pointer, enqueueTsc: uint64) {.nimcall.} =
  if enqueueTsc == 0'u64:
    deferredStampZero = true
  if deferredOrderLen < len(deferredOrder):
    deferredOrder[deferredOrderLen] = uint32(cast[uint64](ctx))
  deferredOrderLen = deferredOrderLen + 1

proc deferredWorkerCallback(ctx: pointer, enqueueTsc: uint64) {.nimcall.} =
  discard ctx
  discard enqueueTsc
  workerCallbackCount = workerCallbackCount + 1'u64
  callbackTaskId = taskCurrentId()
  callbackInIrq = irqInInterruptContext()
  callbackTsc = readTsc()

proc deferredWorkerTask(arg: pointer) {.nimcall.} =
  discard arg
  workerStarted = true
  require(deferredBlockUntilWork(), "worker could not block on deferred queue")
  workerWakeTsc = readTsc()
  workerTaskId = taskCurrentId()
  workerInIrq = irqInInterruptContext()
  let drained = deferredDrain(4)
  require(drained == 1, "worker did not drain exactly one item")
  workerDone = true

proc deferredIrqHandler(frame: ptr ExceptionFrame, ctx: pointer) {.nimcall.} =
  discard frame
  discard ctx
  handlerSawContext = irqInInterruptContext()
  handlerEntryTsc = irqEntryTsc()
  handlerEnqueueOk = deferredEnqueue(deferredWorkerCallback, nil, handlerEntryTsc)
  handlerDrainResult = uint64(deferredDrain(1))

proc runDeferredTest() =
  let d0 = deferredAuditSnapshot()
  require(deferredCount() == 0, "deferred queue not empty at test start")
  require(not deferredEnqueue(nil, nil), "accepted a nil deferred callback")
  require(deferredAuditSnapshot().invalidCount == d0.invalidCount + 1'u64,
    "nil deferred callback refusal not counted")

  deferredOrderLen = 0
  deferredStampZero = false
  for i in 0 ..< DeferredCapacity:
    require(deferredEnqueue(deferredOrderCallback,
      cast[pointer](uint64(i + 1))), "queue rejected item before capacity")
  require(deferredCount() == DeferredCapacity, "deferred depth mismatch")
  let full = deferredAuditSnapshot()
  require(full.maxDepth >= DeferredCapacity, "max depth was not tracked")
  require(not deferredEnqueue(deferredOrderCallback,
    cast[pointer](uint64(999))), "queue accepted an item past capacity")
  require(deferredAuditSnapshot().overflowCount == full.overflowCount + 1'u64,
    "overflow was not counted")
  require(deferredCount() == DeferredCapacity, "overflow changed depth")
  let drained = deferredDrain(DeferredCapacity)
  require(drained == DeferredCapacity, "drain count mismatch")
  require(deferredCount() == 0, "queue not empty after drain")
  require(deferredOrderLen == DeferredCapacity, "callback order length mismatch")
  for i in 0 ..< DeferredCapacity:
    require(deferredOrder[i] == uint32(i + 1),
      "deferred FIFO order mismatch")
  require(not deferredStampZero, "default enqueue timestamp was zero")
  let drainedAudit = deferredAuditSnapshot()
  require(drainedAudit.drainedTotal == d0.drainedTotal +
    uint64(DeferredCapacity), "drained total mismatch")
  require(drainedAudit.lastCallbackTsc > 0'u64,
    "deferred callback duration was zero")

  workerStarted = false
  workerDone = false
  workerWakeTsc = 0'u64
  workerTaskId = 0'u32
  workerInIrq = false
  workerCallbackCount = 0'u64
  callbackTaskId = 0'u32
  callbackInIrq = true
  callbackTsc = 0'u64
  handlerEntryTsc = 0'u64
  handlerSawContext = false
  handlerEnqueueOk = false
  handlerDrainResult = 99'u64

  let workerId = taskSpawn(deferredWorkerTask, nil)
  require(workerId != 0'u32, "could not spawn deferred worker")
  taskYield()
  require(workerStarted, "deferred worker did not start")
  require(taskState(workerId) == tsBlocked,
    "deferred worker did not block on the empty queue")

  var h: IrqHandle
  require(irqAlloc(irqOwnerTest, deferredIrqHandler, nil, testMaskHook, nil,
    h) == ieOk, "could not allocate deferred test IRQ")
  let vector = irqVector(h)
  require(irqUnmask(h) == ieOk, "could not unmask deferred test IRQ")
  let irqBefore = deferredAuditSnapshot()
  require(apicSendSelfIpi(vector), "could not send deferred test self-IPI")
  waitForInterrupt()
  require(handlerSawContext, "IRQ handler did not see interrupt context")
  require(handlerEnqueueOk, "IRQ handler could not enqueue deferred work")
  require(handlerDrainResult == 0'u64,
    "deferredDrain from interrupt context was not refused")
  require(deferredAuditSnapshot().drainInIrqRefusals ==
    irqBefore.drainInIrqRefusals + 1'u64,
    "drain-in-IRQ refusal was not counted")
  require(handlerEntryTsc > 0'u64, "handler entry timestamp was zero")
  require(workerWakeTsc == 0'u64 and not workerDone,
    "deferred worker ran inside the interrupt return path")
  require(taskState(workerId) == tsReady,
    "woken worker was not marked ready")

  taskYield()
  require(workerDone, "deferred worker did not finish after wake")
  require(workerCallbackCount == 1'u64, "deferred callback count mismatch")
  require(workerTaskId == workerId, "worker ran with the wrong task id")
  require(callbackTaskId == workerId, "callback ran in the wrong task")
  require(not workerInIrq and not callbackInIrq,
    "deferred work ran in interrupt context")
  require(workerWakeTsc >= handlerEntryTsc,
    "worker wake timestamp preceded the interrupt")
  require(workerWakeTsc - handlerEntryTsc > 0'u64,
    "wake-to-run delay was zero")
  require(callbackTsc >= workerWakeTsc,
    "callback ran before the worker wake timestamp")
  require(taskState(workerId) == tsDone, "deferred worker did not exit")
  require(irqMask(h) == ieOk, "could not mask deferred test IRQ")
  require(irqRelease(h) == ieOk, "could not release deferred test IRQ")

  discard serial.writeString("IRQ: ownership and deferred wake latency tsc=")
  writeDec(workerWakeTsc - handlerEntryTsc)
  discard serial.writeString("\n")

proc isVirtioBlockDevice(dev: PciDevice): bool =
  if dev.vendorId != 0x1AF4'u16:
    return false
  dev.deviceId == 0x1001'u16 or dev.deviceId == 0x1042'u16 or
    dev.classCode == 0x01'u8

proc waitDeviceCompleted(d: VirtioBlkDevice) =
  var tries = 0'u32
  while tries < SpinWaitLimit:
    if virtioBlkDeviceCompleted(d):
      return
    inc tries
  irqTestFail("device did not advance the used ring in time")

proc waitVectorPending(vector: uint8) =
  var tries = 0'u32
  while tries < SpinWaitLimit:
    if apicVectorPending(vector):
      return
    inc tries
  irqTestFail("device MSI-X interrupt never became pending")

proc checkPattern(buf: pointer, value: uint8, label: string) =
  let p = cast[ptr UncheckedArray[uint8]](buf)
  for i in 0 ..< VirtioSectorSize:
    if p[i] != value:
      irqTestFail(label)

proc verifySector(buf: pointer, magic: string, label: string) =
  let p = cast[ptr UncheckedArray[uint8]](buf)
  for i in 0 ..< magic.len:
    if p[i] != uint8(ord(magic[i])):
      irqTestFail(label)
  for i in magic.len ..< VirtioSectorSize:
    if p[i] != uint8((i * 13 + 7) and 0xFF):
      irqTestFail(label)

proc runHardwareTest() =
  require(pciInit() == pcOk, "PCI ECAM init failed")
  var devices: array[MaxPciDevices, PciDevice]
  var count = 0
  var total = 0'u64
  require(pciEnumerate(devices, count, total) == pcOk, "PCI enumeration failed")
  var selected = -1
  for i in 0 ..< count:
    if not isVirtioBlockDevice(devices[i]):
      continue
    var capacity = 0'u64
    let err = virtioProbeBlkCapacity(devices[i], capacity)
    if err == vbOk and capacity == ExpectedTestDiskSectors:
      selected = i
      break
  require(selected >= 0, "no 1 MiB virtio-blk test disk found")
  let dev = devices[selected]

  var cap: PciMsixCapability
  require(pciGetMsixCapability(dev, cap) == pcOk, "MSI-X capability read failed")
  require(cap.present, "virtio-blk device has no MSI-X capability")
  require(cap.vectorCount >= 1'u16, "MSI-X capability reports no vectors")
  discard serial.writeString("IRQ: msix vectors=")
  writeDec(uint64(cap.vectorCount))
  discard serial.writeString(" tableBir=")
  writeDec(uint64(cap.tableBir))
  discard serial.writeString(" tableOff=")
  writeHex(uint64(cap.tableOffset), 8)
  discard serial.writeString("\n")

  var blk: VirtioBlkDevice
  let initErr = virtioBlkInit(dev, blk, vbmInterrupt)
  if initErr != vbOk:
    discard serial.writeString("IRQ: init error=")
    writeDec(uint64(ord(initErr)))
    discard serial.writeString("\n")
    irqTestFail("interrupt-mode virtio-blk init failed")
  require(blk.mode == vbmInterrupt and blk.irqOwned,
    "device did not keep interrupt ownership")
  let vector = virtioBlkIrqVector(blk)
  require(vector >= IrqVectorFirst and
    vector < uint8(int(IrqVectorFirst) + int(IrqVectorCount)),
    "virtio-blk IRQ vector outside pool")
  var enabled = false
  require(msixIsEnabled(blk.msix, enabled) and enabled,
    "MSI-X function is not enabled")
  var masked = true
  require(msixVectorMasked(blk.msix, 0'u16, masked) and not masked,
    "MSI-X vector 0 is still masked after init")
  var entryLow = 0'u32
  var entryHigh = 0'u32
  var entryData = 0'u32
  var entryMasked = true
  require(msixReadVector(blk.msix, 0'u16, entryLow, entryHigh, entryData,
    entryMasked), "could not read MSI-X vector 0 entry")
  let expectedLow = MsixMsiAddressBase or (uint32(apicLapicId()) shl 12)
  require(entryLow == expectedLow, "MSI-X message address is wrong")
  require(entryHigh == 0'u32, "MSI-X message address high word is nonzero")
  require(entryData == uint32(vector), "MSI-X message data vector is wrong")
  require(not entryMasked, "MSI-X table entry is masked")
  var command = 0'u16
  require(pciReadCommand(dev, command) == pcOk, "could not read PCI command")
  require((command and PciCommandInterruptDisable) != 0'u16,
    "INTx was not disabled for MSI-X")
  require((command and PciCommandBusMaster) != 0'u16,
    "bus master is not enabled")
  require(dmaLeaseCountInState(dlsQueued) == VirtioBlkQueuedAtInit and
    dmaLeaseCountInState(dlsLeased) == VirtioBlkLeasedAtInit,
    "lease authority state mismatch after interrupt init")

  var sector0: array[VirtioSectorSize, uint8]
  var sector7: array[VirtioSectorSize, uint8]
  let auditBefore = irqOwnershipAudit()
  require(virtioBlkReadSector(blk, 0'u64, addr sector0[0]) == vbOk,
    "interrupt-mode sector 0 read failed")
  checkPattern(addr sector0[0], 0xA5'u8, "interrupt-mode sector 0 mismatch")
  require(blk.irqTopHalfCount >= 1'u64, "top half did not run")
  require(blk.isrReads >= 1'u64, "device ISR was not read")
  require((blk.lastIsr and 1'u8) != 0'u8,
    "device ISR did not report a queue interrupt")
  require(blk.deferredCompletionCount >= 1'u64,
    "deferred completion did not run")
  require(blk.lastIrqToCompletionTsc > 0'u64,
    "interrupt-to-deferred latency was zero")
  let auditAfter = irqOwnershipAudit()
  require(auditAfter.handlerCalls > auditBefore.handlerCalls,
    "ownership layer did not record the handler call")
  require(auditAfter.lastTopHalfTsc > 0'u64,
    "ownership layer top-half duration was zero")
  require(dmaLeaseCountInState(dlsQueued) == VirtioBlkQueuedAtInit and
    dmaLeaseCountInState(dlsLeased) == VirtioBlkLeasedAtInit,
    "lease authority state mismatch after interrupt read")

  require(virtioBlkReadSector(blk, 7'u64, addr sector7[0]) == vbOk,
    "interrupt-mode sector 7 read failed")
  checkPattern(addr sector7[0], 0x5A'u8, "interrupt-mode sector 7 mismatch")

  var signature: array[VirtioSectorSize, uint8]
  const Magic = "KATANA-IRQ-MSIX"
  for i in 0 ..< Magic.len:
    signature[i] = uint8(ord(Magic[i]))
  for i in Magic.len ..< VirtioSectorSize:
    signature[i] = uint8((i * 13 + 7) and 0xFF)
  require(virtioBlkWriteSector(blk, 1'u64, addr signature[0]) == vbOk,
    "interrupt-mode sector 1 write failed")
  var verify: array[VirtioSectorSize, uint8]
  require(virtioBlkReadSector(blk, 1'u64, addr verify[0]) == vbOk,
    "interrupt-mode sector 1 readback failed")
  verifySector(addr verify[0], Magic,
    "interrupt-mode sector 1 readback mismatch")
  require(dmaLeaseCountInState(dlsQueued) == VirtioBlkQueuedAtInit and
    dmaLeaseCountInState(dlsLeased) == VirtioBlkLeasedAtInit,
    "lease authority state mismatch after interrupt write")

  discard serial.writeString("IRQ: msix entry addr=")
  writeHex(uint64(entryLow), 8)
  discard serial.writeString(" data=")
  writeHex(uint64(entryData), 2)
  discard serial.writeString("\n")
  discard serial.writeString("IRQ: virtio vector=")
  writeDec(uint64(vector))
  discard serial.writeString(" isr=")
  writeHex(uint64(blk.lastIsr), 2)
  discard serial.writeString(" topTsc=")
  writeDec(irqOwnershipAudit().lastTopHalfTsc)
  discard serial.writeString(" irqToDeferTsc=")
  writeDec(blk.lastIrqToCompletionTsc)
  discard serial.writeString(" deferCount=")
  writeDec(blk.deferredCompletionCount)
  discard serial.writeString("\n")

  # Completion before the vector is unmasked: keep MSI-X masked, let the device
  # finish, then unmask and require the pending interrupt to drive completion.
  let topBefore = blk.irqTopHalfCount
  let deferBefore = blk.deferredCompletionCount
  require(virtioBlkMaskCompletionIrq(blk) == ieOk, "mask before race failed")
  require(msixVectorMasked(blk.msix, 0'u16, masked) and masked,
    "vector mask bit did not stick")
  require(virtioBlkSubmitReadSector(blk, 0'u64) == vbOk,
    "masked async submit failed")
  waitDeviceCompleted(blk)
  require(blk.requestPending and not blk.reqDone,
    "masked completion was processed before unmask")
  require(blk.irqTopHalfCount == topBefore,
    "top half ran while vector was masked")
  require(virtioBlkUnmaskCompletionIrq(blk) == ieOk, "unmask after race failed")
  require(msixVectorMasked(blk.msix, 0'u16, masked) and not masked,
    "vector still masked after unmask")
  require(virtioBlkWaitCompletion(blk) == vbOk,
    "completion-before-unmask race failed")
  require(blk.irqTopHalfCount > topBefore,
    "pending interrupt did not run the top half after unmask")
  require(blk.deferredCompletionCount > deferBefore,
    "pending interrupt did not run deferred completion")
  require(virtioBlkReadSector(blk, 0'u64, addr sector0[0]) == vbOk,
    "read after race failed")
  checkPattern(addr sector0[0], 0xA5'u8, "sector 0 changed after race")

  # Pending interrupt at teardown: let the device complete while IF is clear,
  # mask the vector, then shut down. The pending MSI must be acknowledged as a
  # masked/spurious event, not dispatched to the device handler, and all leases
  # must be released after the reset barrier.
  require(not apicVectorPending(vector), "vector unexpectedly pending before race")
  require(virtioBlkSubmitReadSector(blk, 7'u64) == vbOk,
    "teardown async submit failed")
  waitDeviceCompleted(blk)
  waitVectorPending(vector)
  require(blk.requestPending and not blk.reqDone,
    "teardown completion was processed early")
  let beforeShutdown = irqOwnershipAudit()
  virtioBlkShutdown(blk)
  let afterShutdown = irqOwnershipAudit()
  require(not apicVectorPending(vector),
    "pending vector survived shutdown quiesce")
  require(afterShutdown.maskedIrqCount > beforeShutdown.maskedIrqCount,
    "teardown pending interrupt was not counted as masked")
  require(afterShutdown.releaseCount > beforeShutdown.releaseCount,
    "shutdown did not release the IRQ object")
  require(dmaLeaseCount() == 0, "shutdown leaked DMA leases")
  require(not blk.irqOwned, "shutdown left IRQ owned")
  require(not blk.msix.mapped, "shutdown left MSI-X table mapped")

  var blk2: VirtioBlkDevice
  require(virtioBlkInit(dev, blk2, vbmInterrupt) == vbOk,
    "reinit after shutdown failed")
  require(virtioBlkIrqVector(blk2) == vector,
    "released vector was not reused on reinit")
  require(virtioBlkReadSector(blk2, 0'u64, addr sector0[0]) == vbOk,
    "reused-vector read failed")
  checkPattern(addr sector0[0], 0xA5'u8, "reused-vector sector 0 mismatch")
  require(blk2.spuriousIrqCount == 0'u64 and
    blk2.duplicateIrqCount == 0'u64 and blk2.deferredDropCount == 0'u64,
    "reused-vector device saw a stray interrupt or drop")
  require(blk.duplicateIrqCount == 0'u64 and blk.deferredDropCount == 0'u64,
    "device saw a duplicate interrupt or deferred overflow")
  require(blk.maxIrqToCompletionTsc >= blk.lastIrqToCompletionTsc and
    blk.maxIrqToCompletionTsc > 0'u64, "max deferred latency was not tracked")

  # Masked-vector teardown: let the device raise an interrupt while the vector
  # is masked, then reset without ever unmasking. The pending MSI-X state must be
  # discarded by disable/reset and the leases released cleanly.
  require(virtioBlkMaskCompletionIrq(blk2) == ieOk,
    "mask before masked teardown failed")
  require(virtioBlkSubmitReadSector(blk2, 7'u64) == vbOk,
    "masked teardown submit failed")
  waitDeviceCompleted(blk2)
  require(blk2.requestPending and not blk2.reqDone,
    "masked teardown completion was processed early")
  virtioBlkShutdown(blk2)
  require(not blk2.irqOwned and not blk2.msix.mapped,
    "masked teardown did not release IRQ/MSI-X state")
  require(dmaLeaseCount() == 0, "second shutdown leaked DMA leases")
  discard serial.writeString("KATANA: IRQ OK\n")
  katanaHalt()

proc irqTestVariant*(): int =
  when KatanaIrqTest >= 0:
    KatanaIrqTest
  else:
    -1

proc runIrqTest*(which: int) =
  case which
  of 0:
    if irqsEnabled():
      irqTestFail("IF is set before IRQ ownership test")
    require(apicInitialized(), "Local APIC is not initialized")
    if not schedSelectPolicy(spRoundRobin):
      irqTestFail("could not select round-robin scheduler policy")
    runOwnershipTest()
    runDeferredTest()
    discard serial.writeString("KATANA: IRQ OK\n")
    katanaHalt()
  of 1:
    if irqsEnabled():
      irqTestFail("IF is set before IRQ hardware test")
    require(apicInitialized(), "Local APIC is not initialized")
    runHardwareTest()
  else:
    irqTestFail("bad IRQ test variant")
