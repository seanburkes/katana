## Modern VirtIO 1.x block driver with one static split virtqueue.
##
## Poll mode is the reference path: completions are observed by spinning on the
## used ring. Interrupt mode claims one IRQ ownership object, routes queue 0
## through MSI-X vector 0, and splits completion handling: the top half only
## reads the device ISR status and enqueues a deferred item; the used-ring
## observation, DMA lease completion, and result validation run in task context.
## Both modes keep all DMA frames leased until the device reset barrier is
## confirmed.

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

const
  VirtioSectorSize* = 512
  VirtioBlkReqIn = 0'u32
  VirtioBlkReqOut = 1'u32
  VirtioBlkStatusOk = 0'u8
  VirtioBlkStatusIoErr = 1'u8
  VirtioBlkStatusUnsupp = 2'u8
  VirtioBlkStatusErr = 3'u8
  MaxQueueSize = 8'u16
  RingFrameDesc = 0
  RingFrameAvail = 1
  RingFrameUsed = 2
  RingFrameReq = 3
  RingFrameData = 4
  RingFrameCount = 5
  DescNext = 1'u16
  DescWrite = 2'u16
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
    vbIrqMaskFailed

  VirtioBlkDevice* = object
    transport*: VirtioTransport
    capacitySectors*: uint64
    qsize*: uint16
    mode*: VirtioBlkMode
    hybridPollBudget*: uint32
    ready*: bool
    frames: array[RingFrameCount, DmaLease]
    frameVa: array[RingFrameCount, uint64]
    notifyAddr: uint64
    availIdx: uint16
    lastUsedIdx: uint16
    lastUsedLen*: uint32

    irqHandle: IrqHandle
    msix*: MsixTable
    irqOwned*: bool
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

proc resetAndRetire(d: var VirtioBlkDevice): bool =
  ## Reset the device and wait for status 0. Only then is the retirement
  ## barrier real: confirm it on every lease so queued references are cleared.
  if not d.transport.opened:
    return false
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

proc cleanupFailedInit(d: var VirtioBlkDevice) =
  d.ready = false
  if d.irqOwned and irqStateOf(d.irqHandle) == irqStateActive:
    discard irqMask(d.irqHandle)
  if d.msix.mapped:
    discard msixDisable(d.msix)
  if d.transport.opened:
    discard resetAndRetire(d)
  if d.irqOwned:
    if irqStateOf(d.irqHandle) == irqStateMasked:
      discard irqRelease(d.irqHandle)
    d.irqOwned = false
  if d.msix.mapped:
    msixClose(d.msix)
  releaseFrames(d)
  virtioTransportClose(d.transport)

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

proc observeCompletion(d: var VirtioBlkDevice,
                       path: NotifyPath): VirtioBlkError

proc toNotifyMode(mode: VirtioBlkMode): NotifyMode {.inline.} =
  case mode
  of vbmPoll: nmPoll
  of vbmInterrupt: nmInterrupt
  of vbmHybrid: nmHybrid

proc recordTopHalf(d: ptr VirtioBlkDevice, entryTsc: uint64) {.inline.} =
  let stop = readTsc()
  notifyRecordTopHalf(d.stats, notifyElapsed(entryTsc, stop))

proc virtioBlkDeferredComplete(ctx: pointer, entryTsc: uint64) {.nimcall.} =
  if ctx.isNil:
    return
  let d = cast[ptr VirtioBlkDevice](ctx)
  if not d.ready or not d.requestPending:
    d.ignoredDeferredCount = d.ignoredDeferredCount + 1'u64
    d.completionQueued = false
    return
  let err = observeCompletion(d[], npInterrupt)
  if err == vbNotReady:
    # The interrupt raced ahead of used-ring publication; keep the request
    # pending and retry the deferred observation with the original timestamp.
    d.earlyIrqRetryCount = d.earlyIrqRetryCount + 1'u64
    if not deferredEnqueue(virtioBlkDeferredComplete, ctx, entryTsc):
      d.completionQueued = false
      d.deferredDropCount = d.deferredDropCount + 1'u64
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
  if not d.ready or not d.requestPending:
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

  # Only VIRTIO_F_VERSION_1 (bit 32 of the device feature space) is accepted.
  virtioCommonWrite32(d.transport, VirtioCommonDeviceFeatureSelect, 0'u32)
  discard virtioCommonRead32(d.transport, VirtioCommonDeviceFeature)
  virtioCommonWrite32(d.transport, VirtioCommonDeviceFeatureSelect, 1'u32)
  let hiFeatures = virtioCommonRead32(d.transport, VirtioCommonDeviceFeature)
  if (hiFeatures and (1'u32 shl VirtioFeatureVersion1Bit)) == 0'u32:
    cleanupFailedInit(d[])
    return vbFeatureUnsupported
  virtioCommonWrite32(d.transport, VirtioCommonGuestFeatureSelect, 0'u32)
  virtioCommonWrite32(d.transport, VirtioCommonGuestFeature, 0'u32)
  virtioCommonWrite32(d.transport, VirtioCommonGuestFeatureSelect, 1'u32)
  virtioCommonWrite32(d.transport, VirtioCommonGuestFeature, 1'u32)

  if virtioCommonRead16(d.transport, VirtioCommonNumQueues) == 0'u16:
    cleanupFailedInit(d[])
    return vbQueueSetupFailed
  virtioCommonWrite16(d.transport, VirtioCommonQueueSelect, 0'u16)
  let qmax = virtioCommonRead16(d.transport, VirtioCommonQueueSize)
  if qmax == 0'u16 or (qmax and (qmax - 1'u16)) != 0'u16:
    cleanupFailedInit(d[])
    return vbQueueSetupFailed
  d.qsize = if qmax >= MaxQueueSize: MaxQueueSize else: qmax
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

  virtioCommonWrite64(d.transport, VirtioCommonQueueDescLo, d.frames[RingFrameDesc].phys)
  virtioCommonWrite64(d.transport, VirtioCommonQueueAvailLo, d.frames[RingFrameAvail].phys)
  virtioCommonWrite64(d.transport, VirtioCommonQueueUsedLo, d.frames[RingFrameUsed].phys)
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

proc prepareRequest(d: var VirtioBlkDevice, reqType: uint32, sector: uint64,
                    isRead: bool, dataPtr: pointer): VirtioBlkError =
  if not d.ready:
    return vbNotReady
  if d.requestPending:
    return vbBusy
  if sector >= d.capacitySectors:
    return vbOutOfRange

  let reqVa = d.frameVa[RingFrameReq]
  let dataVa = d.frameVa[RingFrameData]
  let descVa = d.frameVa[RingFrameDesc]
  let availVa = d.frameVa[RingFrameAvail]
  let reqPhys = d.frames[RingFrameReq].phys
  let dataPhys = d.frames[RingFrameData].phys

  ramStoreU32(reqVa, reqType)
  ramStoreU32(reqVa + 4'u64, 0'u32)
  ramStoreU64(reqVa + 8'u64, sector)
  cast[ptr uint8](reqVa + 16'u64)[] = 0xFF'u8

  let buffer = cast[ptr UncheckedArray[uint8]](dataVa)
  if isRead:
    for i in 0 ..< 512:
      buffer[i] = 0'u8
  else:
    let src = cast[ptr UncheckedArray[uint8]](dataPtr)
    for i in 0 ..< 512:
      buffer[i] = src[i]

  ramStoreU64(descVa, reqPhys)
  ramStoreU32(descVa + 8'u64, 16'u32)
  ramStoreU16(descVa + 12'u64, DescNext)
  ramStoreU16(descVa + 14'u64, 1'u16)

  ramStoreU64(descVa + 16'u64, dataPhys)
  ramStoreU32(descVa + 24'u64, 512'u32)
  let dataFlags = if isRead: DescNext or DescWrite else: DescNext
  ramStoreU16(descVa + 28'u64, dataFlags)
  ramStoreU16(descVa + 30'u64, 2'u16)

  ramStoreU64(descVa + 32'u64, reqPhys + 16'u64)
  ramStoreU32(descVa + 40'u64, 1'u32)
  ramStoreU16(descVa + 44'u64, DescWrite)
  ramStoreU16(descVa + 46'u64, 0'u16)

  # Publish the descriptor chain's references before making the chain visible
  # to the device via the availability index and notify.
  if dmaLeasePublish(d.frames[RingFrameReq], 0'u16) != dleOk:
    return vbLeaseRejected
  if dmaLeasePublish(d.frames[RingFrameData], 0'u16) != dleOk:
    discard dmaLeaseComplete(d.frames[RingFrameReq], 0'u16)
    return vbLeaseRejected

  d.reqIsRead = isRead
  d.reqDone = false
  d.reqError = vbOk
  d.completionQueued = false
  d.requestPending = true
  d.lastWakeTsc = 0'u64
  notifyRecordRequest(d.stats, readTsc())

  let availSlot = d.availIdx and (d.qsize - 1'u16)
  ramStoreU16(availVa + 4'u64 + uint64(availSlot) * 2'u64, 0'u16)
  storeRelease16(cast[ptr uint16](availVa + 2'u64), d.availIdx + 1'u16)
  d.availIdx = d.availIdx + 1'u16
  virtioQueueNotify(d.transport, d.notifyAddr, 0'u16)
  vbOk

proc observeCompletion(d: var VirtioBlkDevice,
                       path: NotifyPath): VirtioBlkError =
  ## Task-context completion: observe the used entry, complete DMA lease
  ## references, validate the result, and mark the request done.
  if not d.requestPending:
    return vbNotReady
  let usedVa = d.frameVa[RingFrameUsed]
  let wantUsed = d.lastUsedIdx + 1'u16
  if loadAcquire16(cast[ptr uint16](usedVa + 2'u64)) != wantUsed:
    return vbNotReady
  let usedSlot = d.lastUsedIdx and (d.qsize - 1'u16)
  let elemVa = usedVa + 4'u64 + uint64(usedSlot) * 8'u64
  let usedId = ramLoadU32(elemVa)
  let usedLen = ramLoadU32(elemVa + 4'u64)
  d.lastUsedIdx = wantUsed
  d.lastUsedLen = usedLen
  d.requestPending = false
  d.completionQueued = false

  var outcome = vbOk
  if dmaLeaseComplete(d.frames[RingFrameReq], 0'u16) != dleOk:
    outcome = vbLeaseRejected
  elif dmaLeaseComplete(d.frames[RingFrameData], 0'u16) != dleOk:
    outcome = vbLeaseRejected
  elif usedId != 0'u32:
    outcome = vbBadUsedId
  elif usedLen != (if d.reqIsRead: 513'u32 else: 1'u32):
    outcome = vbBadUsedLen
  else:
    let reqVa = d.frameVa[RingFrameReq]
    let status = cast[ptr uint8](reqVa + 16'u64)[]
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
  let completionTsc = readTsc()
  notifyRecordCompletion(d.stats, path, outcome != vbOk,
    d.stats.lastSubmitTsc, completionTsc, wantUsed)
  d.reqError = outcome
  d.reqDone = true
  result = outcome

proc virtioBlkWaitReady(ctx: pointer): bool {.nimcall.} =
  if ctx.isNil:
    return true
  let d = cast[ptr VirtioBlkDevice](ctx)
  d.reqDone or deferredCount() > 0

proc virtioBlkDeviceCompleted*(d: VirtioBlkDevice): bool

proc beginRetireForTimeout(d: var VirtioBlkDevice): VirtioBlkError =
  discard dmaLeaseBeginRetire(d.frames[RingFrameReq])
  discard dmaLeaseBeginRetire(d.frames[RingFrameData])
  d.requestPending = false
  d.completionQueued = false
  d.reqDone = true
  d.reqError = vbTimeout
  d.ready = false
  notifyRecordTimeout(d.stats)
  vbTimeout

proc waitRequest(d: var VirtioBlkDevice): VirtioBlkError =
  if d.reqDone:
    return d.reqError
  if not d.requestPending:
    return vbNotReady

  var state = notifyBeginRequest(toNotifyMode(d.mode), d.hybridPollBudget)
  var pollSpins = 0'u32
  if d.mode == vbmHybrid and state.phase == nphInterruptWait:
    d.stats.hybridFallbackCount =
      notifySatAdd(d.stats.hybridFallbackCount, 1'u64)
  while state.phase == nphPollWindow:
    let decision = notifyStep(state, virtioBlkDeviceCompleted(d))
    if decision == ndComplete:
      notifyRecordPollSpins(d.stats, state.spinsUsed)
      return observeCompletion(d, npPoll)
    if decision == ndWaitInterrupt:
      pollSpins = state.spinsUsed
      notifyRecordPollSpins(d.stats, pollSpins)
      if d.mode == vbmHybrid:
        d.stats.hybridFallbackCount =
          notifySatAdd(d.stats.hybridFallbackCount, 1'u64)
      break
    pollSpins = state.spinsUsed
    if d.mode == vbmPoll and pollSpins >= PollSpins:
      notifyRecordPollSpins(d.stats, pollSpins)
      return beginRetireForTimeout(d)

  var waits = 0
  while not d.reqDone:
    discard deferredDrain(DeferredCapacity)
    if d.reqDone:
      break
    let readyAlready =
      waitForInterruptUnless(virtioBlkWaitReady, cast[pointer](addr d))
    if not readyAlready:
      d.lastWakeTsc = readTsc()
    inc waits
    if waits > MaxInterruptWaits:
      return beginRetireForTimeout(d)
  d.reqError

proc virtioBlkSubmitReadSector*(d: var VirtioBlkDevice,
                                sector: uint64): VirtioBlkError =
  prepareRequest(d, VirtioBlkReqIn, sector, true, nil)

proc virtioBlkSubmitWriteSector*(d: var VirtioBlkDevice, sector: uint64,
                                 inBuf: pointer): VirtioBlkError =
  prepareRequest(d, VirtioBlkReqOut, sector, false, inBuf)

proc virtioBlkWaitCompletion*(d: var VirtioBlkDevice): VirtioBlkError =
  waitRequest(d)

proc virtioBlkDeviceCompleted*(d: VirtioBlkDevice): bool =
  if not d.requestPending:
    return false
  let usedVa = d.frameVa[RingFrameUsed]
  let wantUsed = d.lastUsedIdx + 1'u16
  loadAcquire16(cast[ptr uint16](usedVa + 2'u64)) == wantUsed

proc virtioBlkReadSector*(d: var VirtioBlkDevice, sector: uint64,
                          outBuf: pointer): VirtioBlkError =
  let submitErr = virtioBlkSubmitReadSector(d, sector)
  if submitErr != vbOk:
    return submitErr
  let waitErr = virtioBlkWaitCompletion(d)
  if waitErr != vbOk:
    return waitErr
  let src = cast[ptr UncheckedArray[uint8]](d.frameVa[RingFrameData])
  let dst = cast[ptr UncheckedArray[uint8]](outBuf)
  for i in 0 ..< 512:
    dst[i] = src[i]
  vbOk

proc virtioBlkWriteSector*(d: var VirtioBlkDevice, sector: uint64,
                           inBuf: pointer): VirtioBlkError =
  let submitErr = virtioBlkSubmitWriteSector(d, sector, inBuf)
  if submitErr != vbOk:
    return submitErr
  virtioBlkWaitCompletion(d)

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

proc virtioBlkShutdown*(d: var VirtioBlkDevice) =
  d.ready = false
  let vector = if d.irqOwned: irqVector(d.irqHandle) else: 0'u8
  if d.irqOwned and irqStateOf(d.irqHandle) == irqStateActive:
    discard irqMask(d.irqHandle)
  if d.msix.mapped:
    discard msixDisable(d.msix)
  if d.transport.opened:
    discard resetAndRetire(d)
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
