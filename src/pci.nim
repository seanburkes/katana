## PCIe ECAM configuration access over the ACPI MCFG allocation.
##
## ECAM is mapped uncacheable through an allocated kernel VA window. Every
## config access checks the bus/device/function/offset against the validated
## MCFG window before touching MMIO. BAR probing and capability walking are
## bounded and restore the original command register when finished.

import ./acpi
import ./address
import ./paging
import ./va

const
  MaxPciDevices* = 64
  MaxPciCaps* = 32
  PciCapIdVendor = 0x09'u8
  PciCapIdMsix* = 0x11'u8
  PciStatusCapList = 0x10'u16
  PciCommandIo* = 0x1'u16
  PciCommandMemory* = 0x2'u16
  PciCommandBusMaster* = 0x4'u16
  PciCommandInterruptDisable* = 0x400'u16
  EcamFnShift = 12'u32
  EcamDevShift = 15'u32
  EcamBusShift = 20'u32
  MaxCapsWalk = 48

type
  PciError* = enum
    pcOk,
    pcNotInitialized,
    pcAcpiNotReady,
    pcNoMcfg,
    pcBadAllocation,
    pcEcamMapFailed,
    pcBadBdf,
    pcBadOffset,
    pcBadBar,
    pcNoDevice,
    pcBadCapability

  PciDevice* = object
    bus*: uint8
    dev*: uint8
    fn*: uint8
    vendorId*: uint16
    deviceId*: uint16
    classCode*: uint8
    subclass*: uint8
    progIf*: uint8

  PciBar* = object
    present*: bool
    isIo*: bool
    address*: uint64
    size*: uint64

  PciCapability* = object
    capId*: uint8
    offset*: uint8
    cfgType*: uint8
    bar*: uint8
    capOffset*: uint32
    capLength*: uint32
    notifyMultiplier*: uint32

  PciMsixCapability* = object
    present*: bool
    offset*: uint8
    control*: uint16
    vectorCount*: uint16
    tableBir*: uint8
    tableOffset*: uint32
    pbaBir*: uint8
    pbaOffset*: uint32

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

var
  pciReady = false
  ecamWindow: VaWindow
  ecamBaseVa = 0'u64
  ecamStartBus = 0'u8
  ecamEndBus = 0'u8

proc pciInit*(): PciError =
  if pciReady:
    return pcOk
  if not acpiInitialized():
    return pcAcpiNotReady
  let mcfg = mcfgInfo()
  if mcfg.count == 0:
    return pcNoMcfg

  var chosen = -1
  for i in 0 ..< mcfg.count:
    let a = mcfg.allocations[i]
    if a.segmentGroup == 0'u16 and a.startBus <= 0'u8 and a.endBus >= 0'u8:
      chosen = i
      break
  if chosen < 0:
    for i in 0 ..< mcfg.count:
      if mcfg.allocations[i].segmentGroup == 0'u16:
        chosen = i
        break
  if chosen < 0:
    return pcNoMcfg
  let alloc = mcfg.allocations[chosen]
  let buses = uint64(alloc.endBus) - uint64(alloc.startBus) + 1'u64
  if buses == 0'u64 or buses > 0x100'u64:
    return pcBadAllocation
  let size = buses * 0x100000'u64
  if alloc.baseAddress == 0'u64 or not isPageAligned(alloc.baseAddress) or
      alloc.baseAddress > 0xFFFFFFFFFFFFFFFF'u64 - size:
    return pcBadAllocation
  var window: VaWindow
  if vaAlloc(size, PageSize, window) != vaOk:
    return pcEcamMapFailed
  if mapMmioRange(window.base, alloc.baseAddress, size) != pgOk:
    discard vaRelease(window)
    return pcEcamMapFailed
  ecamWindow = window
  ecamBaseVa = window.base
  ecamStartBus = alloc.startBus
  ecamEndBus = alloc.endBus
  pciReady = true
  pcOk

proc configAddress(bus, dev, fn: uint8, off: uint16, size: uint32,
                   outAddr: var uint64): PciError =
  if not pciReady:
    return pcNotInitialized
  if bus < ecamStartBus or bus > ecamEndBus:
    return pcBadBdf
  if dev >= 32'u8 or fn >= 8'u8:
    return pcBadBdf
  if (uint32(off) and (size - 1'u32)) != 0'u32 or
      uint32(off) + size > 0x1000'u32:
    return pcBadOffset
  outAddr = ecamBaseVa +
    (uint64(uint32(bus) - uint32(ecamStartBus)) shl EcamBusShift) +
    (uint64(dev) shl EcamDevShift) +
    (uint64(fn) shl EcamFnShift) +
    uint64(off)
  pcOk

proc pciRead8*(bus, dev, fn: uint8, off: uint16, outValue: var uint8): PciError =
  var cfgAddr = 0'u64
  let err = configAddress(bus, dev, fn, off, 1'u32, cfgAddr)
  if err != pcOk:
    return err
  outValue = mmioRead8(cfgAddr)
  pcOk

proc pciRead16*(bus, dev, fn: uint8, off: uint16,
                outValue: var uint16): PciError =
  var cfgAddr = 0'u64
  let err = configAddress(bus, dev, fn, off, 2'u32, cfgAddr)
  if err != pcOk:
    return err
  outValue = mmioRead16(cfgAddr)
  pcOk

proc pciRead32*(bus, dev, fn: uint8, off: uint16,
                outValue: var uint32): PciError =
  var cfgAddr = 0'u64
  let err = configAddress(bus, dev, fn, off, 4'u32, cfgAddr)
  if err != pcOk:
    return err
  outValue = mmioRead32(cfgAddr)
  pcOk

proc pciWrite8*(bus, dev, fn: uint8, off: uint16, value: uint8): PciError =
  var cfgAddr = 0'u64
  let err = configAddress(bus, dev, fn, off, 1'u32, cfgAddr)
  if err != pcOk:
    return err
  mmioWrite8(cfgAddr, value)
  pcOk

proc pciWrite16*(bus, dev, fn: uint8, off: uint16, value: uint16): PciError =
  var cfgAddr = 0'u64
  let err = configAddress(bus, dev, fn, off, 2'u32, cfgAddr)
  if err != pcOk:
    return err
  mmioWrite16(cfgAddr, value)
  pcOk

proc pciWrite32*(bus, dev, fn: uint8, off: uint16, value: uint32): PciError =
  var cfgAddr = 0'u64
  let err = configAddress(bus, dev, fn, off, 4'u32, cfgAddr)
  if err != pcOk:
    return err
  mmioWrite32(cfgAddr, value)
  pcOk

proc read16(dev: PciDevice, off: uint16, outValue: var uint16): PciError =
  pciRead16(dev.bus, dev.dev, dev.fn, off, outValue)

proc read32(dev: PciDevice, off: uint16, outValue: var uint32): PciError =
  pciRead32(dev.bus, dev.dev, dev.fn, off, outValue)

proc write16(dev: PciDevice, off: uint16, value: uint16): PciError =
  pciWrite16(dev.bus, dev.dev, dev.fn, off, value)

proc write32(dev: PciDevice, off: uint16, value: uint32): PciError =
  pciWrite32(dev.bus, dev.dev, dev.fn, off, value)

proc pciEnumerate*(outDevices: var array[MaxPciDevices, PciDevice],
                   outCount: var int, outTotal: var uint64): PciError =
  if not pciReady:
    return pcNotInitialized
  outCount = 0
  outTotal = 0'u64
  for bus in int(ecamStartBus) .. int(ecamEndBus):
    for dev in 0 ..< 32:
      for fn in 0 ..< 8:
        var vendor = 0'u16
        if pciRead16(uint8(bus), uint8(dev), uint8(fn), 0'u16, vendor) != pcOk:
          return pcBadBdf
        if vendor == 0xFFFF'u16 or vendor == 0'u16:
          continue
        var deviceId = 0'u16
        var classReg = 0'u32
        discard pciRead16(uint8(bus), uint8(dev), uint8(fn), 2'u16, deviceId)
        discard pciRead32(uint8(bus), uint8(dev), uint8(fn), 8'u16, classReg)
        inc outTotal
        if outCount < MaxPciDevices:
          outDevices[outCount] = PciDevice(
            bus: uint8(bus),
            dev: uint8(dev),
            fn: uint8(fn),
            vendorId: vendor,
            deviceId: deviceId,
            progIf: uint8((classReg shr 8) and 0xFF'u32),
            subclass: uint8((classReg shr 16) and 0xFF'u32),
            classCode: uint8((classReg shr 24) and 0xFF'u32)
          )
          inc outCount
  pcOk

proc pciReadCommand*(dev: PciDevice, outCommand: var uint16): PciError =
  read16(dev, 4'u16, outCommand)

proc pciWriteCommand*(dev: PciDevice, command: uint16): PciError =
  write16(dev, 4'u16, command)

proc pciSetCommandBits*(dev: PciDevice, bits: uint16,
                        outCommand: var uint16): PciError =
  var command = 0'u16
  let err = read16(dev, 4'u16, command)
  if err != pcOk:
    return err
  let next = command or bits
  let werr = write16(dev, 4'u16, next)
  if werr != pcOk:
    return werr
  var readback = 0'u16
  discard read16(dev, 4'u16, readback)
  outCommand = readback
  pcOk

proc pciEnableMemoryAndBusMaster*(dev: PciDevice,
                                  outCommand: var uint16): PciError =
  pciSetCommandBits(dev, PciCommandMemory or PciCommandBusMaster, outCommand)

proc barSize32(mask: uint32): uint64 {.inline.} =
  (uint64(not (mask and 0xFFFFFFF0'u32)) + 1'u64) and 0xFFFFFFFF'u64

proc pciProbeBars*(dev: PciDevice,
                   outBars: var array[6, PciBar]): PciError =
  for i in 0 ..< 6:
    outBars[i] = PciBar()
  var originalCommand = 0'u16
  let cerr = read16(dev, 4'u16, originalCommand)
  if cerr != pcOk:
    return cerr
  let disable = originalCommand and not (PciCommandIo or PciCommandMemory or
    PciCommandBusMaster)
  discard write16(dev, 4'u16, disable)

  var i = 0
  while i < 6:
    let barOff = uint16(0x10'u16 + uint16(i) * 4'u16)
    var raw = 0'u32
    let rerr = read32(dev, barOff, raw)
    if rerr != pcOk:
      discard write16(dev, 4'u16, originalCommand)
      return rerr
    if raw == 0'u32:
      i += 1
      continue
    if (raw and 1'u32) != 0'u32:
      discard write32(dev, barOff, 0xFFFFFFFF'u32)
      var mask = 0'u32
      discard read32(dev, barOff, mask)
      discard write32(dev, barOff, raw)
      let size = (uint64(not (mask and 0xFFFFFFFC'u32)) + 1'u64) and 0xFFFFFFFF'u64
      if size != 0'u64:
        outBars[i] = PciBar(
          present: true,
          isIo: true,
          address: uint64(raw and 0xFFFFFFFC'u32),
          size: size
        )
      i += 1
      continue

    let barType = (raw shr 1) and 3'u32
    if barType == 1'u32:
      discard write16(dev, 4'u16, originalCommand)
      return pcBadBar
    if barType == 2'u32:
      if i == 5:
        discard write16(dev, 4'u16, originalCommand)
        return pcBadBar
      let highOff = uint16(uint16(barOff) + 4'u16)
      var highRaw = 0'u32
      discard read32(dev, highOff, highRaw)
      discard write32(dev, barOff, 0xFFFFFFFF'u32)
      discard write32(dev, highOff, 0xFFFFFFFF'u32)
      var lowMask = 0'u32
      var highMask = 0'u32
      discard read32(dev, barOff, lowMask)
      discard read32(dev, highOff, highMask)
      discard write32(dev, barOff, raw)
      discard write32(dev, highOff, highRaw)
      let fullMask = (uint64(highMask) shl 32) or
        uint64(lowMask and 0xFFFFFFF0'u32)
      let size = (not fullMask) + 1'u64
      let address = uint64(raw and 0xFFFFFFF0'u32) or
        (uint64(highRaw) shl 32)
      if size != 0'u64 and address != 0'u64:
        outBars[i] = PciBar(
          present: true,
          isIo: false,
          address: address,
          size: size
        )
      i += 2
      continue

    discard write32(dev, barOff, 0xFFFFFFFF'u32)
    var mask = 0'u32
    discard read32(dev, barOff, mask)
    discard write32(dev, barOff, raw)
    let size = barSize32(mask)
    if size != 0'u64:
      outBars[i] = PciBar(
        present: true,
        isIo: false,
        address: uint64(raw and 0xFFFFFFF0'u32),
        size: size
      )
    i += 1

  discard write16(dev, 4'u16, originalCommand)
  pcOk

proc pciGetCapabilities*(dev: PciDevice,
    outCaps: var array[MaxPciCaps, PciCapability],
    outCount: var int): PciError =
  outCount = 0
  for i in 0 ..< MaxPciCaps:
    outCaps[i] = PciCapability()
  var status = 0'u16
  let serr = read16(dev, 6'u16, status)
  if serr != pcOk:
    return serr
  if (status and PciStatusCapList) == 0'u16:
    return pcOk
  var ptr8 = 0'u8
  let perr = pciRead8(dev.bus, dev.dev, dev.fn, 0x34'u16, ptr8)
  if perr != pcOk:
    return perr
  var seen: array[MaxCapsWalk, uint8]
  var steps = 0
  var capPtr = ptr8
  while capPtr != 0'u8:
    if steps >= MaxCapsWalk:
      return pcBadCapability
    for i in 0 ..< steps:
      if seen[i] == capPtr:
        return pcBadCapability
    if capPtr < 0x40'u8 or capPtr > 0xFC'u8 or (capPtr and 3'u8) != 0'u8:
      return pcBadCapability
    seen[steps] = capPtr
    inc steps

    var capId = 0'u8
    var nextPtr = 0'u8
    let ierr = pciRead8(dev.bus, dev.dev, dev.fn, uint16(capPtr), capId)
    if ierr != pcOk:
      return ierr
    let nerr = pciRead8(dev.bus, dev.dev, dev.fn, uint16(capPtr) + 1'u16, nextPtr)
    if nerr != pcOk:
      return nerr

    var cap = PciCapability(capId: capId, offset: capPtr)
    if capId == PciCapIdVendor:
      if uint16(capPtr) + 16'u16 > 0x100'u16:
        return pcBadCapability
      var cfgType, bar: uint8
      var capOff, capLen: uint32
      if pciRead8(dev.bus, dev.dev, dev.fn, uint16(capPtr) + 3'u16, cfgType) != pcOk or
          pciRead8(dev.bus, dev.dev, dev.fn, uint16(capPtr) + 4'u16, bar) != pcOk or
          pciRead32(dev.bus, dev.dev, dev.fn, uint16(capPtr) + 8'u16, capOff) != pcOk or
          pciRead32(dev.bus, dev.dev, dev.fn, uint16(capPtr) + 12'u16, capLen) != pcOk:
        return pcBadCapability
      cap.cfgType = cfgType
      cap.bar = bar
      cap.capOffset = capOff
      cap.capLength = capLen
      if cfgType == 2'u8:
        if uint16(capPtr) + 20'u16 > 0x100'u16:
          return pcBadCapability
        var mult = 0'u32
        if pciRead32(dev.bus, dev.dev, dev.fn,
            uint16(capPtr) + 16'u16, mult) != pcOk:
          return pcBadCapability
        cap.notifyMultiplier = mult
    if outCount < MaxPciCaps:
      outCaps[outCount] = cap
      inc outCount
    else:
      return pcBadCapability
    capPtr = nextPtr
  pcOk

proc pciGetMsixCapability*(dev: PciDevice,
    outCap: var PciMsixCapability): PciError =
  outCap = PciMsixCapability()
  if not pciReady:
    return pcNotInitialized
  var status = 0'u16
  let serr = read16(dev, 6'u16, status)
  if serr != pcOk:
    return serr
  if (status and PciStatusCapList) == 0'u16:
    return pcOk
  var ptr8 = 0'u8
  let perr = pciRead8(dev.bus, dev.dev, dev.fn, 0x34'u16, ptr8)
  if perr != pcOk:
    return perr
  var seen: array[MaxCapsWalk, uint8]
  var steps = 0
  var capPtr = ptr8
  var found = 0
  while capPtr != 0'u8:
    if steps >= MaxCapsWalk:
      return pcBadCapability
    for i in 0 ..< steps:
      if seen[i] == capPtr:
        return pcBadCapability
    if capPtr < 0x40'u8 or capPtr > 0xFC'u8 or (capPtr and 3'u8) != 0'u8:
      return pcBadCapability
    seen[steps] = capPtr
    inc steps

    var capId = 0'u8
    var nextPtr = 0'u8
    let ierr = pciRead8(dev.bus, dev.dev, dev.fn, uint16(capPtr), capId)
    if ierr != pcOk:
      return ierr
    let nerr = pciRead8(dev.bus, dev.dev, dev.fn, uint16(capPtr) + 1'u16, nextPtr)
    if nerr != pcOk:
      return nerr

    if capId == PciCapIdMsix:
      if uint16(capPtr) + 12'u16 > 0x100'u16:
        return pcBadCapability
      inc found
      if found > 1:
        return pcBadCapability
      var control = 0'u16
      var table = 0'u32
      var pba = 0'u32
      if read16(dev, uint16(capPtr) + 2'u16, control) != pcOk or
          read32(dev, uint16(capPtr) + 4'u16, table) != pcOk or
          read32(dev, uint16(capPtr) + 8'u16, pba) != pcOk:
        return pcBadCapability
      let tableBir = uint8(table and 7'u32)
      let pbaBir = uint8(pba and 7'u32)
      if tableBir >= 6'u8 or pbaBir >= 6'u8:
        return pcBadCapability
      outCap = PciMsixCapability(
        present: true,
        offset: capPtr,
        control: control,
        vectorCount: uint16((control and 0x7FF'u16) + 1'u16),
        tableBir: tableBir,
        tableOffset: table and 0xFFFFFFF8'u32,
        pbaBir: pbaBir,
        pbaOffset: pba and 0xFFFFFFF8'u32)
    capPtr = nextPtr
  pcOk
