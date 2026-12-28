## Single I/O APIC driver: map the MMIO window, discover redirection capacity,
## route legacy GSIs to allocated IDT vectors, and mask/unmask entries.

import ./address
import ./exceptions
import ./paging
import ./va

const
  IoApicRegSelect = 0x00'u32
  IoApicRegWindow = 0x10'u32

  IoApicRegId = 0x00'u32
  IoApicRegVersion = 0x01'u32
  IoApicRegRedirBase = 0x10'u32

  RedirMask = 1'u32 shl 16
  RedirEdge = 0'u32 shl 15
  RedirLevel = 1'u32 shl 15
  RedirActiveHigh = 0'u32 shl 13
  RedirActiveLow = 1'u32 shl 13

type
  IoApicError* = enum
    iaOk,
    iaBadBase,
    iaNoIoApic,
    iaMmioMapFailed,
    iaBadVersion,
    iaBadGsi,
    iaNotReady

var
  ioApicReadyValue = false
  ioApicBaseVa = 0'u64
  ioApicGsiBaseValue = 0'u32
  ioApicMaxEntryValue = 0'u32
  ioApicIdValue = 0'u8

proc mmioRead32(address: uint64): uint32
  {.importc: "katana_mmio_read32", cdecl.}
proc mmioWrite32(address: uint64, value: uint32)
  {.importc: "katana_mmio_write32", cdecl.}

proc selectReg(reg: uint32) {.inline.} =
  mmioWrite32(ioApicBaseVa + uint64(IoApicRegSelect), reg)

proc readReg(reg: uint32): uint32 =
  selectReg(reg)
  mmioRead32(ioApicBaseVa + uint64(IoApicRegWindow))

proc writeReg(reg: uint32, value: uint32) =
  selectReg(reg)
  mmioWrite32(ioApicBaseVa + uint64(IoApicRegWindow), value)

proc ioapicInit*(phys: uint64, gsiBase: uint32): IoApicError =
  if ioApicReadyValue:
    return iaOk
  if phys == 0'u64:
    return iaNoIoApic
  if not isPageAligned(phys):
    return iaBadBase
  var window: VaWindow
  if vaAlloc(PageSize, PageSize, window) != vaOk:
    return iaMmioMapFailed
  if mapMmioRange(window.base, phys, PageSize) != pgOk:
    discard vaRelease(window)
    return iaMmioMapFailed
  ioApicBaseVa = window.base
  let version = readReg(IoApicRegVersion)
  let maxEntry = (version shr 16) and 0xFF'u32
  if version == 0'u32 or maxEntry == 0'u32:
    discard vaRelease(window)
    ioApicBaseVa = 0'u64
    return iaBadVersion
  ioApicIdValue = uint8((readReg(IoApicRegId) shr 24) and 0xF'u32)
  ioApicGsiBaseValue = gsiBase
  ioApicMaxEntryValue = maxEntry
  # Mask every redirection entry before any vector is programmed.
  var i = 0'u32
  while i <= maxEntry:
    let reg = IoApicRegRedirBase + i * 2'u32
    writeReg(reg + 1'u32, 0'u32)
    writeReg(reg, RedirMask)
    i = i + 1'u32
  ioApicReadyValue = true
  iaOk

proc ioapicRouteGsiEx*(gsi: uint32, vector: uint8, destApicId: uint8,
    activeLow, levelTriggered: bool): IoApicError =
  if not ioApicReadyValue:
    return iaNotReady
  if gsi < ioApicGsiBaseValue:
    return iaBadGsi
  let pin = gsi - ioApicGsiBaseValue
  if pin > ioApicMaxEntryValue:
    return iaBadGsi
  if vector < 32'u8:
    return iaBadGsi
  let reg = IoApicRegRedirBase + pin * 2'u32
  let low = (if activeLow: RedirActiveLow else: RedirActiveHigh) or
    (if levelTriggered: RedirLevel else: RedirEdge) or
    RedirMask or uint32(vector)
  var guard = irqLock()
  writeReg(reg + 1'u32, uint32(destApicId) shl 24)
  writeReg(reg, low)
  irqUnlock(guard)
  iaOk

proc ioapicRouteGsi*(gsi: uint32, vector: uint8,
    destApicId: uint8): IoApicError =
  ioapicRouteGsiEx(gsi, vector, destApicId, false, false)

proc ioapicSetGsiMasked*(gsi: uint32, masked: bool): bool =
  if not ioApicReadyValue or gsi < ioApicGsiBaseValue:
    return false
  let pin = gsi - ioApicGsiBaseValue
  if pin > ioApicMaxEntryValue:
    return false
  let reg = IoApicRegRedirBase + pin * 2'u32
  var guard = irqLock()
  var low = readReg(reg)
  if masked:
    low = low or RedirMask
  else:
    low = low and not RedirMask
  writeReg(reg, low)
  irqUnlock(guard)
  true

proc ioapicReady*(): bool {.inline.} =
  ioApicReadyValue

proc ioapicGsiBase*(): uint32 {.inline.} =
  ioApicGsiBaseValue

proc ioapicMaxEntry*(): uint32 {.inline.} =
  ioApicMaxEntryValue

proc ioapicPhysId*(): uint8 {.inline.} =
  ioApicIdValue

proc ioapicReadRedirLow*(pin: uint32): uint32 =
  if not ioApicReadyValue or pin > ioApicMaxEntryValue:
    return 0'u32
  readReg(IoApicRegRedirBase + pin * 2'u32)

proc ioapicReadRedirHigh*(pin: uint32): uint32 =
  if not ioApicReadyValue or pin > ioApicMaxEntryValue:
    return 0'u32
  readReg(IoApicRegRedirBase + pin * 2'u32 + 1'u32)
