## PCI MSI-X capability discovery and table programming for one device.
##
## The MSI-X table lives in a BAR window supplied by the PCI capability. This
## module validates the capability against the probed BAR, maps only the pages
## covering the table at a per-BDF fixed kernel VA, and exposes per-vector
## mask/unmask, message programming, and function enable/disable with readback
## checks. Interrupt delivery itself is owned by src/irq.nim.

import ./address
import ./paging
import ./pci

const
  MsixVaBase* = 0x0000005400000000'u64
  MsixVaStride = 0x10000'u64
  MsixControlEnable* = 1'u16 shl 15
  MsixControlFunctionMask* = 1'u16 shl 14
  MsixVectorControlMask* = 1'u32 shl 0
  MsixMsiAddressBase* = 0xFEE00000'u32
  MsixEntrySize = 16'u64

type
  MsixError* = enum
    msixOk,
    msixNotPresent,
    msixBadCapability,
    msixBadBar,
    msixBadVector,
    msixMapFailed,
    msixNotMapped,
    msixConfigFailed,
    msixReadbackFailed

  MsixTable* = object
    dev*: PciDevice
    cap*: PciMsixCapability
    tableVa*: uint64
    mapVa*: uint64
    mapSize*: uint64
    barIndex*: uint8
    mapped*: bool

proc mmioRead32(address: uint64): uint32
  {.importc: "katana_mmio_read32", cdecl.}
proc mmioWrite32(address: uint64, value: uint32)
  {.importc: "katana_mmio_write32", cdecl.}

proc unmapRange(va, size: uint64) =
  var offset = 0'u64
  while offset < size:
    discard unmapPage(va + offset)
    offset += PageSize

proc bdfSlot(dev: PciDevice): uint64 {.inline.} =
  (uint64(dev.bus) shl 8) or (uint64(dev.dev) shl 3) or uint64(dev.fn)

proc msixOpen*(dev: PciDevice, outTable: var MsixTable): MsixError =
  outTable = MsixTable(dev: dev)
  var cap: PciMsixCapability
  let capErr = pciGetMsixCapability(dev, cap)
  if capErr != pcOk:
    return msixBadCapability
  if not cap.present:
    return msixNotPresent
  if cap.vectorCount == 0'u16:
    return msixBadCapability
  let tableEnd = uint64(cap.tableOffset) +
    uint64(cap.vectorCount) * MsixEntrySize
  if tableEnd < uint64(cap.tableOffset):
    return msixBadCapability

  var bars: array[6, PciBar]
  if pciProbeBars(dev, bars) != pcOk:
    return msixBadBar
  let bar = bars[int(cap.tableBir)]
  if not bar.present or bar.isIo or bar.address == 0'u64 or bar.size == 0'u64:
    return msixBadBar
  if tableEnd > bar.size:
    return msixBadCapability
  let pbaBar = bars[int(cap.pbaBir)]
  if not pbaBar.present or pbaBar.isIo or pbaBar.address == 0'u64 or
      pbaBar.size == 0'u64 or uint64(cap.pbaOffset) >= pbaBar.size:
    return msixBadCapability

  let pageOffset = uint64(cap.tableOffset) and not (PageSize - 1'u64)
  let offsetInPage = uint64(cap.tableOffset) - pageOffset
  let span = offsetInPage + uint64(cap.vectorCount) * MsixEntrySize
  let mapSize = (span + PageSize - 1'u64) and not (PageSize - 1'u64)
  if mapSize == 0'u64 or pageOffset > 0xFFFFFFFFFFFFFFFF'u64 - bar.address or
      mapSize > 0xFFFFFFFFFFFFFFFF'u64 - (bar.address + pageOffset):
    return msixBadBar
  let mapVa = MsixVaBase + bdfSlot(dev) * MsixVaStride
  if mapMmioRange(mapVa, bar.address + pageOffset, mapSize) != pgOk:
    return msixMapFailed

  outTable = MsixTable(
    dev: dev,
    cap: cap,
    tableVa: mapVa + offsetInPage,
    mapVa: mapVa,
    mapSize: mapSize,
    barIndex: cap.tableBir,
    mapped: true)
  msixOk

proc msixClose*(m: var MsixTable) =
  if not m.mapped:
    return
  unmapRange(m.mapVa, m.mapSize)
  m = MsixTable()

proc msixSetVectorMasked*(m: MsixTable, index: uint16,
    masked: bool): bool =
  if not m.mapped or index >= m.cap.vectorCount:
    return false
  let reg = m.tableVa + uint64(index) * MsixEntrySize + 12'u64
  let control = mmioRead32(reg)
  let next =
    if masked: control or MsixVectorControlMask
    else: control and not MsixVectorControlMask
  mmioWrite32(reg, next)
  let readBack = mmioRead32(reg)
  ((readBack and MsixVectorControlMask) != 0'u32) == masked

proc msixVectorMasked*(m: MsixTable, index: uint16,
    outMasked: var bool): bool =
  if not m.mapped or index >= m.cap.vectorCount:
    return false
  let reg = m.tableVa + uint64(index) * MsixEntrySize + 12'u64
  outMasked = (mmioRead32(reg) and MsixVectorControlMask) != 0'u32
  true

proc msixReadVector*(m: MsixTable, index: uint16, outAddrLow: var uint32,
    outAddrHigh: var uint32, outData: var uint32,
    outMasked: var bool): bool =
  if not m.mapped or index >= m.cap.vectorCount:
    return false
  let entry = m.tableVa + uint64(index) * MsixEntrySize
  outAddrLow = mmioRead32(entry)
  outAddrHigh = mmioRead32(entry + 4'u64)
  outData = mmioRead32(entry + 8'u64)
  outMasked = (mmioRead32(entry + 12'u64) and MsixVectorControlMask) != 0'u32
  true

proc msixProgramVector*(m: MsixTable, index: uint16, destApicId: uint8,
    vector: uint8): MsixError =
  if not m.mapped:
    return msixNotMapped
  if index >= m.cap.vectorCount or vector == 0'u8:
    return msixBadVector
  if not msixSetVectorMasked(m, index, true):
    return msixReadbackFailed
  let entry = m.tableVa + uint64(index) * MsixEntrySize
  let address = MsixMsiAddressBase or (uint32(destApicId) shl 12)
  mmioWrite32(entry, address)
  mmioWrite32(entry + 4'u64, 0'u32)
  mmioWrite32(entry + 8'u64, uint32(vector))
  let addressBack = mmioRead32(entry)
  let highBack = mmioRead32(entry + 4'u64)
  let dataBack = mmioRead32(entry + 8'u64)
  if addressBack != address or highBack != 0'u32 or
      dataBack != uint32(vector):
    return msixReadbackFailed
  msixOk

proc readControl(m: MsixTable, outControl: var uint16): MsixError =
  if not m.mapped:
    return msixNotMapped
  var control = 0'u16
  if pciRead16(m.dev.bus, m.dev.dev, m.dev.fn,
      uint16(m.cap.offset) + 2'u16, control) != pcOk:
    return msixConfigFailed
  outControl = control
  msixOk

proc msixSetFunctionMasked*(m: MsixTable, masked: bool): MsixError =
  var control = 0'u16
  let err = readControl(m, control)
  if err != msixOk:
    return err
  let next =
    if masked: control or MsixControlFunctionMask
    else: control and not MsixControlFunctionMask
  if pciWrite16(m.dev.bus, m.dev.dev, m.dev.fn,
      uint16(m.cap.offset) + 2'u16, next) != pcOk:
    return msixConfigFailed
  var readBack = 0'u16
  if readControl(m, readBack) != msixOk:
    return msixConfigFailed
  if ((readBack and MsixControlFunctionMask) != 0'u16) != masked:
    return msixReadbackFailed
  msixOk

proc msixEnable*(m: MsixTable): MsixError =
  var control = 0'u16
  let err = readControl(m, control)
  if err != msixOk:
    return err
  let next = (control and not MsixControlFunctionMask) or MsixControlEnable
  if pciWrite16(m.dev.bus, m.dev.dev, m.dev.fn,
      uint16(m.cap.offset) + 2'u16, next) != pcOk:
    return msixConfigFailed
  var readBack = 0'u16
  if readControl(m, readBack) != msixOk:
    return msixConfigFailed
  if (readBack and MsixControlEnable) == 0'u16 or
      (readBack and MsixControlFunctionMask) != 0'u16:
    return msixReadbackFailed
  msixOk

proc msixDisable*(m: MsixTable): MsixError =
  var control = 0'u16
  let err = readControl(m, control)
  if err != msixOk:
    return err
  let next = (control or MsixControlFunctionMask) and not MsixControlEnable
  if pciWrite16(m.dev.bus, m.dev.dev, m.dev.fn,
      uint16(m.cap.offset) + 2'u16, next) != pcOk:
    return msixConfigFailed
  var readBack = 0'u16
  if readControl(m, readBack) != msixOk:
    return msixConfigFailed
  if (readBack and MsixControlEnable) != 0'u16:
    return msixReadbackFailed
  msixOk

proc msixIsEnabled*(m: MsixTable, outEnabled: var bool): bool =
  var control = 0'u16
  if readControl(m, control) != msixOk:
    return false
  outEnabled = (control and MsixControlEnable) != 0'u16
  true
