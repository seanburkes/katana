## Modern VirtIO 1.x PCI device transport discovery and BAR mapping.
##
## Requires the four modern vendor capabilities (common, notify, ISR, device)
## and maps their memory BARs uncacheable in allocated kernel VA windows.
## Legacy I/O-port transport is intentionally unsupported.

import ./pci
import ./address
import ./paging
import ./va

const
  VirtioPciCapIdVendor* = 0x09'u8
  VirtioPciCapCommonCfg* = 1'u8
  VirtioPciCapNotifyCfg* = 2'u8
  VirtioPciCapIsrCfg* = 3'u8
  VirtioPciCapDeviceCfg* = 4'u8

  VirtioCommonDeviceFeatureSelect* = 0'u32
  VirtioCommonDeviceFeature* = 4'u32
  VirtioCommonGuestFeatureSelect* = 8'u32
  VirtioCommonGuestFeature* = 12'u32
  VirtioCommonMsixConfig* = 16'u32
  VirtioCommonNumQueues* = 18'u32
  VirtioCommonDeviceStatus* = 20'u32
  VirtioCommonConfigGeneration* = 21'u32
  VirtioCommonQueueSelect* = 22'u32
  VirtioCommonQueueSize* = 24'u32
  VirtioCommonQueueMsixVector* = 26'u32
  VirtioCommonQueueEnable* = 28'u32
  VirtioCommonQueueNotifyOff* = 30'u32
  VirtioCommonQueueDescLo* = 32'u32
  VirtioCommonQueueDescHi* = 36'u32
  VirtioCommonQueueAvailLo* = 40'u32
  VirtioCommonQueueAvailHi* = 44'u32
  VirtioCommonQueueUsedLo* = 48'u32
  VirtioCommonQueueUsedHi* = 52'u32

  VirtioStatusAcknowledge* = 1'u8
  VirtioStatusDriver* = 2'u8
  VirtioStatusDriverOk* = 4'u8
  VirtioStatusFeaturesOk* = 8'u8
  VirtioStatusFailed* = 128'u8
  VirtioFeatureVersion1Bit* = 0'u32 # bit 32 overall: word 1 bit 0

type
  VirtioTransportError* = enum
    vtOk,
    vtNotInitialized,
    vtNoCapabilities,
    vtMissingCapability,
    vtBadCapability,
    vtBadBar,
    vtBarMapFailed,
    vtCommandFailed,
    vtBadLayout

  VirtioTransport* = object
    dev*: PciDevice
    barVa*: array[6, uint64]
    barMapped*: array[6, bool]
    barMapSize*: array[6, uint64]
    barSize*: array[6, uint64]
    barWindow*: array[6, VaWindow]
    originalCommand*: uint16
    commonVa*: uint64
    notifyVa*: uint64
    notifyLength*: uint32
    notifyMultiplier*: uint32
    isrVa*: uint64
    deviceVa*: uint64
    deviceLength*: uint32
    notifyBar*: uint8
    opened*: bool

proc mmioRead8(address: uint64): uint8
  {.importc: "katana_mmio_read8", cdecl.}
proc mmioRead16(address: uint64): uint16
  {.importc: "katana_mmio_read16", cdecl.}
proc mmioRead32(address: uint64): uint32
  {.importc: "katana_mmio_read32", cdecl.}
proc mmioWrite8(address: uint64, value: uint8)
  {.importc: "katana_mmio_write8", cdecl.}
proc mmioWrite16(address: uint64, value: uint16)
  {.importc: "katana_mmio_write16", cdecl.}
proc mmioWrite32(address: uint64, value: uint32)
  {.importc: "katana_mmio_write32", cdecl.}

proc unmapRange(va, size: uint64) =
  var offset = 0'u64
  while offset < size:
    discard unmapPage(va + offset)
    offset += PageSize

proc closeOpenBars(t: var VirtioTransport) =
  for bar in 0 ..< 6:
    if t.barMapped[bar]:
      unmapRange(t.barVa[bar], t.barMapSize[bar])
      discard vaRelease(t.barWindow[bar])
      t.barMapped[bar] = false
      t.barMapSize[bar] = 0'u64
      t.barVa[bar] = 0'u64
      t.barWindow[bar] = VaWindow()

proc virtioTransportClose*(t: var VirtioTransport) =
  if not t.opened:
    return
  closeOpenBars(t)
  discard pciWriteCommand(t.dev, t.originalCommand)
  t.opened = false

proc pickCaps(dev: PciDevice, outCaps: var array[4, PciCapability],
              outFound: var array[4, bool]): VirtioTransportError =
  var caps: array[MaxPciCaps, PciCapability]
  var capCount = 0
  let err = pciGetCapabilities(dev, caps, capCount)
  if err != pcOk:
    return vtBadCapability
  for i in 0 ..< capCount:
    let c = caps[i]
    if c.capId != VirtioPciCapIdVendor:
      continue
    if c.cfgType >= VirtioPciCapCommonCfg and c.cfgType <= VirtioPciCapDeviceCfg:
      let idx = int(c.cfgType) - 1
      if not outFound[idx]:
        outCaps[idx] = c
        outFound[idx] = true
  for i in 0 ..< 4:
    if not outFound[i]:
      return vtMissingCapability
  vtOk

proc virtioTransportOpen*(dev: PciDevice,
                          outTransport: var VirtioTransport): VirtioTransportError =
  outTransport = VirtioTransport(dev: dev)
  var caps: array[4, PciCapability]
  var found: array[4, bool]
  let capErr = pickCaps(dev, caps, found)
  if capErr != vtOk:
    return capErr

  for i in 0 ..< 4:
    let c = caps[i]
    if c.bar >= 6'u8:
      return vtBadCapability
    if c.capLength == 0'u32:
      return vtBadCapability
    if c.cfgType == VirtioPciCapNotifyCfg and c.capLength < 20'u32:
      return vtBadCapability
    if c.cfgType == VirtioPciCapCommonCfg and c.capLength < 56'u32:
      return vtBadCapability

  var bars: array[6, PciBar]
  if pciProbeBars(dev, bars) != pcOk:
    return vtBadBar

  for i in 0 ..< 4:
    let c = caps[i]
    let b = bars[int(c.bar)]
    if not b.present or b.isIo or b.address == 0'u64 or b.size == 0'u64:
      return vtBadBar
    if uint64(c.capOffset) > 0xFFFFFFFFFFFFFFFF'u64 - uint64(c.capLength):
      return vtBadCapability
    if uint64(c.capOffset) + uint64(c.capLength) > b.size:
      return vtBadCapability

  # Map each distinct BAR needed by a capability once.
  for i in 0 ..< 4:
    let c = caps[i]
    let bar = int(c.bar)
    if outTransport.barMapped[bar]:
      continue
    let b = bars[bar]
    if b.size > 0xFFFFFFFFFFFF0000'u64:
      closeOpenBars(outTransport)
      return vtBadBar
    let mapSize = alignUpPage(b.size)
    var window: VaWindow
    if vaAlloc(mapSize, PageSize, window) != vaOk:
      closeOpenBars(outTransport)
      return vtBarMapFailed
    if mapMmioRange(window.base, b.address, mapSize) != pgOk:
      discard vaRelease(window)
      closeOpenBars(outTransport)
      return vtBarMapFailed
    outTransport.barMapped[bar] = true
    outTransport.barVa[bar] = window.base
    outTransport.barMapSize[bar] = mapSize
    outTransport.barSize[bar] = b.size
    outTransport.barWindow[bar] = window

  outTransport.commonVa = outTransport.barVa[int(caps[0].bar)] +
    uint64(caps[0].capOffset)
  outTransport.notifyVa = outTransport.barVa[int(caps[1].bar)] +
    uint64(caps[1].capOffset)
  outTransport.notifyLength = caps[1].capLength
  outTransport.notifyMultiplier = caps[1].notifyMultiplier
  outTransport.notifyBar = caps[1].bar
  outTransport.isrVa = outTransport.barVa[int(caps[2].bar)] +
    uint64(caps[2].capOffset)
  outTransport.deviceVa = outTransport.barVa[int(caps[3].bar)] +
    uint64(caps[3].capOffset)
  outTransport.deviceLength = caps[3].capLength

  var original = 0'u16
  if pciReadCommand(dev, original) != pcOk:
    closeOpenBars(outTransport)
    return vtCommandFailed
  outTransport.originalCommand = original
  var enabled = 0'u16
  if pciSetCommandBits(dev, PciCommandMemory, enabled) != pcOk:
    closeOpenBars(outTransport)
    return vtCommandFailed
  outTransport.opened = true
  vtOk

proc virtioTransportEnableBusMaster*(t: VirtioTransport,
                                     outCommand: var uint16): VirtioTransportError =
  if not t.opened:
    return vtNotInitialized
  if pciSetCommandBits(t.dev, PciCommandMemory or PciCommandBusMaster,
      outCommand) != pcOk:
    return vtCommandFailed
  vtOk

proc virtioCommonRead8*(t: VirtioTransport, off: uint32): uint8 {.inline.} =
  mmioRead8(t.commonVa + uint64(off))

proc virtioCommonRead16*(t: VirtioTransport, off: uint32): uint16 {.inline.} =
  mmioRead16(t.commonVa + uint64(off))

proc virtioCommonRead32*(t: VirtioTransport, off: uint32): uint32 {.inline.} =
  mmioRead32(t.commonVa + uint64(off))

proc virtioCommonWrite8*(t: VirtioTransport, off: uint32,
                         value: uint8) {.inline.} =
  mmioWrite8(t.commonVa + uint64(off), value)

proc virtioCommonWrite16*(t: VirtioTransport, off: uint32,
                          value: uint16) {.inline.} =
  mmioWrite16(t.commonVa + uint64(off), value)

proc virtioCommonWrite32*(t: VirtioTransport, off: uint32,
                          value: uint32) {.inline.} =
  mmioWrite32(t.commonVa + uint64(off), value)

proc virtioCommonWrite64*(t: VirtioTransport, off: uint32,
                          value: uint64) {.inline.} =
  mmioWrite32(t.commonVa + uint64(off), uint32(value and 0xFFFFFFFF'u64))
  mmioWrite32(t.commonVa + uint64(off) + 4'u64, uint32(value shr 32))

proc virtioDeviceRead32*(t: VirtioTransport, off: uint32): uint32 {.inline.} =
  mmioRead32(t.deviceVa + uint64(off))

proc virtioIsrRead*(t: VirtioTransport): uint8 {.inline.} =
  mmioRead8(t.isrVa)

proc virtioNotifyAddress*(t: VirtioTransport, notifyOff: uint16,
                          outAddr: var uint64): VirtioTransportError =
  if not t.opened:
    return vtNotInitialized
  let delta = uint64(notifyOff) * uint64(t.notifyMultiplier)
  if delta > 0xFFFFFFFFFFFFFFFF'u64 - 2'u64 or
      delta + 2'u64 > uint64(t.notifyLength):
    return vtBadLayout
  outAddr = t.notifyVa + delta
  vtOk

proc virtioQueueNotify*(t: VirtioTransport, queueNotifyAddr: uint64,
                        queueIndex: uint16) {.inline.} =
  ## Notify one queue through the common notification window; queue 0 uses the
  ## address resolved by virtioNotifyAddress() directly.
  let offset = uint64(queueIndex) * uint64(t.notifyMultiplier)
  mmioWrite16(queueNotifyAddr + offset, 0'u16)
