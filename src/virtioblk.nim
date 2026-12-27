## Poll-first modern VirtIO 1.x block driver with one static split virtqueue.
##
## Rings and request/data buffers are physical frames leased from memory.nim,
## handed to the device as physical addresses, and kept leased until the
## device is reset. No interrupts are used; completions are polled from the
## used ring with explicit acquire/release ordering.

import ./address
import ./memory
import ./pci
import ./virtio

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

type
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
    vbLeaseRejected

  VirtioBlkDevice* = object
    transport*: VirtioTransport
    capacitySectors*: uint64
    qsize*: uint16
    ready*: bool
    frames: array[RingFrameCount, DmaLease]
    frameVa: array[RingFrameCount, uint64]
    notifyAddr: uint64
    availIdx: uint16
    lastUsedIdx: uint16
    lastUsedLen*: uint32

proc mmioWrite16(address: uint64, value: uint16)
  {.importc: "katana_mmio_write16", cdecl.}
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
  if d.transport.opened:
    discard resetAndRetire(d)
  d.ready = false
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

proc virtioBlkInit*(pciDev: PciDevice,
                    outDev: var VirtioBlkDevice): VirtioBlkError =
  outDev = VirtioBlkDevice()
  var d: VirtioBlkDevice
  var t: VirtioTransport
  if virtioTransportOpen(pciDev, t) != vtOk:
    return vbTransportFailed
  d.transport = t

  if not readDeviceCapacity(d.transport, d.capacitySectors):
    cleanupFailedInit(d)
    return vbBadDeviceConfig
  if d.capacitySectors == 0'u64:
    cleanupFailedInit(d)
    return vbNoCapacity
  if not allocDmaFrames(d):
    cleanupFailedInit(d)
    return vbDmaAllocFailed

  # Reset status and wait for the device to acknowledge completion.
  virtioCommonWrite8(d.transport, VirtioCommonDeviceStatus, 0'u8)
  var resetSpins = 10_000'u32
  while virtioCommonRead8(d.transport, VirtioCommonDeviceStatus) != 0'u8:
    if resetSpins == 0'u32:
      cleanupFailedInit(d)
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
    cleanupFailedInit(d)
    return vbFeatureUnsupported
  virtioCommonWrite32(d.transport, VirtioCommonGuestFeatureSelect, 0'u32)
  virtioCommonWrite32(d.transport, VirtioCommonGuestFeature, 0'u32)
  virtioCommonWrite32(d.transport, VirtioCommonGuestFeatureSelect, 1'u32)
  virtioCommonWrite32(d.transport, VirtioCommonGuestFeature, 1'u32)

  if virtioCommonRead16(d.transport, VirtioCommonNumQueues) == 0'u16:
    cleanupFailedInit(d)
    return vbQueueSetupFailed
  virtioCommonWrite16(d.transport, VirtioCommonQueueSelect, 0'u16)
  let qmax = virtioCommonRead16(d.transport, VirtioCommonQueueSize)
  if qmax == 0'u16 or (qmax and (qmax - 1'u16)) != 0'u16:
    cleanupFailedInit(d)
    return vbQueueSetupFailed
  d.qsize = if qmax >= MaxQueueSize: MaxQueueSize else: qmax
  virtioCommonWrite16(d.transport, VirtioCommonQueueSize, d.qsize)
  virtioCommonWrite16(d.transport, VirtioCommonQueueMsixVector, 0xFFFF'u16)
  virtioCommonWrite64(d.transport, VirtioCommonQueueDescLo, d.frames[RingFrameDesc].phys)
  virtioCommonWrite64(d.transport, VirtioCommonQueueAvailLo, d.frames[RingFrameAvail].phys)
  virtioCommonWrite64(d.transport, VirtioCommonQueueUsedLo, d.frames[RingFrameUsed].phys)
  virtioCommonWrite16(d.transport, VirtioCommonQueueEnable, 1'u16)
  if virtioCommonRead16(d.transport, VirtioCommonQueueEnable) != 1'u16:
    cleanupFailedInit(d)
    return vbQueueSetupFailed
  for i in RingFrameDesc .. RingFrameUsed:
    if dmaLeasePublish(d.frames[i], DmaQueueRef) != dleOk:
      cleanupFailedInit(d)
      return vbLeaseRejected
  let notifyOff = virtioCommonRead16(d.transport, VirtioCommonQueueNotifyOff)
  if virtioNotifyAddress(d.transport, notifyOff, d.notifyAddr) != vtOk:
    cleanupFailedInit(d)
    return vbQueueSetupFailed

  virtioCommonWrite8(d.transport, VirtioCommonDeviceStatus,
    VirtioStatusAcknowledge or VirtioStatusDriver or VirtioStatusFeaturesOk)
  let featureStatus = virtioCommonRead8(d.transport,
    VirtioCommonDeviceStatus)
  if (featureStatus and VirtioStatusFeaturesOk) == 0'u8:
    cleanupFailedInit(d)
    return vbFeaturesRejected

  var command = 0'u16
  if virtioTransportEnableBusMaster(d.transport, command) != vtOk:
    cleanupFailedInit(d)
    return vbCommandFailed
  virtioCommonWrite8(d.transport, VirtioCommonDeviceStatus,
    VirtioStatusAcknowledge or VirtioStatusDriver or VirtioStatusFeaturesOk or
    VirtioStatusDriverOk)
  let driverStatus = virtioCommonRead8(d.transport,
    VirtioCommonDeviceStatus)
  if (driverStatus and VirtioStatusDriverOk) == 0'u8:
    cleanupFailedInit(d)
    return vbStatusFailed

  d.ready = true
  outDev = d
  vbOk

proc submitRequest(d: var VirtioBlkDevice, reqType: uint32, sector: uint64,
                   isRead: bool, dataPtr: pointer,
                   outUsedLen: var uint32): VirtioBlkError =
  if not d.ready:
    return vbNotReady
  if sector >= d.capacitySectors:
    return vbOutOfRange

  let reqVa = d.frameVa[RingFrameReq]
  let dataVa = d.frameVa[RingFrameData]
  let descVa = d.frameVa[RingFrameDesc]
  let availVa = d.frameVa[RingFrameAvail]
  let usedVa = d.frameVa[RingFrameUsed]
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

  let availSlot = d.availIdx and (d.qsize - 1'u16)
  ramStoreU16(availVa + 4'u64 + uint64(availSlot) * 2'u64, 0'u16)
  storeRelease16(cast[ptr uint16](availVa + 2'u64), d.availIdx + 1'u16)
  d.availIdx = d.availIdx + 1'u16
  mmioWrite16(d.notifyAddr, 0'u16)

  let wantUsed = d.lastUsedIdx + 1'u16
  var spins = PollSpins
  while loadAcquire16(cast[ptr uint16](usedVa + 2'u64)) != wantUsed:
    if spins == 0'u32:
      # The descriptors are still queued. Stop the queue from accepting more
      # work and wait for a reset barrier before these frames can be released.
      discard dmaLeaseBeginRetire(d.frames[RingFrameReq])
      discard dmaLeaseBeginRetire(d.frames[RingFrameData])
      d.ready = false
      return vbTimeout
    dec spins
  let usedSlot = d.lastUsedIdx and (d.qsize - 1'u16)
  let elemVa = usedVa + 4'u64 + uint64(usedSlot) * 8'u64
  let usedId = ramLoadU32(elemVa)
  let usedLen = ramLoadU32(elemVa + 4'u64)
  d.lastUsedIdx = wantUsed
  d.lastUsedLen = usedLen
  if dmaLeaseComplete(d.frames[RingFrameReq], 0'u16) != dleOk:
    return vbLeaseRejected
  if dmaLeaseComplete(d.frames[RingFrameData], 0'u16) != dleOk:
    return vbLeaseRejected
  if usedId != 0'u32:
    return vbBadUsedId
  outUsedLen = usedLen
  let expectedLen = if isRead: 513'u32 else: 1'u32
  if usedLen != expectedLen:
    return vbBadUsedLen

  let status = cast[ptr uint8](reqVa + 16'u64)[]
  case status
  of VirtioBlkStatusOk:
    vbOk
  of VirtioBlkStatusIoErr:
    vbDeviceIoError
  of VirtioBlkStatusUnsupp:
    vbDeviceUnsupported
  of VirtioBlkStatusErr:
    vbDeviceError
  else:
    vbBadStatus

proc virtioBlkReadSector*(d: var VirtioBlkDevice, sector: uint64,
                          outBuf: pointer): VirtioBlkError =
  var usedLen = 0'u32
  let err = submitRequest(d, VirtioBlkReqIn, sector, true, nil, usedLen)
  if err != vbOk:
    return err
  let src = cast[ptr UncheckedArray[uint8]](d.frameVa[RingFrameData])
  let dst = cast[ptr UncheckedArray[uint8]](outBuf)
  for i in 0 ..< 512:
    dst[i] = src[i]
  vbOk

proc virtioBlkWriteSector*(d: var VirtioBlkDevice, sector: uint64,
                           inBuf: pointer): VirtioBlkError =
  var usedLen = 0'u32
  submitRequest(d, VirtioBlkReqOut, sector, false, inBuf, usedLen)

proc virtioBlkShutdown*(d: var VirtioBlkDevice) =
  if d.transport.opened:
    discard resetAndRetire(d)
  d.ready = false
  releaseFrames(d)
  virtioTransportClose(d.transport)
