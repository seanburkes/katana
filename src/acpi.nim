## Limine RSDP discovery and ACPI XSDT/RSDT/MADT validation.
##
## All pointers are validated as HHDM virtual ranges supplied by Limine base
## revision 6 before any table byte is read.  Tables are treated as untrusted
## byte arrays: lengths, checksums, entry bounds, and entry sizes are checked
## before values are used.

import ./address
import ./boot/limine
import ./memory
import ./serial

const
  MaxAcpiTableBytes = 16'u64 * 1024'u64 * 1024'u64
  MaxAcpiTables = 128
  SdtHeaderSize = 36'u64
  RsdpV1Size = 20'u64
  RsdpV2MinSize = 36'u64
  MaxRsdpBytes = 4096'u64
  McfgHeaderSize = 44'u64
  McfgEntrySize = 16'u64
  MaxMcfgAllocations* = 16
  MaxMadtOverrides* = 16
  EcamBusBytes = 0x100000'u64

type
  AcpiError* = enum
    acOk,
    acMissingRsdpResponse,
    acRsdpNull,
    acRsdpUnmapped,
    acRsdpBadSignature,
    acRsdpBadV1Checksum,
    acRsdpBadLength,
    acRsdpBadV2Checksum,
    acMissingRootTable,
    acRootUnmapped,
    acRootBadSignature,
    acRootBadLength,
    acRootBadChecksum,
    acTooManyTables,
    acTableUnmapped,
    acTableBadLength,
    acTableTooLarge,
    acTableBadChecksum,
    acDuplicateMadt,
    acMissingMadt,
    acMadtBadLength,
    acMadtBadRevision,
    acMadtEntryTruncated,
    acMadtBadEntryLength,
    acMadtNoEnabledCpu,
    acMadtMultipleCpus,
    acMadtX2ApicUnsupported,
    acMadtBadLapicBase,
    acMadtDuplicateLapicOverride,
    acMadtTooManyOverrides,
    acMadtDuplicateOverride,
    acMadtBadOverrideFlags,
    acDuplicateMcfg,
    acMcfgBadLength,
    acMcfgBadBase,
    acMcfgBadBusRange,
    acMcfgTooManyAllocations

  MadtOverride* = object
    bus*: uint8
    sourceIrq*: uint8
    gsi*: uint32
    flags*: uint16

  MadtInfo* = object
    lapicPhys*: uint64
    cpuCount*: uint32
    bspApicId*: uint8
    ioApicCount*: uint32
    ioApicPhys*: uint64
    ioApicGsiBase*: uint32
    overrideCount*: uint32
    overrides*: array[MaxMadtOverrides, MadtOverride]
    flags*: uint32
    lapicOverridden*: bool

  McfgAllocation* = object
    baseAddress*: uint64
    segmentGroup*: uint16
    startBus*: uint8
    endBus*: uint8

  McfgInfo* = object
    count*: int
    allocations*: array[MaxMcfgAllocations, McfgAllocation]

var
  acpiReady = false
  madtInfoValue: MadtInfo
  mcfgInfoValue: McfgInfo

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc loadU8(base: uint64, off: uint64): uint8 {.inline.} =
  cast[ptr UncheckedArray[uint8]](base)[int(off)]

proc loadU16(base: uint64, off: uint64): uint16 {.inline.} =
  uint16(loadU8(base, off)) or
    (uint16(loadU8(base, off + 1'u64)) shl 8)

proc loadU32(base: uint64, off: uint64): uint32 {.inline.} =
  uint32(loadU8(base, off)) or
    (uint32(loadU8(base, off + 1'u64)) shl 8) or
    (uint32(loadU8(base, off + 2'u64)) shl 16) or
    (uint32(loadU8(base, off + 3'u64)) shl 24)

proc loadU64(base: uint64, off: uint64): uint64 {.inline.} =
  var value = 0'u64
  for i in 0 ..< 8:
    value = value or (uint64(loadU8(base, off + uint64(i))) shl (i * 8))
  value

proc storeU8(base: uint64, off: uint64, value: uint8) {.inline.} =
  cast[ptr UncheckedArray[uint8]](base)[int(off)] = value

proc storeU16(base: uint64, off: uint64, value: uint16) {.inline.} =
  storeU8(base, off, uint8(value and 0xFF'u16))
  storeU8(base, off + 1'u64, uint8((value shr 8) and 0xFF'u16))

proc storeU32(base: uint64, off: uint64, value: uint32) {.inline.} =
  for i in 0 ..< 4:
    storeU8(base, off + uint64(i), uint8((value shr (i * 8)) and 0xFF'u32))

proc storeU64(base: uint64, off: uint64, value: uint64) {.inline.} =
  for i in 0 ..< 8:
    storeU8(base, off + uint64(i), uint8((value shr (i * 8)) and 0xFF'u64))

proc matches(base: uint64, off: uint64, text: string): bool =
  if base == 0'u64:
    return false
  for i in 0 ..< text.len:
    if loadU8(base, off + uint64(i)) != uint8(text[i]):
      return false
  true

proc checksumZero(base: uint64, length: uint64): bool =
  var sum = 0'u32
  var i = 0'u64
  while i < length:
    sum = sum + uint32(loadU8(base, i))
    i = i + 1'u64
  (sum and 0xFF'u32) == 0'u32

proc validateTable(base: uint64, outLength: var uint64): AcpiError =
  if not isHhdmPointerMapped(base, SdtHeaderSize):
    return acTableUnmapped
  let length = uint64(loadU32(base, 4'u64))
  if length < SdtHeaderSize:
    return acTableBadLength
  if length > MaxAcpiTableBytes:
    return acTableTooLarge
  if not isHhdmPointerMapped(base, length):
    return acTableUnmapped
  if not checksumZero(base, length):
    return acTableBadChecksum
  outLength = length
  acOk

proc parseMadt(madtVa: uint64, length: uint64,
               outInfo: var MadtInfo): AcpiError =
  if length < 44'u64:
    return acMadtBadLength
  if loadU8(madtVa, 8'u64) == 0'u8:
    return acMadtBadRevision

  var info: MadtInfo
  info.lapicPhys = uint64(loadU32(madtVa, 36'u64))
  info.flags = loadU32(madtVa, 40'u64)

  var pos = 44'u64
  while pos < length:
    if pos + 2'u64 > length:
      return acMadtEntryTruncated
    let entryType = loadU8(madtVa, pos)
    let entryLen = uint64(loadU8(madtVa, pos + 1'u64))
    if entryLen < 2'u64:
      return acMadtBadEntryLength
    if pos + entryLen > length:
      return acMadtEntryTruncated

    case entryType
    of 0'u8: # Processor Local APIC
      if entryLen != 8'u64:
        return acMadtBadEntryLength
      if (loadU32(madtVa, pos + 4'u64) and 1'u32) != 0'u32:
        if info.cpuCount != 0'u32:
          return acMadtMultipleCpus
        info.bspApicId = loadU8(madtVa, pos + 3'u64)
        info.cpuCount = 1'u32
    of 1'u8: # I/O APIC
      if entryLen != 12'u64:
        return acMadtBadEntryLength
      if info.ioApicCount == 0'u32:
        info.ioApicPhys = uint64(loadU32(madtVa, pos + 4'u64))
        info.ioApicGsiBase = loadU32(madtVa, pos + 8'u64)
      inc info.ioApicCount
    of 2'u8: # Interrupt Source Override
      if entryLen != 10'u64:
        return acMadtBadEntryLength
      let idx = int(info.overrideCount)
      if idx >= MaxMadtOverrides:
        return acMadtTooManyOverrides
      let bus = loadU8(madtVa, pos + 2'u64)
      let sourceIrq = loadU8(madtVa, pos + 3'u64)
      let gsi = loadU32(madtVa, pos + 4'u64)
      let flags = loadU16(madtVa, pos + 8'u64)
      let polarity = flags and 3'u16
      let trigger = (flags shr 2) and 3'u16
      if polarity == 2'u16 or trigger == 2'u16 or
          (flags and not 0xF'u16) != 0'u16:
        return acMadtBadOverrideFlags
      for j in 0 ..< idx:
        if info.overrides[j].bus == bus and
            info.overrides[j].sourceIrq == sourceIrq:
          return acMadtDuplicateOverride
      info.overrides[idx] = MadtOverride(bus: bus, sourceIrq: sourceIrq,
        gsi: gsi, flags: flags)
      inc info.overrideCount
    of 3'u8: # NMI Source
      if entryLen != 6'u64:
        return acMadtBadEntryLength
    of 4'u8: # Local APIC NMI
      if entryLen != 6'u64:
        return acMadtBadEntryLength
    of 5'u8: # Local APIC Address Override
      if entryLen != 12'u64:
        return acMadtBadEntryLength
      if info.lapicOverridden:
        return acMadtDuplicateLapicOverride
      info.lapicPhys = loadU64(madtVa, pos + 4'u64)
      info.lapicOverridden = true
    of 6'u8: # I/O SAPIC
      if entryLen != 16'u64:
        return acMadtBadEntryLength
    of 9'u8: # Processor Local x2APIC
      if entryLen != 16'u64:
        return acMadtBadEntryLength
      if (loadU32(madtVa, pos + 8'u64) and 1'u32) != 0'u32:
        return acMadtX2ApicUnsupported
    of 10'u8: # Local x2APIC NMI
      if entryLen != 12'u64:
        return acMadtBadEntryLength
    else:
      discard # Variable-length/unused entry; bounds and length already checked.

    pos = pos + entryLen

  if info.cpuCount == 0'u32:
    return acMadtNoEnabledCpu
  if info.lapicPhys == 0'u64 or not isPageAligned(info.lapicPhys):
    return acMadtBadLapicBase

  outInfo = info
  acOk

proc parseMcfg(mcfgVa, length: uint64,
               outInfo: var McfgInfo): AcpiError =
  if length < McfgHeaderSize:
    return acMcfgBadLength
  if ((length - McfgHeaderSize) mod McfgEntrySize) != 0'u64:
    return acMcfgBadLength
  let count = int((length - McfgHeaderSize) div McfgEntrySize)
  if count == 0:
    return acMcfgBadLength
  if count > MaxMcfgAllocations:
    return acMcfgTooManyAllocations
  var info: McfgInfo
  for i in 0 ..< count:
    let off = McfgHeaderSize + uint64(i) * McfgEntrySize
    let base = loadU64(mcfgVa, off)
    let segment = uint16(loadU8(mcfgVa, off + 8'u64)) or
      (uint16(loadU8(mcfgVa, off + 9'u64)) shl 8)
    let startBus = loadU8(mcfgVa, off + 10'u64)
    let endBus = loadU8(mcfgVa, off + 11'u64)
    if base == 0'u64 or not isPageAligned(base):
      return acMcfgBadBase
    if startBus > endBus:
      return acMcfgBadBusRange
    let buses = uint64(endBus) - uint64(startBus) + 1'u64
    if buses > 0x100'u64 or base > 0xFFFFFFFFFFFFFFFF'u64 - buses * EcamBusBytes:
      return acMcfgBadBusRange
    info.allocations[i] = McfgAllocation(
      baseAddress: base,
      segmentGroup: segment,
      startBus: startBus,
      endBus: endBus
    )
  info.count = count
  outInfo = info
  acOk

proc parseAcpiRootDetailed(rsdpVa: uint64, outInfo: var MadtInfo,
                           outMcfg: var McfgInfo): AcpiError =
  ## Validate an RSDP at an HHDM virtual address, walk XSDT/RSDT, validate
  ## every table header, locate a unique MADT, and parse MADT and optional MCFG.
  if rsdpVa == 0'u64:
    return acRsdpNull
  if not isHhdmPointerMapped(rsdpVa, RsdpV1Size):
    return acRsdpUnmapped
  if not matches(rsdpVa, 0'u64, "RSD PTR "):
    return acRsdpBadSignature
  if not checksumZero(rsdpVa, RsdpV1Size):
    return acRsdpBadV1Checksum

  let revision = loadU8(rsdpVa, 15'u64)
  var rootPhys = 0'u64
  var useXsdt = false

  if revision >= 2'u8:
    let rsdpLength = uint64(loadU32(rsdpVa, 20'u64))
    if rsdpLength < RsdpV2MinSize or rsdpLength > MaxRsdpBytes:
      return acRsdpBadLength
    if not isHhdmPointerMapped(rsdpVa, rsdpLength):
      return acRsdpUnmapped
    if not checksumZero(rsdpVa, rsdpLength):
      return acRsdpBadV2Checksum
    rootPhys = loadU64(rsdpVa, 24'u64)
    if rootPhys != 0'u64:
      useXsdt = true
    else:
      rootPhys = uint64(loadU32(rsdpVa, 16'u64))
  else:
    rootPhys = uint64(loadU32(rsdpVa, 16'u64))

  if rootPhys == 0'u64:
    return acMissingRootTable

  var rootVa = 0'u64
  if not physToVirt(rootPhys, SdtHeaderSize, rootVa):
    return acRootUnmapped
  if useXsdt:
    if not matches(rootVa, 0'u64, "XSDT"):
      return acRootBadSignature
  else:
    if not matches(rootVa, 0'u64, "RSDT"):
      return acRootBadSignature
  if not isHhdmPointerMapped(rootVa, SdtHeaderSize):
    return acRootUnmapped

  let rootLength = uint64(loadU32(rootVa, 4'u64))
  let entrySize = if useXsdt: 8'u64 else: 4'u64
  if rootLength < SdtHeaderSize or
      rootLength > MaxAcpiTableBytes or
      ((rootLength - SdtHeaderSize) mod entrySize) != 0'u64:
    return acRootBadLength
  if not isHhdmPointerMapped(rootVa, rootLength):
    return acRootUnmapped
  if not checksumZero(rootVa, rootLength):
    return acRootBadChecksum

  let entryCount = (rootLength - SdtHeaderSize) div entrySize
  if entryCount > uint64(MaxAcpiTables):
    return acTooManyTables

  var madtVa = 0'u64
  var madtLength = 0'u64
  var mcfgVa = 0'u64
  var mcfgLength = 0'u64
  var i = 0'u64
  while i < entryCount:
    let entryOff = SdtHeaderSize + i * entrySize
    let tablePhys =
      if useXsdt: loadU64(rootVa, entryOff)
      else: uint64(loadU32(rootVa, entryOff))
    if tablePhys == 0'u64:
      return acTableUnmapped
    var tableVa = 0'u64
    if not physToVirt(tablePhys, SdtHeaderSize, tableVa):
      return acTableUnmapped
    var tableLength = 0'u64
    let tableErr = validateTable(tableVa, tableLength)
    if tableErr != acOk:
      return tableErr
    if matches(tableVa, 0'u64, "APIC"):
      if madtVa != 0'u64:
        return acDuplicateMadt
      madtVa = tableVa
      madtLength = tableLength
    elif matches(tableVa, 0'u64, "MCFG"):
      if mcfgVa != 0'u64:
        return acDuplicateMcfg
      mcfgVa = tableVa
      mcfgLength = tableLength
    i = i + 1'u64

  if madtVa == 0'u64:
    return acMissingMadt
  var mcfg: McfgInfo
  if mcfgVa != 0'u64:
    let mcfgErr = parseMcfg(mcfgVa, mcfgLength, mcfg)
    if mcfgErr != acOk:
      return mcfgErr
  outMcfg = mcfg
  parseMadt(madtVa, madtLength, outInfo)

proc parseAcpiRoot*(rsdpVa: uint64, outInfo: var MadtInfo): AcpiError =
  var ignored: McfgInfo
  parseAcpiRootDetailed(rsdpVa, outInfo, ignored)

proc parseAcpiRootWithMcfg*(rsdpVa: uint64, outInfo: var MadtInfo,
                            outMcfg: var McfgInfo): AcpiError =
  parseAcpiRootDetailed(rsdpVa, outInfo, outMcfg)

proc acpiInit*(): AcpiError =
  if acpiReady:
    return acOk
  let resp = rsdpResponse()
  if resp == nil:
    return acMissingRsdpResponse
  var info: MadtInfo
  var mcfg: McfgInfo
  let err = parseAcpiRootWithMcfg(resp.address, info, mcfg)
  if err != acOk:
    return err
  madtInfoValue = info
  mcfgInfoValue = mcfg
  acpiReady = true
  acOk

proc acpiInitialized*(): bool {.inline.} =
  acpiReady

proc madtInfo*(): MadtInfo {.inline.} =
  madtInfoValue

proc madtResolveLegacyIrq*(info: MadtInfo, sourceIrq: uint8,
    outGsi: var uint32, outFlags: var uint16): bool =
  ## Resolve a legacy bus-0 ISA IRQ to its GSI and ACPI override flags.
  ## Identity mapping with conforming active-high edge flags is returned when
  ## no Interrupt Source Override exists.
  outGsi = uint32(sourceIrq)
  outFlags = 0'u16
  if info.overrideCount > uint32(MaxMadtOverrides):
    return false
  for i in 0 ..< int(info.overrideCount):
    let o = info.overrides[i]
    if o.bus == 0'u8 and o.sourceIrq == sourceIrq:
      outGsi = o.gsi
      outFlags = o.flags
      return true
  true

proc madtDecodeIrqTrigger*(flags: uint16, activeLow: var bool,
    levelTriggered: var bool): bool =
  ## Decode ACPI MADT interrupt-source override flags. Polarity/trigger value
  ## 2 is reserved; conforming (0) uses the ISA default (active-high edge).
  let polarity = flags and 3'u16
  let trigger = (flags shr 2) and 3'u16
  if polarity == 2'u16 or trigger == 2'u16 or
      (flags and not 0xF'u16) != 0'u16:
    return false
  activeLow = polarity == 3'u16
  levelTriggered = trigger == 3'u16
  true

proc mcfgInfo*(): McfgInfo {.inline.} =
  mcfgInfoValue

proc setSignature(base: uint64, text: string) =
  for i in 0 ..< text.len:
    storeU8(base, uint64(i), uint8(text[i]))

proc setChecksumAt(tableVa: uint64, checksumOff: uint64, length: uint64) =
  storeU8(tableVa, checksumOff, 0'u8)
  var sum = 0'u32
  var i = 0'u64
  while i < length:
    sum = sum + uint32(loadU8(tableVa, i))
    i = i + 1'u64
  storeU8(tableVa, checksumOff,
          uint8((256'u32 - (sum and 0xFF'u32)) and 0xFF'u32))

proc fixTableChecksum(tableVa: uint64) =
  setChecksumAt(tableVa, 9'u64, uint64(loadU32(tableVa, 4'u64)))

proc fixRsdpChecksums(rsdpVa: uint64) =
  setChecksumAt(rsdpVa, 8'u64, 20'u64)
  setChecksumAt(rsdpVa, 32'u64, uint64(loadU32(rsdpVa, 20'u64)))

proc buildValidTables(frameVa, framePhys: uint64) =
  var i = 0'u64
  while i < PageSize:
    storeU8(frameVa, i, 0'u8)
    i = i + 1'u64

  let rsdpVa = frameVa
  let xsdtVa = frameVa + 0x40'u64
  let madtVa = frameVa + 0x100'u64
  let facpVa = frameVa + 0x200'u64

  setSignature(rsdpVa, "RSD PTR ")
  storeU8(rsdpVa, 15'u64, 2'u8)
  storeU32(rsdpVa, 20'u64, 36'u32)
  storeU64(rsdpVa, 24'u64, framePhys + 0x40'u64)
  fixRsdpChecksums(rsdpVa)

  setSignature(xsdtVa, "XSDT")
  storeU32(xsdtVa, 4'u64, 44'u32)
  storeU8(xsdtVa, 8'u64, 1'u8)
  storeU64(xsdtVa, 36'u64, framePhys + 0x100'u64)
  fixTableChecksum(xsdtVa)

  setSignature(madtVa, "APIC")
  storeU32(madtVa, 4'u64, 52'u32)
  storeU8(madtVa, 8'u64, 1'u8)
  storeU32(madtVa, 36'u64, 0xFEE00000'u32)
  storeU32(madtVa, 40'u64, 1'u32)
  # One enabled Processor Local APIC entry: type 0, length 8, uid 0,
  # APIC ID 0, flags bit 0 set.
  storeU8(madtVa, 44'u64, 0'u8)
  storeU8(madtVa, 45'u64, 8'u8)
  storeU8(madtVa, 46'u64, 0'u8)
  storeU8(madtVa, 47'u64, 0'u8)
  storeU32(madtVa, 48'u64, 1'u32)
  fixTableChecksum(madtVa)

  setSignature(facpVa, "FACP")
  storeU32(facpVa, 4'u64, 36'u32)
  storeU8(facpVa, 8'u64, 1'u8)
  fixTableChecksum(facpVa)

proc acpiTestFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: INTR FAIL: ")
  discard serial.writeString(reason)
  discard serial.writeString("\n")
  katanaHalt()

proc acpiSelfTest*() =
  ## Exercise the parser with synthetic valid and malformed tables allocated
  ## in an HHDM-mapped frame. Halts with an INTR FAIL diagnostic on mismatch.
  let frame = allocFrame()
  if frame == 0'u64:
    acpiTestFail("ACPI self-test frame allocation failed")
  var frameVa = 0'u64
  if not physToVirt(frame, PageSize, frameVa):
    acpiTestFail("ACPI self-test frame is not HHDM mapped")

  let rsdpVa = frameVa
  let xsdtVa = frameVa + 0x40'u64
  let madtVa = frameVa + 0x100'u64

  template expectParse(want: AcpiError, label: string) =
    var tmpInfo: MadtInfo
    let got = parseAcpiRoot(rsdpVa, tmpInfo)
    if got != want:
      acpiTestFail(label)

  buildValidTables(frameVa, frame)
  var info: MadtInfo
  if parseAcpiRoot(rsdpVa, info) != acOk:
    acpiTestFail("valid synthetic ACPI table rejected")
  if info.lapicPhys != 0xFEE00000'u64 or info.cpuCount != 1'u32 or
      info.bspApicId != 0'u8 or info.flags != 1'u32:
    acpiTestFail("valid synthetic MADT fields mismatch")

  buildValidTables(frameVa, frame)
  storeU32(madtVa, 4'u64, 62'u32)
  storeU8(madtVa, 52'u64, 2'u8) # Interrupt Source Override
  storeU8(madtVa, 53'u64, 10'u8)
  storeU8(madtVa, 54'u64, 0'u8)
  storeU8(madtVa, 55'u64, 1'u8)
  storeU32(madtVa, 56'u64, 9'u32)
  storeU16(madtVa, 60'u64, 0x000D'u16)
  fixTableChecksum(madtVa)
  if parseAcpiRoot(rsdpVa, info) != acOk:
    acpiTestFail("valid MADT interrupt override rejected")
  if info.overrideCount != 1'u32 or info.overrides[0].bus != 0'u8 or
      info.overrides[0].sourceIrq != 1'u8 or
      info.overrides[0].gsi != 9'u32 or
      info.overrides[0].flags != 0x000D'u16:
    acpiTestFail("valid MADT interrupt override fields mismatch")
  var resolvedGsi = 0'u32
  var resolvedFlags = 0'u16
  if not madtResolveLegacyIrq(info, 1'u8, resolvedGsi, resolvedFlags) or
      resolvedGsi != 9'u32 or resolvedFlags != 0x000D'u16:
    acpiTestFail("MADT override lookup mismatch")
  if not madtResolveLegacyIrq(info, 4'u8, resolvedGsi, resolvedFlags) or
      resolvedGsi != 4'u32 or resolvedFlags != 0'u16:
    acpiTestFail("MADT identity fallback mismatch")
  var activeLow = false
  var levelTriggered = false
  if not madtDecodeIrqTrigger(0x000D'u16, activeLow, levelTriggered) or
      activeLow or not levelTriggered:
    acpiTestFail("MADT override flag decode mismatch")

  buildValidTables(frameVa, frame)
  storeU32(madtVa, 4'u64, 62'u32)
  storeU8(madtVa, 52'u64, 2'u8)
  storeU8(madtVa, 53'u64, 10'u8)
  storeU8(madtVa, 54'u64, 0'u8)
  storeU8(madtVa, 55'u64, 1'u8)
  storeU32(madtVa, 56'u64, 9'u32)
  storeU16(madtVa, 60'u64, 0x0002'u16) # reserved polarity
  fixTableChecksum(madtVa)
  expectParse(acMadtBadOverrideFlags,
    "MADT override with reserved flags accepted")

  buildValidTables(frameVa, frame)
  storeU32(madtVa, 4'u64, 72'u32)
  for i in 0 ..< 2:
    let off = 52'u64 + uint64(i) * 10'u64
    storeU8(madtVa, off, 2'u8)
    storeU8(madtVa, off + 1'u64, 10'u8)
    storeU8(madtVa, off + 2'u64, 0'u8)
    storeU8(madtVa, off + 3'u64, 1'u8)
    storeU32(madtVa, off + 4'u64, 9'u32)
    storeU16(madtVa, off + 8'u64, 0'u16)
  fixTableChecksum(madtVa)
  expectParse(acMadtDuplicateOverride,
    "MADT duplicate interrupt override accepted")

  buildValidTables(frameVa, frame)
  storeU32(madtVa, 4'u64, uint32(52 + (MaxMadtOverrides + 1) * 10))
  for i in 0 .. MaxMadtOverrides:
    let off = 52'u64 + uint64(i) * 10'u64
    storeU8(madtVa, off, 2'u8)
    storeU8(madtVa, off + 1'u64, 10'u8)
    storeU8(madtVa, off + 2'u64, 0'u8)
    storeU8(madtVa, off + 3'u64, uint8(i + 1))
    storeU32(madtVa, off + 4'u64, uint32(i + 1))
    storeU16(madtVa, off + 8'u64, 0'u16)
  fixTableChecksum(madtVa)
  expectParse(acMadtTooManyOverrides,
    "MADT with too many interrupt overrides accepted")

  buildValidTables(frameVa, frame)
  storeU8(rsdpVa, 0'u64, uint8(ord('X')))
  expectParse(acRsdpBadSignature, "bad RSDP signature accepted")

  buildValidTables(frameVa, frame)
  storeU8(rsdpVa, 8'u64, uint8(loadU8(rsdpVa, 8'u64) xor 0xFF'u8))
  expectParse(acRsdpBadV1Checksum, "bad RSDP v1 checksum accepted")

  buildValidTables(frameVa, frame)
  storeU8(rsdpVa, 32'u64, uint8(loadU8(rsdpVa, 32'u64) xor 0xFF'u8))
  expectParse(acRsdpBadV2Checksum, "bad RSDP v2 checksum accepted")

  buildValidTables(frameVa, frame)
  storeU32(rsdpVa, 20'u64, 35'u32)
  expectParse(acRsdpBadLength, "bad RSDP length accepted")

  buildValidTables(frameVa, frame)
  storeU32(rsdpVa, 16'u64, 0'u32)
  storeU64(rsdpVa, 24'u64, 0'u64)
  fixRsdpChecksums(rsdpVa)
  expectParse(acMissingRootTable, "RSDP without root table accepted")

  buildValidTables(frameVa, frame)
  storeU8(xsdtVa, 0'u64, uint8(ord('F')))
  fixTableChecksum(xsdtVa)
  expectParse(acRootBadSignature, "bad root signature accepted")

  buildValidTables(frameVa, frame)
  storeU32(xsdtVa, 4'u64, 39'u32)
  setChecksumAt(xsdtVa, 9'u64, 39'u64)
  expectParse(acRootBadLength, "bad root length accepted")

  buildValidTables(frameVa, frame)
  storeU8(xsdtVa, 9'u64, uint8(loadU8(xsdtVa, 9'u64) xor 0xFF'u8))
  expectParse(acRootBadChecksum, "bad root checksum accepted")

  buildValidTables(frameVa, frame)
  storeU8(madtVa, 9'u64, uint8(loadU8(madtVa, 9'u64) xor 0xFF'u8))
  expectParse(acTableBadChecksum, "bad MADT checksum accepted")

  buildValidTables(frameVa, frame)
  storeU32(xsdtVa, 4'u64, 52'u32)
  storeU64(xsdtVa, 44'u64, frame + 0x100'u64)
  fixTableChecksum(xsdtVa)
  expectParse(acDuplicateMadt, "duplicate MADT accepted")

  buildValidTables(frameVa, frame)
  storeU64(xsdtVa, 36'u64, frame + 0x200'u64)
  fixTableChecksum(xsdtVa)
  expectParse(acMissingMadt, "missing MADT accepted")

  buildValidTables(frameVa, frame)
  storeU64(xsdtVa, 36'u64, 0x0000010000000000'u64)
  fixTableChecksum(xsdtVa)
  expectParse(acTableUnmapped, "unmapped table accepted")

  buildValidTables(frameVa, frame)
  storeU32(madtVa, 4'u64, 50'u32)
  setChecksumAt(madtVa, 9'u64, 50'u64)
  expectParse(acMadtEntryTruncated, "truncated MADT entry accepted")

  buildValidTables(frameVa, frame)
  storeU32(madtVa, 4'u64, 46'u32)
  storeU8(madtVa, 45'u64, 1'u8)
  setChecksumAt(madtVa, 9'u64, 46'u64)
  expectParse(acMadtBadEntryLength, "MADT entry length <2 accepted")

  buildValidTables(frameVa, frame)
  storeU32(madtVa, 36'u64, 0x123'u32)
  fixTableChecksum(madtVa)
  expectParse(acMadtBadLapicBase, "bogus MADT Local APIC base accepted")

  buildValidTables(frameVa, frame)
  storeU32(madtVa, 48'u64, 0'u32)
  fixTableChecksum(madtVa)
  expectParse(acMadtNoEnabledCpu, "MADT without enabled CPU accepted")

  buildValidTables(frameVa, frame)
  storeU32(madtVa, 4'u64, 60'u32)
  storeU8(madtVa, 52'u64, 0'u8)
  storeU8(madtVa, 53'u64, 8'u8)
  storeU8(madtVa, 54'u64, 1'u8)
  storeU8(madtVa, 55'u64, 1'u8)
  storeU32(madtVa, 56'u64, 1'u32)
  fixTableChecksum(madtVa)
  expectParse(acMadtMultipleCpus, "MADT with multiple enabled CPUs accepted")

  buildValidTables(frameVa, frame)
  storeU32(madtVa, 4'u64, 60'u32)
  storeU8(madtVa, 44'u64, 9'u8)
  storeU8(madtVa, 45'u64, 16'u8)
  storeU32(madtVa, 52'u64, 1'u32) # x2APIC flags are at entry offset 8
  fixTableChecksum(madtVa)
  expectParse(acMadtX2ApicUnsupported, "enabled x2APIC MADT accepted")

  buildValidTables(frameVa, frame)
  storeU32(madtVa, 4'u64, 64'u32)
  storeU8(madtVa, 52'u64, 5'u8)
  storeU8(madtVa, 53'u64, 12'u8)
  storeU16(madtVa, 54'u64, 0'u16)
  storeU64(madtVa, 56'u64, 0xFEE01000'u64)
  fixTableChecksum(madtVa)
  if parseAcpiRoot(rsdpVa, info) != acOk:
    acpiTestFail("valid MADT Local APIC override rejected")
  if info.lapicPhys != 0xFEE01000'u64 or not info.lapicOverridden:
    acpiTestFail("MADT Local APIC override was not applied")

  var ignored: MadtInfo
  if parseAcpiRoot(0x1000'u64, ignored) != acRsdpUnmapped:
    acpiTestFail("unmapped RSDP pointer accepted")
  if parseAcpiRoot(0'u64, ignored) != acRsdpNull:
    acpiTestFail("null RSDP pointer accepted")

  template buildMcfg() =
    buildValidTables(frameVa, frame)
    storeU32(xsdtVa, 4'u64, 52'u32)
    storeU64(xsdtVa, 44'u64, frame + 0x300'u64)
    fixTableChecksum(xsdtVa)
    setSignature(frameVa + 0x300'u64, "MCFG")
    storeU32(frameVa + 0x300'u64, 4'u64, 60'u32)
    storeU8(frameVa + 0x300'u64, 8'u64, 1'u8)
    storeU64(frameVa + 0x300'u64, 44'u64, 0xB0000000'u64)
    storeU16(frameVa + 0x300'u64, 52'u64, 0'u16)
    storeU8(frameVa + 0x300'u64, 54'u64, 0'u8)
    storeU8(frameVa + 0x300'u64, 55'u64, 255'u8)
    fixTableChecksum(frameVa + 0x300'u64)

  template expectMcfg(want: AcpiError, label: string) =
    var tmpInfo: MadtInfo
    var tmpMcfg: McfgInfo
    let got = parseAcpiRootWithMcfg(rsdpVa, tmpInfo, tmpMcfg)
    if got != want:
      acpiTestFail(label)

  buildMcfg()
  var mcfgInfo: McfgInfo
  if parseAcpiRootWithMcfg(rsdpVa, info, mcfgInfo) != acOk:
    acpiTestFail("valid synthetic MCFG rejected")
  if mcfgInfo.count != 1 or mcfgInfo.allocations[0].baseAddress != 0xB0000000'u64 or
      mcfgInfo.allocations[0].segmentGroup != 0'u16 or
      mcfgInfo.allocations[0].startBus != 0'u8 or
      mcfgInfo.allocations[0].endBus != 255'u8:
    acpiTestFail("valid synthetic MCFG fields mismatch")

  buildMcfg()
  storeU8(frameVa + 0x300'u64, 9'u64,
    uint8(loadU8(frameVa + 0x300'u64, 9'u64) xor 0xFF'u8))
  expectMcfg(acTableBadChecksum, "bad MCFG checksum accepted")

  buildMcfg()
  storeU32(frameVa + 0x300'u64, 4'u64, 45'u32)
  setChecksumAt(frameVa + 0x300'u64, 9'u64, 45'u64)
  expectMcfg(acMcfgBadLength, "bad MCFG length accepted")

  buildMcfg()
  storeU64(frameVa + 0x300'u64, 44'u64, 0'u64)
  fixTableChecksum(frameVa + 0x300'u64)
  expectMcfg(acMcfgBadBase, "zero MCFG ECAM base accepted")

  buildMcfg()
  storeU8(frameVa + 0x300'u64, 54'u64, 5'u8)
  storeU8(frameVa + 0x300'u64, 55'u64, 4'u8)
  fixTableChecksum(frameVa + 0x300'u64)
  expectMcfg(acMcfgBadBusRange, "inverted MCFG bus range accepted")

  buildMcfg()
  storeU32(xsdtVa, 4'u64, 60'u32)
  storeU64(xsdtVa, 52'u64, frame + 0x300'u64)
  fixTableChecksum(xsdtVa)
  expectMcfg(acDuplicateMcfg, "duplicate MCFG accepted")

  discard freeFrame(frame)

proc bootFailAcpi*(err: AcpiError) {.noreturn.} =
  discard serial.writeString("KATANA: BOOT FAIL: ")
  case err
  of acOk: discard serial.writeString("no ACPI error")
  of acMissingRsdpResponse:
    discard serial.writeString("missing Limine RSDP response")
  of acRsdpNull:
    discard serial.writeString("Limine RSDP address is null")
  of acRsdpUnmapped:
    discard serial.writeString("RSDP range is not HHDM mapped")
  of acRsdpBadSignature:
    discard serial.writeString("RSDP signature is invalid")
  of acRsdpBadV1Checksum:
    discard serial.writeString("RSDP v1 checksum is invalid")
  of acRsdpBadLength:
    discard serial.writeString("RSDP length is invalid")
  of acRsdpBadV2Checksum:
    discard serial.writeString("RSDP v2 checksum is invalid")
  of acMissingRootTable:
    discard serial.writeString("RSDP has no XSDT or RSDT address")
  of acRootUnmapped:
    discard serial.writeString("ACPI root table range is not HHDM mapped")
  of acRootBadSignature:
    discard serial.writeString("ACPI root table signature is invalid")
  of acRootBadLength:
    discard serial.writeString("ACPI root table length is invalid")
  of acRootBadChecksum:
    discard serial.writeString("ACPI root table checksum is invalid")
  of acTooManyTables:
    discard serial.writeString("ACPI root table has too many entries")
  of acTableUnmapped:
    discard serial.writeString("ACPI table range is not HHDM mapped")
  of acTableBadLength:
    discard serial.writeString("ACPI table length is too small")
  of acTableTooLarge:
    discard serial.writeString("ACPI table length exceeds limit")
  of acTableBadChecksum:
    discard serial.writeString("ACPI table checksum is invalid")
  of acDuplicateMadt:
    discard serial.writeString("ACPI has multiple MADT tables")
  of acMissingMadt:
    discard serial.writeString("ACPI has no MADT table")
  of acMadtBadLength:
    discard serial.writeString("MADT length is too small")
  of acMadtBadRevision:
    discard serial.writeString("MADT revision is unsupported")
  of acMadtEntryTruncated:
    discard serial.writeString("MADT entry extends past table end")
  of acMadtBadEntryLength:
    discard serial.writeString("MADT entry length is invalid")
  of acMadtNoEnabledCpu:
    discard serial.writeString("MADT has no enabled Local APIC CPU")
  of acMadtMultipleCpus:
    discard serial.writeString("MADT has multiple enabled CPUs")
  of acMadtX2ApicUnsupported:
    discard serial.writeString("MADT enables unsupported x2APIC mode")
  of acMadtBadLapicBase:
    discard serial.writeString("MADT Local APIC base is invalid")
  of acMadtDuplicateLapicOverride:
    discard serial.writeString("MADT has duplicate Local APIC overrides")
  of acMadtTooManyOverrides:
    discard serial.writeString("MADT has too many interrupt source overrides")
  of acMadtDuplicateOverride:
    discard serial.writeString("MADT has duplicate interrupt source overrides")
  of acMadtBadOverrideFlags:
    discard serial.writeString("MADT interrupt source override flags are invalid")
  of acDuplicateMcfg:
    discard serial.writeString("ACPI has multiple MCFG tables")
  of acMcfgBadLength:
    discard serial.writeString("MCFG length is invalid")
  of acMcfgBadBase:
    discard serial.writeString("MCFG ECAM base is invalid")
  of acMcfgBadBusRange:
    discard serial.writeString("MCFG bus range is invalid")
  of acMcfgTooManyAllocations:
    discard serial.writeString("MCFG has too many allocations")
  discard serial.writeString("\n")
  katanaHalt()
