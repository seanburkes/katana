## Modern VirtIO 1.x block driver with a small split virtqueue.
##
## The queue is 16 descriptors, divided into four fixed 3-descriptor chains
## (request header, optional data, status byte). Each chain owns its own leased
## request/data frames so several requests may be in flight; used entries are
## consumed in used-ring order and mapped back to their chain slot. Poll,
## interrupt, and hybrid notification modes keep the single-request helpers as
## wrappers over the multi-inflight API.
##
## On a bounded timeout all in-flight chains are marked retiring, the device is
## written FAILED and reset to status 0, the reset barrier retires every lease,
## frames are released and freed, and the device is reinitialized. All DMA
## frames stay leased until that reset barrier is confirmed.

import ./address
import ./memory
import ./pci
import ./virtio
import ./msix
import ./irq
import ./deferred
import ./apic
import ./exceptions
import ./notifymodel
import ./vqmodel

const
  VirtioSectorSize* = 512
  VirtioBlkMaxInflight* = VqMaxInflight
  VirtioBlkMaxQueueSize* = VqMaxQueueSize
  VirtioBlkMaxRequestSectors* = VqMaxRequestSectors
  VirtioBlkQueuedAtInit* = 3
  VirtioBlkLeasedAtInit* = VqMaxInflight * 2

  VirtioBlkReqIn = 0'u32
  VirtioBlkReqOut = 1'u32
  VirtioBlkReqFlush = 4'u32
  VirtioBlkStatusOk = 0'u8
  VirtioBlkStatusIoErr = 1'u8
  VirtioBlkStatusUnsupp = 2'u8
  VirtioBlkStatusErr = 3'u8

  MaxQueueSize = VqMaxQueueSize
  RingFrameDesc = 0
  RingFrameAvail = 1
  RingFrameUsed = 2
  RingFrameFirst = 3
  RingFrameCount = RingFrameFirst + VqMaxInflight * 2
  DescNext = 1'u16
  DescWrite = 2'u16
  VirtioBlkFeatureFlushBit = 9'u32
  PollSpins = 50_000_000'u32
  MaxInterruptWaits = 1_000_000

type
  VirtioBlkMode* = enum
    vbmPoll
    vbmInterrupt
    vbmHybrid

  VirtioBlkError* = enum
    vbOk,
    vbTransportFailed,
    vbBadDeviceConfig,
    vbNoCapacity,
    vbDmaAllocFailed,
    vbDmaMapFailed,
    vbResetFailed,
    vbFeatureUnsupported,
    vbQueueSetupFailed,
    vbFeaturesRejected,
    vbCommandFailed,
    vbStatusFailed,
    vbNotReady,
    vbOutOfRange,
    vbTimeout,
    vbBadUsedId,
    vbBadUsedLen,
    vbBadStatus,
    vbDeviceIoError,
    vbDeviceUnsupported,
    vbDeviceError,
    vbLeaseRejected,
    vbBusy,
    vbMsixFailed,
    vbIrqFailed,
    vbIrqMaskFailed,
    vbBadRequest

  VirtioBlkHandle* = VqHandle

  SlotMeta = object
    isRead: bool
    isFlush: bool
    sectorCount: uint32
    error: VirtioBlkError
    path: NotifyPath
    submitTsc: uint64

  WaitCtx = object
    dev: ptr VirtioBlkDevice
    handle: VirtioBlkHandle

  VirtioBlkDevice* = object
    pciDev*: PciDevice
    transport*: VirtioTransport
    capacitySectors*: uint64
    qsize*: uint16
    mode*: VirtioBlkMode
    hybridPollBudget*: uint32
    ready*: bool
    frames: array[RingFrameCount, DmaLease]
    frameVa: array[RingFrameCount, uint64]
    notifyAddr: uint64
    availIdx*: uint16
    lastUsedIdx*: uint16
    lastUsedLen*: uint32
    lastUsedId*: uint32

    slots: VqTable
    slotMeta: array[VqMaxInflight, SlotMeta]
    maxInflightSeen*: int
    completedTotal*: uint64
    usedIdTrace*: array[16, uint32]
    usedTraceCount*: uint64
    invalidUsedCount*: uint64
    recoveryCount*: uint64
    timeoutRecoverCount*: uint64
    pollSpinLimit*: uint32
    stallNextForTest*: bool

    irqHandle: IrqHandle
    msix*: MsixTable
    irqOwned*: bool
    primaryActive: bool
    primaryHandle: VirtioBlkHandle
    requestPending*: bool
    completionQueued*: bool
    reqDone*: bool
    reqError*: VirtioBlkError
    reqIsRead*: bool

    isrReads*: uint64
    lastIsr*: uint8
    irqTopHalfCount*: uint64
    duplicateIrqCount*: uint64
    spuriousIrqCount*: uint64
    deferredCompletionCount*: uint64
    ignoredDeferredCount*: uint64
    earlyIrqRetryCount*: uint64
    deferredDropCount*: uint64
    lastIrqEntryTsc*: uint64
    lastIrqToCompletionTsc*: uint64
    maxIrqToCompletionTsc*: uint64

    stats: NotifyStats
    lastWakeTsc: uint64

proc storeRelease16(p: ptr uint16, value: uint16)
  {.importc: "katana_store_release_u16", cdecl.}
proc loadAcquire16(p: ptr uint16): uint16
  {.importc: "katana_load_acquire_u16", cdecl.}

proc reqFrame(slot: int): int {.inline.} =
  RingFrameFirst + slot * 2

proc dataFrame(slot: int): int {.inline.} =
  RingFrameFirst + slot * 2 + 1

proc ramStoreU16(va: uint64, value: uint16) {.inline.} =
  cast[ptr uint16](va)[] = value

proc ramStoreU32(va: uint64, value: uint32) {.inline.} =
  cast[ptr uint32](va)[] = value

proc ramStoreU64(va: uint64, value: uint64) {.inline.} =
  cast[ptr uint64](va)[] = value

proc ramLoadU32(va: uint64): uint32 {.inline.} =
  cast[ptr uint32](va)[]

proc readDeviceCapacity(t: VirtioTransport, outCapacity: var uint64): bool =
  if t.deviceLength < 8'u32:
    return false
  let lo = virtioDeviceRead32(t, 0'u32)
  let hi = virtioDeviceRead32(t, 4'u32)
  outCapacity = uint64(lo) or (uint64(hi) shl 32)
  true

proc releaseFrames(d: var VirtioBlkDevice) =
  for i in 0 ..< RingFrameCount:
    if d.frames[i].phys != 0'u64:
      if dmaLeaseRelease(d.frames[i]):
        discard freeFrame(d.frames[i].phys)
        d.frames[i] = DmaLease()
        d.frameVa[i] = 0'u64

proc resetAndRetire(d: var VirtioBlkDevice, markFailed: bool): bool =
  ## Reset the device and wait for status 0. Only then is the retirement
  ## barrier real: confirm it on every lease so queued references are cleared.
  if not d.transport.opened:
    return false
  if markFailed:
    virtioCommonWrite8(d.transport, VirtioCommonDeviceStatus,
      VirtioStatusFailed)
  virtioCommonWrite8(d.transport, VirtioCommonDeviceStatus, 0'u8)
  var spins = 10_000'u32
  while virtioCommonRead8(d.transport, VirtioCommonDeviceStatus) != 0'u8:
    if spins == 0'u32:
      return false
    dec spins
  for i in 0 ..< RingFrameCount:
    if d.frames[i].phys != 0'u64:
      discard dmaLeaseConfirmReset(d.frames[i])
  true

proc vectorNotPending(ctx: pointer): bool {.nimcall.} =
  if ctx.isNil:
    return true
  let vector = cast[ptr uint8](ctx)
  not apicVectorPending(vector[])

proc quiescePendingVector(vector: uint8) =
  if vector == 0'u8:
    return
  var pendingVector = vector
  var rounds = 0
  while apicVectorPending(pendingVector) and rounds < 16:
    discard waitForInterruptUnless(vectorNotPending, addr pendingVector)
    inc rounds

proc teardownDevice(d: var VirtioBlkDevice, markFailed: bool): bool =
  d.ready = false
  let vector = if d.irqOwned: irqVector(d.irqHandle) else: 0'u8
  if d.irqOwned and irqStateOf(d.irqHandle) == irqStateActive:
    discard irqMask(d.irqHandle)
  if d.msix.mapped:
    discard msixDisable(d.msix)
  var resetOk = true
  if d.transport.opened:
    resetOk = resetAndRetire(d, markFailed)
  d.requestPending = false
  d.completionQueued = false
  discard deferredDrain(DeferredCapacity)
  if d.irqOwned:
    quiescePendingVector(vector)
    if irqStateOf(d.irqHandle) == irqStateMasked:
      discard irqRelease(d.irqHandle)
    d.irqOwned = false
  if d.msix.mapped:
    msixClose(d.msix)
  releaseFrames(d)
  virtioTransportClose(d.transport)
  d.slots.vqClearTable()
  d.primaryActive = false
  resetOk

proc cleanupFailedInit(d: var VirtioBlkDevice) =
  discard teardownDevice(d, false)

proc virtioProbeBlkCapacity*(pciDev: PciDevice,
                             outCapacity: var uint64): VirtioBlkError =
  var t: VirtioTransport
  if virtioTransportOpen(pciDev, t) != vtOk:
    return vbTransportFailed
  var cap = 0'u64
  let ok = readDeviceCapacity(t, cap)
  virtioTransportClose(t)
  if not ok:
    return vbBadDeviceConfig
  if cap == 0'u64:
    return vbNoCapacity
  outCapacity = cap
  vbOk

proc allocDmaFrames(d: var VirtioBlkDevice): bool =
  for i in 0 ..< RingFrameCount:
    var lease: DmaLease
    if not dmaLeaseAlloc(lease):
      releaseFrames(d)
      return false
    d.frames[i] = lease
    var va = 0'u64
    if not physToVirt(lease.phys, PageSize, va):
      releaseFrames(d)
      return false
    d.frameVa[i] = va
  true

proc virtioBlkMsixMaskHook(ctx: pointer, masked: bool): bool {.nimcall.} =
  if ctx.isNil:
    return false
  let m = cast[ptr MsixTable](ctx)
  msixSetVectorMasked(m[], 0'u16, masked)

proc toNotifyMode(mode: VirtioBlkMode): NotifyMode {.inline.} =
  case mode
  of vbmPoll: nmPoll
  of vbmInterrupt: nmInterrupt
  of vbmHybrid: nmHybrid

proc recordTopHalf(d: ptr VirtioBlkDevice, entryTsc: uint64) {.inline.} =
  let stop = readTsc()
  notifyRecordTopHalf(d.stats, notifyElapsed(entryTsc, stop))

proc virtioBlkHasUsedEntry(d: VirtioBlkDevice): bool {.inline.} =
  if d.frameVa[RingFrameUsed] == 0'u64:
    return false
  loadAcquire16(cast[ptr uint16](d.frameVa[RingFrameUsed] + 2'u64)) !=
    d.lastUsedIdx

proc observeAvailableCompletions(d: var VirtioBlkDevice,
                                 path: NotifyPath): int

proc virtioBlkDeferredComplete(ctx: pointer, entryTsc: uint64) {.nimcall.} =
  if ctx.isNil:
    return
  let d = cast[ptr VirtioBlkDevice](ctx)
  if not d.ready:
    d.ignoredDeferredCount = d.ignoredDeferredCount + 1'u64
    d.completionQueued = false
    return
  let processed = observeAvailableCompletions(d[], npInterrupt)
  if processed == 0:
    if d.slots.vqActiveCount > 0:
      # The interrupt raced ahead of used-ring publication; keep waiting and
      # retry the deferred observation with the original timestamp.
      d.earlyIrqRetryCount = d.earlyIrqRetryCount + 1'u64
      if not deferredEnqueue(virtioBlkDeferredComplete, ctx, entryTsc):
        d.completionQueued = false
        d.deferredDropCount = d.deferredDropCount + 1'u64
      return
    d.completionQueued = false
    return
  d.completionQueued = false
  let now = readTsc()
  let latency = notifyElapsed(entryTsc, now)
  d.lastIrqToCompletionTsc = latency
  if latency > d.maxIrqToCompletionTsc:
    d.maxIrqToCompletionTsc = latency
  d.stats.lastDeferredCompletionTsc = now
  notifyRecordInterruptToCompletion(d.stats, latency)
  if d.lastWakeTsc != 0'u64:
    notifyRecordWakeToCompletion(d.stats,
      notifyElapsed(d.lastWakeTsc, now))
  else:
    notifyRecordWakeToCompletion(d.stats, 0'u64)
  d.deferredCompletionCount = d.deferredCompletionCount + 1'u64

proc virtioBlkIrqTopHalf(frame: ptr ExceptionFrame,
    ctx: pointer) {.nimcall.} =
  discard frame
  if ctx.isNil:
    return
  let d = cast[ptr VirtioBlkDevice](ctx)
  let entry = irqEntryTsc()
  let isr = virtioIsrRead(d.transport)
  d.isrReads = d.isrReads + 1'u64
  d.lastIsr = isr
  d.irqTopHalfCount = d.irqTopHalfCount + 1'u64
  d.stats.interruptCount = notifySatAdd(d.stats.interruptCount, 1'u64)
  d.lastIrqEntryTsc = entry
  if not d.ready or d.slots.vqActiveCount == 0:
    d.spuriousIrqCount = d.spuriousIrqCount + 1'u64
    recordTopHalf(d, entry)
    return
  if d.completionQueued:
    d.duplicateIrqCount = d.duplicateIrqCount + 1'u64
    recordTopHalf(d, entry)
    return
  d.completionQueued = true
  if not deferredEnqueue(virtioBlkDeferredComplete, ctx, entry):
    d.completionQueued = false
    d.deferredDropCount = d.deferredDropCount + 1'u64
  recordTopHalf(d, entry)

proc virtioBlkInit*(pciDev: PciDevice, outDev: var VirtioBlkDevice,
                    mode: VirtioBlkMode = vbmPoll,
                    hybridPollBudget: uint32 = DefaultHybridPollBudget
                    ): VirtioBlkError =
  outDev = VirtioBlkDevice()
  outDev.mode = mode
  outDev.hybridPollBudget = hybridPollBudget
  outDev.pollSpinLimit = PollSpins
  outDev.pciDev = pciDev
  let d = addr outDev
  var t: VirtioTransport
  if virtioTransportOpen(pciDev, t) != vtOk:
    return vbTransportFailed
  d.transport = t

  if not readDeviceCapacity(d.transport, d.capacitySectors):
    cleanupFailedInit(d[])
    return vbBadDeviceConfig
  if d.capacitySectors == 0'u64:
    cleanupFailedInit(d[])
    return vbNoCapacity
  if not allocDmaFrames(d[]):
    cleanupFailedInit(d[])
    return vbDmaAllocFailed

  # Reset status and wait for the device to acknowledge completion.
  virtioCommonWrite8(d.transport, VirtioCommonDeviceStatus, 0'u8)
  var resetSpins = 10_000'u32
  while virtioCommonRead8(d.transport, VirtioCommonDeviceStatus) != 0'u8:
    if resetSpins == 0'u32:
      cleanupFailedInit(d[])
      return vbResetFailed
    dec resetSpins

  virtioCommonWrite8(d.transport, VirtioCommonDeviceStatus,
    VirtioStatusAcknowledge)
  virtioCommonWrite8(d.transport, VirtioCommonDeviceStatus,
    VirtioStatusAcknowledge or VirtioStatusDriver)

  # Require VIRTIO_F_VERSION_1 and negotiate VIRTIO_BLK_F_FLUSH (word 0 bit 9).
  virtioCommonWrite32(d.transport, VirtioCommonDeviceFeatureSelect, 0'u32)
  let loFeatures = virtioCommonRead32(d.transport, VirtioCommonDeviceFeature)
  virtioCommonWrite32(d.transport, VirtioCommonDeviceFeatureSelect, 1'u32)
  let hiFeatures = virtioCommonRead32(d.transport, VirtioCommonDeviceFeature)
  if (hiFeatures and (1'u32 shl VirtioFeatureVersion1Bit)) == 0'u32:
    cleanupFailedInit(d[])
    return vbFeatureUnsupported
  if (loFeatures and (1'u32 shl VirtioBlkFeatureFlushBit)) == 0'u32:
    cleanupFailedInit(d[])
    return vbFeatureUnsupported
  virtioCommonWrite32(d.transport, VirtioCommonGuestFeatureSelect, 0'u32)
  virtioCommonWrite32(d.transport, VirtioCommonGuestFeature,
    1'u32 shl VirtioBlkFeatureFlushBit)
  virtioCommonWrite32(d.transport, VirtioCommonGuestFeatureSelect, 1'u32)
  virtioCommonWrite32(d.transport, VirtioCommonGuestFeature, 1'u32)

  if virtioCommonRead16(d.transport, VirtioCommonNumQueues) == 0'u16:
    cleanupFailedInit(d[])
    return vbQueueSetupFailed
  virtioCommonWrite16(d.transport, VirtioCommonQueueSelect, 0'u16)
  let qmax = virtioCommonRead16(d.transport, VirtioCommonQueueSize)
  if qmax == 0'u16 or (qmax and (qmax - 1'u16)) != 0'u16 or
      qmax < MaxQueueSize:
    cleanupFailedInit(d[])
    return vbQueueSetupFailed
  d.qsize = MaxQueueSize
  virtioCommonWrite16(d.transport, VirtioCommonQueueSize, d.qsize)

  if d.mode != vbmPoll:
    if msixOpen(pciDev, d.msix) != msixOk:
      cleanupFailedInit(d[])
      return vbMsixFailed
    if d.msix.cap.vectorCount == 0'u16:
      cleanupFailedInit(d[])
      return vbMsixFailed
    if irqAlloc(irqOwnerVirtioBlk, virtioBlkIrqTopHalf,
        cast[pointer](addr outDev), virtioBlkMsixMaskHook,
        cast[pointer](addr outDev.msix), d.irqHandle) != ieOk:
      cleanupFailedInit(d[])
      return vbIrqFailed
    d.irqOwned = true
    let vector = irqVector(d.irqHandle)
    if vector == 0'u8 or
        msixProgramVector(d.msix, 0'u16, apicLapicId(), vector) != msixOk:
      cleanupFailedInit(d[])
      return vbMsixFailed
    virtioCommonWrite16(d.transport, VirtioCommonQueueMsixVector, 0'u16)
    if virtioCommonRead16(d.transport, VirtioCommonQueueMsixVector) != 0'u16:
      cleanupFailedInit(d[])
      return vbQueueSetupFailed
    virtioCommonWrite16(d.transport, VirtioCommonMsixConfig, 0xFFFF'u16)
    if virtioCommonRead16(d.transport, VirtioCommonMsixConfig) != 0xFFFF'u16:
      cleanupFailedInit(d[])
      return vbQueueSetupFailed
  else:
    virtioCommonWrite16(d.transport, VirtioCommonQueueMsixVector, 0xFFFF'u16)

  virtioCommonWrite64(d.transport, VirtioCommonQueueDescLo,
    d.frames[RingFrameDesc].phys)
  virtioCommonWrite64(d.transport, VirtioCommonQueueAvailLo,
    d.frames[RingFrameAvail].phys)
  virtioCommonWrite64(d.transport, VirtioCommonQueueUsedLo,
    d.frames[RingFrameUsed].phys)
  virtioCommonWrite16(d.transport, VirtioCommonQueueEnable, 1'u16)
  if virtioCommonRead16(d.transport, VirtioCommonQueueEnable) != 1'u16:
    cleanupFailedInit(d[])
    return vbQueueSetupFailed
  for i in RingFrameDesc .. RingFrameUsed:
    if dmaLeasePublish(d.frames[i], DmaQueueRef) != dleOk:
      cleanupFailedInit(d[])
      return vbLeaseRejected
  let notifyOff = virtioCommonRead16(d.transport, VirtioCommonQueueNotifyOff)
  if virtioNotifyAddress(d.transport, notifyOff, d.notifyAddr) != vtOk:
    cleanupFailedInit(d[])
    return vbQueueSetupFailed

  virtioCommonWrite8(d.transport, VirtioCommonDeviceStatus,
    VirtioStatusAcknowledge or VirtioStatusDriver or VirtioStatusFeaturesOk)
  let featureStatus = virtioCommonRead8(d.transport,
    VirtioCommonDeviceStatus)
  if (featureStatus and VirtioStatusFeaturesOk) == 0'u8:
    cleanupFailedInit(d[])
    return vbFeaturesRejected

  var command = 0'u16
  if d.mode != vbmPoll:
    if pciSetCommandBits(pciDev,
        PciCommandMemory or PciCommandBusMaster or
        PciCommandInterruptDisable, command) != pcOk:
      cleanupFailedInit(d[])
      return vbCommandFailed
    if (command and PciCommandInterruptDisable) == 0'u16:
      cleanupFailedInit(d[])
      return vbCommandFailed
    if msixEnable(d.msix) != msixOk:
      cleanupFailedInit(d[])
      return vbMsixFailed
  else:
    if virtioTransportEnableBusMaster(d.transport, command) != vtOk:
      cleanupFailedInit(d[])
      return vbCommandFailed

  virtioCommonWrite8(d.transport, VirtioCommonDeviceStatus,
    VirtioStatusAcknowledge or VirtioStatusDriver or VirtioStatusFeaturesOk or
    VirtioStatusDriverOk)
  let driverStatus = virtioCommonRead8(d.transport,
    VirtioCommonDeviceStatus)
  if (driverStatus and VirtioStatusDriverOk) == 0'u8:
    cleanupFailedInit(d[])
    return vbStatusFailed

  d.ready = true
  if d.mode != vbmPoll:
    if irqUnmask(d.irqHandle) != ieOk:
      cleanupFailedInit(d[])
      return vbIrqMaskFailed
  vbOk

proc submitRequest(d: var VirtioBlkDevice, reqType: uint32, sector: uint64,
                   sectorCount: uint32, isRead, isFlush: bool,
                   dataPtr: pointer,
                   outHandle: var VirtioBlkHandle): VirtioBlkError =
  if not d.ready:
    return vbNotReady
  if not isFlush:
    if not vqSectorSpanValid(sector, sectorCount, d.capacitySectors):
      return vbOutOfRange
    if not isRead and dataPtr.isNil:
      return vbBadRequest
  var handle: VqHandle
  if not vqAllocSlot(d.slots, handle):
    return vbBusy
  let slot = int(handle.slot)
  let reqIdx = reqFrame(slot)
  let dataIdx = dataFrame(slot)
  let reqVa = d.frameVa[reqIdx]
  let dataVa = d.frameVa[dataIdx]
  let descVa = d.frameVa[RingFrameDesc]

  ramStoreU32(reqVa, reqType)
  ramStoreU32(reqVa + 4'u64, 0'u32)
  ramStoreU64(reqVa + 8'u64, if isFlush: 0'u64 else: sector)
  cast[ptr uint8](reqVa + 16'u64)[] = 0xFF'u8

  if not isFlush:
    let byteCount = int(sectorCount) * VirtioSectorSize
    let buffer = cast[ptr UncheckedArray[uint8]](dataVa)
    if isRead:
      for i in 0 ..< byteCount:
        buffer[i] = 0'u8
    else:
      let src = cast[ptr UncheckedArray[uint8]](dataPtr)
      for i in 0 ..< byteCount:
        buffer[i] = src[i]

  let head = int(vqChainHead(slot))
  let descBase = descVa + uint64(head) * 16'u64
  ramStoreU64(descBase, d.frames[reqIdx].phys)
  ramStoreU32(descBase + 8'u64, 16'u32)
  ramStoreU16(descBase + 12'u64, DescNext)
  ramStoreU16(descBase + 14'u64, uint16(head + 1))
  if isFlush:
    let statusDesc = descBase + 16'u64
    ramStoreU64(statusDesc, d.frames[reqIdx].phys + 16'u64)
    ramStoreU32(statusDesc + 8'u64, 1'u32)
    ramStoreU16(statusDesc + 12'u64, DescWrite)
    ramStoreU16(statusDesc + 14'u64, 0'u16)
  else:
    let dataDesc = descBase + 16'u64
    ramStoreU64(dataDesc, d.frames[dataIdx].phys)
    ramStoreU32(dataDesc + 8'u64,
      sectorCount * uint32(VirtioSectorSize))
    let dataFlags = if isRead: DescNext or DescWrite else: DescNext
    ramStoreU16(dataDesc + 12'u64, dataFlags)
    ramStoreU16(dataDesc + 14'u64, uint16(head + 2))
    let statusDesc = descBase + 32'u64
    ramStoreU64(statusDesc, d.frames[reqIdx].phys + 16'u64)
    ramStoreU32(statusDesc + 8'u64, 1'u32)
    ramStoreU16(statusDesc + 12'u64, DescWrite)
    ramStoreU16(statusDesc + 14'u64, 0'u16)

  let chainRef = uint16(slot)
  if dmaLeasePublish(d.frames[reqIdx], chainRef) != dleOk:
    discard vqCompleteSlot(d.slots, handle)
    discard vqReleaseSlot(d.slots, handle)
    return vbLeaseRejected
  if not isFlush:
    if dmaLeasePublish(d.frames[dataIdx], chainRef) != dleOk:
      discard dmaLeaseComplete(d.frames[reqIdx], chainRef)
      discard vqCompleteSlot(d.slots, handle)
      discard vqReleaseSlot(d.slots, handle)
      return vbLeaseRejected

  let submitTsc = readTsc()
  d.slotMeta[slot] = SlotMeta(
    isRead: isRead,
    isFlush: isFlush,
    sectorCount: if isFlush: 0'u32 else: sectorCount,
    error: vbOk,
    path: npNone,
    submitTsc: submitTsc)
  let active = d.slots.vqActiveCount
  if active > d.maxInflightSeen:
    d.maxInflightSeen = active
  notifyRecordRequest(d.stats, submitTsc)

  let availVa = d.frameVa[RingFrameAvail]
  let availSlot = vqRingSlot(d.availIdx, d.qsize)
  ramStoreU16(availVa + 4'u64 + uint64(availSlot) * 2'u64,
    vqChainHead(slot))
  storeRelease16(cast[ptr uint16](availVa + 2'u64), vqNextIndex(d.availIdx))
  d.availIdx = vqNextIndex(d.availIdx)
  if d.stallNextForTest:
    d.stallNextForTest = false
  else:
    virtioQueueNotify(d.transport, d.notifyAddr, 0'u16)
  outHandle = handle
  vbOk

proc observeAvailableCompletions(d: var VirtioBlkDevice,
                                 path: NotifyPath): int =
  ## Consume used entries in used-ring order. Each entry's used id maps back to
  ## its fixed chain slot; lease references are completed before the status byte
  ## is interpreted and the handle moves to the completed state.
  if d.frameVa[RingFrameUsed] == 0'u64:
    return 0
  let usedVa = d.frameVa[RingFrameUsed]
  var processed = 0
  while loadAcquire16(cast[ptr uint16](usedVa + 2'u64)) != d.lastUsedIdx:
    let usedSlot = vqRingSlot(d.lastUsedIdx, d.qsize)
    let elemVa = usedVa + 4'u64 + uint64(usedSlot) * 8'u64
    let usedId = ramLoadU32(elemVa)
    let usedLen = ramLoadU32(elemVa + 4'u64)
    d.lastUsedIdx = vqNextIndex(d.lastUsedIdx)
    d.lastUsedLen = usedLen
    d.lastUsedId = usedId
    let traceSlot = int(d.usedTraceCount mod 16'u64)
    d.usedIdTrace[traceSlot] = usedId
    d.usedTraceCount = d.usedTraceCount + 1'u64
    d.completedTotal = d.completedTotal + 1'u64

    var slot = -1
    var handle: VirtioBlkHandle
    if vqChainSlotFromUsedId(usedId, d.qsize, slot):
      let s = d.slots.slots[slot]
      if s.state == vqsActive:
        handle = VqHandle(slot: uint8(slot), generation: s.generation)
    if not vqHandleActive(d.slots, handle):
      d.invalidUsedCount = d.invalidUsedCount + 1'u64
      inc processed
      continue

    let meta = d.slotMeta[slot]
    let reqIdx = reqFrame(slot)
    let dataIdx = dataFrame(slot)
    var outcome = vbOk
    if dmaLeaseComplete(d.frames[reqIdx], uint16(slot)) != dleOk:
      outcome = vbLeaseRejected
    if not meta.isFlush:
      if dmaLeaseComplete(d.frames[dataIdx], uint16(slot)) != dleOk:
        if outcome == vbOk:
          outcome = vbLeaseRejected
    if outcome == vbOk:
      let expectedLen =
        if meta.isRead:
          1'u32 + meta.sectorCount * uint32(VirtioSectorSize)
        else:
          1'u32
      if usedLen != expectedLen:
        outcome = vbBadUsedLen
      else:
        let status = cast[ptr uint8](d.frameVa[reqIdx] + 16'u64)[]
        case status
        of VirtioBlkStatusOk:
          outcome = vbOk
        of VirtioBlkStatusIoErr:
          outcome = vbDeviceIoError
        of VirtioBlkStatusUnsupp:
          outcome = vbDeviceUnsupported
        of VirtioBlkStatusErr:
          outcome = vbDeviceError
        else:
          outcome = vbBadStatus
    discard vqCompleteSlot(d.slots, handle)
    d.slotMeta[slot].error = outcome
    d.slotMeta[slot].path = path
    let completionTsc = readTsc()
    notifyRecordCompletion(d.stats, path, outcome != vbOk,
      meta.submitTsc, completionTsc, d.lastUsedIdx)
    if d.primaryActive and d.primaryHandle.slot == handle.slot and
        d.primaryHandle.generation == handle.generation:
      d.reqError = outcome
      d.reqDone = true
      d.requestPending = false
    inc processed
  processed

proc recoverDevice(d: var VirtioBlkDevice, markTimedOut: bool): VirtioBlkError =
  ## Retire any still-active chains, set FAILED and reset the device, wait for
  ## the reset barrier, release/free every frame, and reinitialize with fresh
  ## leases. Preserves completion/timeout stats and recovery counters.
  for slot in 0 ..< VqMaxInflight:
    let s = d.slots.slots[slot]
    if s.state == vqsActive:
      let handle = VqHandle(slot: uint8(slot), generation: s.generation)
      let meta = d.slotMeta[slot]
      discard dmaLeaseBeginRetire(d.frames[reqFrame(slot)])
      if not meta.isFlush:
        discard dmaLeaseBeginRetire(d.frames[dataFrame(slot)])
      discard vqCompleteSlot(d.slots, handle)
      d.slotMeta[slot].error = vbTimeout
      if markTimedOut:
        notifyRecordTimeout(d.stats)
      if d.primaryActive and d.primaryHandle.slot == handle.slot and
          d.primaryHandle.generation == handle.generation:
        d.reqError = vbTimeout
        d.reqDone = true
        d.requestPending = false
  d.completionQueued = false

  let pciDev = d.pciDev
  let mode = d.mode
  let budget = d.hybridPollBudget
  let savedStats = d.stats
  let savedRecovery = d.recoveryCount
  let savedTimeoutRecover = d.timeoutRecoverCount
  let savedMaxInflight = d.maxInflightSeen

  if not teardownDevice(d, true):
    d.ready = false
    return vbResetFailed

  var fresh: VirtioBlkDevice
  let initErr = virtioBlkInit(pciDev, fresh, mode, budget)
  if initErr != vbOk:
    d = fresh
    return initErr
  fresh.stats = savedStats
  fresh.recoveryCount = savedRecovery + 1'u64
  fresh.timeoutRecoverCount = savedTimeoutRecover + 1'u64
  fresh.maxInflightSeen = savedMaxInflight
  d = fresh
  vbOk

proc timeoutAndRecover(d: var VirtioBlkDevice): VirtioBlkError =
  let err = recoverDevice(d, true)
  if err != vbOk:
    return err
  vbTimeout

proc virtioBlkRecover*(d: var VirtioBlkDevice): VirtioBlkError =
  ## Explicit recovery path: reset, retire/release leases, and reinitialize.
  recoverDevice(d, true)

proc handleWaitReady(ctx: pointer): bool {.nimcall.} =
  if ctx.isNil:
    return true
  let w = cast[ptr WaitCtx](ctx)
  not vqHandleActive(w.dev.slots, w.handle) or deferredCount() > 0

proc virtioBlkWaitHandle*(d: var VirtioBlkDevice,
                          handle: VirtioBlkHandle): VirtioBlkError =
  if not vqHandleValid(d.slots, handle):
    return vbNotReady
  if vqHandleCompleted(d.slots, handle):
    return d.slotMeta[int(handle.slot)].error
  if not d.ready or not vqHandleActive(d.slots, handle):
    return vbNotReady

  var state = notifyBeginRequest(toNotifyMode(d.mode), d.hybridPollBudget)
  var pollSpins = 0'u32
  if d.mode == vbmHybrid and state.phase == nphInterruptWait:
    d.stats.hybridFallbackCount =
      notifySatAdd(d.stats.hybridFallbackCount, 1'u64)
  while state.phase == nphPollWindow:
    if virtioBlkHasUsedEntry(d):
      discard observeAvailableCompletions(d, npPoll)
    let done = not vqHandleActive(d.slots, handle)
    let decision = notifyStep(state, done)
    if decision == ndComplete:
      notifyRecordPollSpins(d.stats, state.spinsUsed)
      if vqHandleCompleted(d.slots, handle):
        return d.slotMeta[int(handle.slot)].error
      return vbNotReady
    if decision == ndWaitInterrupt:
      pollSpins = state.spinsUsed
      notifyRecordPollSpins(d.stats, pollSpins)
      if d.mode == vbmHybrid:
        d.stats.hybridFallbackCount =
          notifySatAdd(d.stats.hybridFallbackCount, 1'u64)
      break
    pollSpins = state.spinsUsed
    if d.mode == vbmPoll and pollSpins >= d.pollSpinLimit:
      notifyRecordPollSpins(d.stats, pollSpins)
      return timeoutAndRecover(d)

  var waits = 0
  while vqHandleActive(d.slots, handle):
    discard deferredDrain(DeferredCapacity)
    if not vqHandleActive(d.slots, handle):
      break
    var wctx = WaitCtx(dev: addr d, handle: handle)
    let readyAlready =
      waitForInterruptUnless(handleWaitReady, cast[pointer](addr wctx))
    if not readyAlready:
      d.lastWakeTsc = readTsc()
    inc waits
    if waits > MaxInterruptWaits:
      return timeoutAndRecover(d)
  if vqHandleCompleted(d.slots, handle):
    return d.slotMeta[int(handle.slot)].error
  vbNotReady

proc virtioBlkReleaseHandle*(d: var VirtioBlkDevice,
                             handle: VirtioBlkHandle): VirtioBlkError =
  if not vqHandleCompleted(d.slots, handle):
    return vbNotReady
  if not vqReleaseSlot(d.slots, handle):
    return vbNotReady
  if d.primaryActive and d.primaryHandle.slot == handle.slot and
      d.primaryHandle.generation == handle.generation:
    d.primaryActive = false
  vbOk

proc virtioBlkSubmitRead*(d: var VirtioBlkDevice, sector: uint64,
                          sectorCount: uint32,
                          outHandle: var VirtioBlkHandle): VirtioBlkError =
  submitRequest(d, VirtioBlkReqIn, sector, sectorCount, true, false, nil,
    outHandle)

proc virtioBlkSubmitWrite*(d: var VirtioBlkDevice, sector: uint64,
                           sectorCount: uint32, inBuf: pointer,
                           outHandle: var VirtioBlkHandle): VirtioBlkError =
  submitRequest(d, VirtioBlkReqOut, sector, sectorCount, false, false,
    inBuf, outHandle)

proc virtioBlkSubmitFlush*(d: var VirtioBlkDevice,
                           outHandle: var VirtioBlkHandle): VirtioBlkError =
  submitRequest(d, VirtioBlkReqFlush, 0'u64, 0'u32, false, true, nil,
    outHandle)

proc virtioBlkCopyReadData*(d: VirtioBlkDevice,
                            handle: VirtioBlkHandle,
                            outBuf: pointer): VirtioBlkError =
  if not vqHandleCompleted(d.slots, handle):
    return vbNotReady
  let slot = int(handle.slot)
  if slot < 0 or slot >= VqMaxInflight or outBuf.isNil:
    return vbBadRequest
  if d.slotMeta[slot].error != vbOk:
    return d.slotMeta[slot].error
  let count = int(d.slotMeta[slot].sectorCount) * VirtioSectorSize
  let src = cast[ptr UncheckedArray[uint8]](d.frameVa[dataFrame(slot)])
  let dst = cast[ptr UncheckedArray[uint8]](outBuf)
  for i in 0 ..< count:
    dst[i] = src[i]
  vbOk

proc virtioBlkRead*(d: var VirtioBlkDevice, sector: uint64,
                    sectorCount: uint32, outBuf: pointer): VirtioBlkError =
  if outBuf.isNil:
    return vbBadRequest
  var handle: VirtioBlkHandle
  let submitErr = virtioBlkSubmitRead(d, sector, sectorCount, handle)
  if submitErr != vbOk:
    return submitErr
  let waitErr = virtioBlkWaitHandle(d, handle)
  var outcome = waitErr
  if vqHandleCompleted(d.slots, handle):
    if waitErr == vbOk:
      outcome = virtioBlkCopyReadData(d, handle, outBuf)
    discard virtioBlkReleaseHandle(d, handle)
  outcome

proc virtioBlkWrite*(d: var VirtioBlkDevice, sector: uint64,
                     sectorCount: uint32, inBuf: pointer): VirtioBlkError =
  if inBuf.isNil:
    return vbBadRequest
  var handle: VirtioBlkHandle
  let submitErr = virtioBlkSubmitWrite(d, sector, sectorCount, inBuf, handle)
  if submitErr != vbOk:
    return submitErr
  let waitErr = virtioBlkWaitHandle(d, handle)
  if vqHandleCompleted(d.slots, handle):
    discard virtioBlkReleaseHandle(d, handle)
  waitErr

proc virtioBlkFlush*(d: var VirtioBlkDevice): VirtioBlkError =
  var handle: VirtioBlkHandle
  let submitErr = virtioBlkSubmitFlush(d, handle)
  if submitErr != vbOk:
    return submitErr
  let waitErr = virtioBlkWaitHandle(d, handle)
  if vqHandleCompleted(d.slots, handle):
    discard virtioBlkReleaseHandle(d, handle)
  waitErr

proc virtioBlkSubmitReadSector*(d: var VirtioBlkDevice,
                                sector: uint64): VirtioBlkError =
  var handle: VirtioBlkHandle
  let err = virtioBlkSubmitRead(d, sector, 1'u32, handle)
  if err != vbOk:
    return err
  d.primaryActive = true
  d.primaryHandle = handle
  d.requestPending = true
  d.reqDone = false
  d.reqError = vbOk
  d.reqIsRead = true
  vbOk

proc virtioBlkSubmitWriteSector*(d: var VirtioBlkDevice, sector: uint64,
                                 inBuf: pointer): VirtioBlkError =
  var handle: VirtioBlkHandle
  let err = virtioBlkSubmitWrite(d, sector, 1'u32, inBuf, handle)
  if err != vbOk:
    return err
  d.primaryActive = true
  d.primaryHandle = handle
  d.requestPending = true
  d.reqDone = false
  d.reqError = vbOk
  d.reqIsRead = false
  vbOk

proc virtioBlkWaitCompletion*(d: var VirtioBlkDevice): VirtioBlkError =
  if not d.primaryActive:
    return vbNotReady
  let handle = d.primaryHandle
  let err = virtioBlkWaitHandle(d, handle)
  if d.primaryActive and d.primaryHandle.slot == handle.slot and
      d.primaryHandle.generation == handle.generation:
    d.reqError = err
    d.reqDone = true
    d.requestPending = false
    if vqHandleCompleted(d.slots, handle):
      discard virtioBlkReleaseHandle(d, handle)
  err

proc virtioBlkReadSector*(d: var VirtioBlkDevice, sector: uint64,
                          outBuf: pointer): VirtioBlkError =
  virtioBlkRead(d, sector, 1'u32, outBuf)

proc virtioBlkWriteSector*(d: var VirtioBlkDevice, sector: uint64,
                           inBuf: pointer): VirtioBlkError =
  virtioBlkWrite(d, sector, 1'u32, inBuf)

proc virtioBlkDeviceCompleted*(d: VirtioBlkDevice): bool =
  if d.slots.vqActiveCount == 0:
    return false
  virtioBlkHasUsedEntry(d)

proc virtioBlkInflightCount*(d: VirtioBlkDevice): int {.inline.} =
  d.slots.vqActiveCount

proc virtioBlkOccupiedCount*(d: VirtioBlkDevice): int {.inline.} =
  d.slots.vqOccupiedCount

proc virtioBlkStallNextForTest*(d: var VirtioBlkDevice) =
  ## Test-only hook: publish the next request's descriptors and lease refs but
  ## skip the queue notification so its completion never arrives.
  d.stallNextForTest = true

proc virtioBlkSetPollLimitForTest*(d: var VirtioBlkDevice,
                                   limit: uint32) =
  ## Test-only hook: shorten the poll-mode spin limit before a timeout test.
  d.pollSpinLimit = limit

proc virtioBlkMaskCompletionIrq*(d: var VirtioBlkDevice): IrqError =
  if not d.irqOwned:
    return ieBadState
  irqMask(d.irqHandle)

proc virtioBlkUnmaskCompletionIrq*(d: var VirtioBlkDevice): IrqError =
  if not d.irqOwned:
    return ieBadState
  irqUnmask(d.irqHandle)

proc virtioBlkIrqVector*(d: VirtioBlkDevice): uint8 =
  if not d.irqOwned:
    return 0'u8
  irqVector(d.irqHandle)

proc virtioBlkNotifySnapshot*(d: var VirtioBlkDevice): NotifyStats =
  var guard = irqLock()
  result = d.stats
  irqUnlock(guard)

proc virtioBlkShutdown*(d: var VirtioBlkDevice) =
  ## Idempotent teardown: mask/quiesce the owned IRQ, reset and retire every
  ## lease, drain deferred work, release frames and close the transport.
  discard teardownDevice(d, false)
