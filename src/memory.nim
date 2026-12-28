## Limine memory-map validation and a 4 KiB physical-frame allocator.
##
## The allocator tracks only frames below MaxTrackedPhys (4 GiB). Frames in
## usable regions start free; reserving a frame clears it from the managed
## bitmap so freeing a kernel or firmware frame is rejected as invalid.

import ./address
import ./serial
import ./boot/limine
import ./dmaauthority
export dmaauthority

const
  FrameSize* = PageSize

  MemmapUsable* = 0'u64
  MemmapReserved* = 1'u64
  MemmapAcpiReclaimable* = 2'u64
  MemmapAcpiNvs* = 3'u64
  MemmapBadMemory* = 4'u64
  MemmapBootloaderReclaimable* = 5'u64
  MemmapExecutableAndModules* = 6'u64
  MemmapFramebuffer* = 7'u64
  MemmapReservedMapped* = 8'u64

  MaxMemmapEntries* = 128
  MaxTrackedPhys = 0x100000000'u64 # 4 GiB
  MaxFrames = int(MaxTrackedPhys div FrameSize)
  BitmapWords = MaxFrames div 64
  MaxDmaLeases* = 64
  MaxU64 = 0xFFFFFFFFFFFFFFFF'u64

  KatanaMemTest {.intdefine.} = -1

type
  MemmapEntry* {.bycopy.} = object
    base*: uint64
    length*: uint64
    typ*: uint64

  DmaLease* = object
    phys*: uint64
    epoch*: uint64

  DmaLeaseSlot = object
    phys: uint64
    epoch: uint64
    state: DmaLeaseState
    refs: uint64

  MemoryError* = enum
    meOk,
    meMissingHhdm,
    meHhdmZero,
    meHhdmUnaligned,
    meHhdmNonCanonical,
    meMissingMemmap,
    meMemmapEmpty,
    meMemmapTooMany,
    meMemmapEntriesNull,
    meMemmapEntryNull,
    meEntryZeroLength,
    meEntryOverflow,
    meEntryUnknownType,
    meEntryUnaligned,
    meEntryAboveLimit,
    meEntryHhdmRound,
    meMapUnsorted,
    meUsableOverlap,
    meBootloaderOverlap,
    meHhdmResponseOutside,
    meMemmapResponseOutside,
    meEntriesArrayOutside,
    meEntryOutside,
    meMissingExec,
    meExecResponseOutside,
    meExecPhysUnaligned,
    meExecVirtUnaligned,
    meKernelRange,
    meExecVirtMismatch,
    meKernelSpanOverflow,
    meKernelPhysOverflow,
    meKernelOverlapsUsable,
    meKernelNotHhdm,
    meNoFrames

var
  kernelStartSymbol {.importc: "__kernel_start".}: uint8
  kernelEndSymbol {.importc: "__kernel_end".}: uint8

var
  memmapEntries: array[MaxMemmapEntries, MemmapEntry]
  memmapCountValue = 0
  hhdmOffsetValue = 0'u64
  kernelPhysBaseValue = 0'u64
  kernelVirtBaseValue = 0'u64
  kernelSizeValue = 0'u64
  memoryReady = false

  managedBitmap: array[BitmapWords, uint64]
  usedBitmap: array[BitmapWords, uint64]
  frameRefs: array[MaxFrames, uint16]
  freeFrameCountValue = 0'u64
  nextSearchIndex = 0
  dmaLeaseSlots: array[MaxDmaLeases, DmaLeaseSlot]
  dmaLeaseCountValue = 0
  nextDmaEpochValue = 1'u64

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc bootFailMemory*(err: MemoryError) {.noreturn.} =
  discard serial.writeString("KATANA: BOOT FAIL: ")
  case err
  of meOk:
    discard serial.writeString("no memory error")
  of meMissingHhdm:
    discard serial.writeString("missing Limine HHDM response")
  of meHhdmZero:
    discard serial.writeString("Limine HHDM offset is zero")
  of meHhdmUnaligned:
    discard serial.writeString("Limine HHDM offset is not page aligned")
  of meHhdmNonCanonical:
    discard serial.writeString("Limine HHDM offset is not canonical")
  of meMissingMemmap:
    discard serial.writeString("missing Limine memory-map response")
  of meMemmapEmpty:
    discard serial.writeString("Limine memory map is empty")
  of meMemmapTooMany:
    discard serial.writeString("Limine memory map has too many entries")
  of meMemmapEntriesNull:
    discard serial.writeString("Limine memory-map entries pointer is null")
  of meMemmapEntryNull:
    discard serial.writeString("Limine memory-map entry pointer is null")
  of meEntryZeroLength:
    discard serial.writeString("memory map entry has zero length")
  of meEntryOverflow:
    discard serial.writeString("memory map entry overflows physical address space")
  of meEntryUnknownType:
    discard serial.writeString("memory map entry has unknown type")
  of meEntryUnaligned:
    discard serial.writeString("memory-map entry is not page aligned")
  of meEntryAboveLimit:
    discard serial.writeString("usable memory exceeds tracked physical limit")
  of meEntryHhdmRound:
    discard serial.writeString("HHDM-mapped entry cannot be page rounded")
  of meMapUnsorted:
    discard serial.writeString("memory map is not sorted by base address")
  of meUsableOverlap:
    discard serial.writeString("usable memory-map entry overlaps another entry")
  of meBootloaderOverlap:
    discard serial.writeString("bootloader-reclaimable entry overlaps another entry")
  of meHhdmResponseOutside:
    discard serial.writeString("Limine HHDM response pointer is outside HHDM")
  of meMemmapResponseOutside:
    discard serial.writeString("Limine memory-map response pointer is outside HHDM")
  of meEntriesArrayOutside:
    discard serial.writeString("Limine memory-map entries array is outside HHDM")
  of meEntryOutside:
    discard serial.writeString("Limine memory-map entry is outside HHDM")
  of meMissingExec:
    discard serial.writeString("missing Limine executable-address response")
  of meExecResponseOutside:
    discard serial.writeString("Limine executable-address response pointer is outside HHDM")
  of meExecPhysUnaligned:
    discard serial.writeString("Limine executable physical base is not page aligned")
  of meExecVirtUnaligned:
    discard serial.writeString("Limine executable virtual base is not page aligned")
  of meKernelRange:
    discard serial.writeString("linked kernel image has an invalid virtual range")
  of meExecVirtMismatch:
    discard serial.writeString("Limine executable virtual base disagrees with linked kernel")
  of meKernelSpanOverflow:
    discard serial.writeString("linked kernel image size overflows page rounding")
  of meKernelPhysOverflow:
    discard serial.writeString("kernel physical range overflows")
  of meKernelOverlapsUsable:
    discard serial.writeString("kernel physical range overlaps usable memory")
  of meKernelNotHhdm:
    discard serial.writeString("kernel physical range is not HHDM mapped")
  of meNoFrames:
    discard serial.writeString("no usable physical frames remain after reservations")
  discard serial.writeString("\n")
  katanaHalt()

proc isHhdmMappingType*(typ: uint64): bool {.inline.} =
  ## Base revision 6 maps these memory-map types through the HHDM. Framebuffer
  ## (type 7) is intentionally omitted until a driver needs its cache policy.
  typ == MemmapUsable or typ == MemmapAcpiReclaimable or
    typ == MemmapAcpiNvs or typ == MemmapBootloaderReclaimable or
    typ == MemmapExecutableAndModules or typ == MemmapReservedMapped

proc entryEnd(entry: MemmapEntry): uint64 {.inline.} =
  entry.base + entry.length

proc validateMemmap*(entries: openArray[MemmapEntry]): MemoryError =
  ## Validate structural invariants of a Limine memory map.
  if entries.len == 0:
    return meMemmapEmpty
  if entries.len > MaxMemmapEntries:
    return meMemmapTooMany

  for i in 0 ..< entries.len:
    let e = entries[i]
    if e.length == 0'u64:
      return meEntryZeroLength
    if e.base > MaxU64 - e.length:
      return meEntryOverflow
    if e.typ > MemmapReservedMapped:
      return meEntryUnknownType
    if e.typ == MemmapUsable or e.typ == MemmapBootloaderReclaimable:
      if not isPageAligned(e.base) or not isPageAligned(e.length):
        return meEntryUnaligned
    if e.typ == MemmapUsable:
      if e.base >= MaxTrackedPhys or entryEnd(e) > MaxTrackedPhys:
        return meEntryAboveLimit
      if not isPageAligned(e.base) or not isPageAligned(e.length):
        return meEntryUnaligned
    if isHhdmMappingType(e.typ):
      if entryEnd(e) > MaxU64 - PageMask:
        return meEntryHhdmRound
    if i > 0 and e.base < entries[i - 1].base:
      return meMapUnsorted

  for i in 0 ..< entries.len:
    let a = entries[i]
    if a.typ != MemmapUsable and a.typ != MemmapBootloaderReclaimable:
      continue
    let aEnd = entryEnd(a)
    for j in 0 ..< entries.len:
      if i == j:
        continue
      let b = entries[j]
      let bEnd = entryEnd(b)
      if a.base < bEnd and b.base < aEnd:
        if a.typ == MemmapUsable:
          return meUsableOverlap
        return meBootloaderOverlap

  meOk

proc coverageEnd(entry: MemmapEntry): uint64 =
  alignUpPage(entryEnd(entry))

proc isHhdmCovered(phys, size: uint64): bool =
  if size == 0'u64:
    return false
  if phys > MaxU64 - size:
    return false
  let endAddr = phys + size
  var cursor = phys
  while cursor < endAddr:
    var advanced = false
    for i in 0 ..< memmapCountValue:
      let e = memmapEntries[i]
      if not isHhdmMappingType(e.typ):
        continue
      let start = alignDownPage(e.base)
      let finish = coverageEnd(e)
      if cursor >= start and cursor < finish:
        let next = if finish < endAddr: finish else: endAddr
        if next > cursor:
          cursor = next
          advanced = true
          break
    if not advanced:
      return false
  true

proc isHhdmMapped*(phys, size: uint64): bool =
  if hhdmOffsetValue == 0'u64 or not isHhdmCovered(phys, size):
    return false
  if phys > MaxU64 - hhdmOffsetValue:
    return false
  let virt = hhdmOffsetValue + phys
  if not isCanonical(virt):
    return false
  if size > 0'u64 and size - 1'u64 > MaxU64 - virt:
    return false
  if size > 1'u64 and not isCanonical(virt + size - 1'u64):
    return false
  true

proc isHhdmPointerMapped*(pointerValue, size: uint64): bool =
  ## True when [pointerValue, pointerValue + size) is an HHDM virtual range
  ## covered by the validated Limine memory map.
  if pointerValue == 0'u64 or size == 0'u64:
    return false
  if pointerValue < hhdmOffsetValue:
    return false
  isHhdmMapped(pointerValue - hhdmOffsetValue, size)

proc physToVirt*(phys, size: uint64, outVirt: var uint64): bool =
  if not isHhdmMapped(phys, size):
    return false
  outVirt = hhdmOffsetValue + phys
  true

proc hhdmOffset*(): uint64 {.inline.} =
  hhdmOffsetValue

proc kernelPhysBase*(): uint64 {.inline.} =
  kernelPhysBaseValue

proc kernelVirtBase*(): uint64 {.inline.} =
  kernelVirtBaseValue

proc kernelSizePages*(): uint64 {.inline.} =
  kernelSizeValue

proc memmapEntryCount*(): int {.inline.} =
  memmapCountValue

proc memmapEntryAt*(index: int): MemmapEntry {.inline.} =
  memmapEntries[index]

proc memoryInitialized*(): bool {.inline.} =
  memoryReady

proc freeFrameCount*(): uint64 {.inline.} =
  freeFrameCountValue

proc isUsableRange*(phys, size: uint64): bool =
  if size == 0'u64 or phys > MaxU64 - size:
    return false
  let endAddr = phys + size
  for i in 0 ..< memmapCountValue:
    let e = memmapEntries[i]
    if e.typ != MemmapUsable:
      continue
    let eEnd = entryEnd(e)
    if phys < eEnd and e.base < endAddr:
      return true
  false

# --- Frame bitmap helpers -------------------------------------------------

proc bitTest(bitmap: var array[BitmapWords, uint64], index: int): bool {.inline.} =
  (bitmap[index shr 6] and (1'u64 shl (index and 63))) != 0'u64

proc setBit(bitmap: var array[BitmapWords, uint64], index: int) {.inline.} =
  bitmap[index shr 6] = bitmap[index shr 6] or
    (1'u64 shl (index and 63))

proc clearBit(bitmap: var array[BitmapWords, uint64], index: int) {.inline.} =
  bitmap[index shr 6] = bitmap[index shr 6] and
    not (1'u64 shl (index and 63))

proc clearBitmap(bitmap: var array[BitmapWords, uint64]) =
  for i in 0 ..< BitmapWords:
    bitmap[i] = 0'u64

proc reserveRange(base, length: uint64) =
  if length == 0'u64:
    return
  let start = alignDownPage(base)
  var finish = alignUpPage(base + length)
  if finish < start:
    finish = MaxTrackedPhys
  if finish > MaxTrackedPhys:
    finish = MaxTrackedPhys
  let first = int(start shr PageShift)
  let last = int(finish shr PageShift)
  for index in first ..< last:
    if bitTest(managedBitmap, index):
      if not bitTest(usedBitmap, index):
        dec freeFrameCountValue
      clearBit(managedBitmap, index)
      clearBit(usedBitmap, index)
      frameRefs[index] = 0'u16

proc zeroFrame(phys: uint64): bool =
  var virt: uint64
  if not physToVirt(phys, FrameSize, virt):
    return false
  let words = cast[ptr UncheckedArray[uint64]](virt)
  for i in 0 ..< int(FrameSize div 8'u64):
    words[i] = 0'u64
  true

proc findDmaSlot(phys: uint64): int =
  if phys == 0'u64:
    return -1
  for i in 0 ..< MaxDmaLeases:
    if dmaLeaseSlots[i].state != dlsFree and dmaLeaseSlots[i].phys == phys:
      return i
  -1

proc isDmaLeased*(phys: uint64): bool =
  findDmaSlot(phys) >= 0

proc frameIndex(phys: uint64): int =
  if not memoryReady or not isPageAligned(phys) or phys >= MaxTrackedPhys:
    return -1
  let index = int(phys shr PageShift)
  if not bitTest(managedBitmap, index) or not bitTest(usedBitmap, index):
    return -1
  index

proc allocFrame*(): uint64 =
  ## Allocate and zero one 4 KiB frame with reference count 1. Returns 0 on
  ## exhaustion.
  if not memoryReady or freeFrameCountValue == 0'u64:
    return 0'u64
  var index = nextSearchIndex
  var scanned = 0
  while scanned < MaxFrames:
    if index >= MaxFrames:
      index = 0
    if bitTest(managedBitmap, index) and not bitTest(usedBitmap, index):
      let phys = uint64(index) shl PageShift
      if zeroFrame(phys):
        setBit(usedBitmap, index)
        frameRefs[index] = 1'u16
        dec freeFrameCountValue
        nextSearchIndex = index + 1
        if nextSearchIndex >= MaxFrames:
          nextSearchIndex = 0
        return phys
    inc index
    inc scanned
  0'u64

proc frameRefCount*(phys: uint64): uint16 {.inline.} =
  ## Return the reference count for a live frame, or 0 for an invalid frame.
  let index = frameIndex(phys)
  if index < 0:
    return 0'u16
  frameRefs[index]

proc retainFrame*(phys: uint64): bool =
  ## Add a reference to a live frame. Rejects invalid frames and saturating
  ## reference-count overflow rather than wrapping.
  let index = frameIndex(phys)
  if index < 0:
    return false
  if frameRefs[index] == high(uint16):
    return false
  frameRefs[index] = frameRefs[index] + 1'u16
  true

proc releaseFrame*(phys: uint64): bool =
  ## Drop one reference to a live frame. The last reference returns the frame
  ## to the free pool; a DMA-leased frame is rejected without changing state.
  let index = frameIndex(phys)
  if index < 0:
    return false
  if isDmaLeased(phys):
    return false
  if frameRefs[index] == 0'u16:
    return false
  frameRefs[index] = frameRefs[index] - 1'u16
  if frameRefs[index] != 0'u16:
    return true
  clearBit(usedBitmap, index)
  inc freeFrameCountValue
  if index < nextSearchIndex:
    nextSearchIndex = index
  true

proc freeFrame*(phys: uint64): bool =
  ## Free an exclusively owned frame (reference count exactly 1). Shared
  ## leaves must be released with `releaseFrame` so a bug cannot drop another
  ## owner's mapping.
  let index = frameIndex(phys)
  if index < 0:
    return false
  if frameRefs[index] != 1'u16:
    return false
  releaseFrame(phys)

proc nextDmaEpoch(): uint64 =
  if nextDmaEpochValue == 0'u64:
    nextDmaEpochValue = 1'u64
  result = nextDmaEpochValue
  inc nextDmaEpochValue
  if nextDmaEpochValue == 0'u64:
    nextDmaEpochValue = 1'u64

proc checkDmaLease(lease: DmaLease, slot: var int): DmaLeaseError =
  if lease.phys == 0'u64:
    return dleInvalidLease
  slot = findDmaSlot(lease.phys)
  if slot < 0:
    return dleInvalidLease
  if lease.epoch == 0'u64 or dmaLeaseSlots[slot].epoch != lease.epoch:
    return dleStaleEpoch
  dleOk

proc dmaLeaseTransition(lease: DmaLease, event: DmaLeaseEvent,
                        chain: uint16): DmaLeaseError =
  var slot = -1
  let err = checkDmaLease(lease, slot)
  if err != dleOk:
    return err
  let s = dmaLeaseSlots[slot]
  let step = dmaLeaseStep(s.state, s.refs, event, chain)
  if step.err != dleOk:
    return step.err
  dmaLeaseSlots[slot].state = step.state
  dmaLeaseSlots[slot].refs = step.refs
  dleOk

proc dmaLeaseAlloc*(outLease: var DmaLease): bool =
  ## Allocate a zeroed frame and lease it to a device with a fresh epoch.
  outLease = DmaLease()
  if not memoryReady:
    return false
  var slot = -1
  for i in 0 ..< MaxDmaLeases:
    if dmaLeaseSlots[i].state == dlsFree:
      slot = i
      break
  if slot < 0:
    return false
  let phys = allocFrame()
  if phys == 0'u64:
    return false
  let epoch = nextDmaEpoch()
  dmaLeaseSlots[slot] = DmaLeaseSlot(phys: phys, epoch: epoch,
    state: dlsLeased, refs: 0'u64)
  inc dmaLeaseCountValue
  outLease = DmaLease(phys: phys, epoch: epoch)
  true

proc dmaLeasePublish*(lease: DmaLease, chain: uint16): DmaLeaseError =
  ## Record that a descriptor chain or queue attachment may reference the
  ## frame. The device may access it until the reference completes or a reset
  ## barrier is confirmed.
  dmaLeaseTransition(lease, dlePublish, chain)

proc dmaLeaseComplete*(lease: DmaLease, chain: uint16): DmaLeaseError =
  ## Retire one observed completion. A late completion on a retiring lease
  ## clears its reference but does not permit release before reset confirmation.
  dmaLeaseTransition(lease, dleComplete, chain)

proc dmaLeaseBeginRetire*(lease: DmaLease): DmaLeaseError =
  ## Mark a stop or reset as requested. New references are refused and release
  ## remains blocked until dmaLeaseConfirmReset().
  dmaLeaseTransition(lease, dleBeginRetire, 0'u16)

proc dmaLeaseConfirmReset*(lease: DmaLease): DmaLeaseError =
  ## Record the device-reset retirement barrier: the device is confirmed
  ## quiescent, so every outstanding reference is retired.
  dmaLeaseTransition(lease, dleConfirmReset, 0'u16)

proc dmaLeaseRelease*(lease: DmaLease): bool =
  ## Drop device ownership after all references are retired. The caller still
  ## owns the frame and must free it.
  var slot = -1
  if checkDmaLease(lease, slot) != dleOk:
    return false
  let s = dmaLeaseSlots[slot]
  let step = dmaLeaseStep(s.state, s.refs, dleRelease)
  if step.err != dleOk:
    return false
  dmaLeaseSlots[slot] = DmaLeaseSlot()
  dec dmaLeaseCountValue
  true

proc dmaLeaseStatus*(lease: DmaLease, outState: var DmaLeaseState,
                     outRefs: var uint64): DmaLeaseError =
  var slot = -1
  let err = checkDmaLease(lease, slot)
  if err != dleOk:
    return err
  outState = dmaLeaseSlots[slot].state
  outRefs = dmaLeaseSlots[slot].refs
  dleOk

proc dmaLeaseCountInState*(state: DmaLeaseState): int =
  var count = 0
  for i in 0 ..< MaxDmaLeases:
    if dmaLeaseSlots[i].state == state:
      inc count
  count

proc dmaLeaseCount*(): int {.inline.} =
  dmaLeaseCountValue

# --- Limine response validation and initialization -----------------------

proc validHhdmPointer(pointerValue, size: uint64): bool =
  if pointerValue < hhdmOffsetValue:
    return false
  isHhdmMapped(pointerValue - hhdmOffsetValue, size)

proc initializeBitmap(): MemoryError =
  clearBitmap(managedBitmap)
  clearBitmap(usedBitmap)
  freeFrameCountValue = 0'u64
  nextSearchIndex = 0
  for i in 0 ..< memmapCountValue:
    let e = memmapEntries[i]
    if e.typ != MemmapUsable:
      continue
    let first = int(e.base shr PageShift)
    let last = int(entryEnd(e) shr PageShift)
    for index in first ..< last:
      if not bitTest(managedBitmap, index):
        setBit(managedBitmap, index)
        inc freeFrameCountValue

  reserveRange(0'u64, FrameSize)
  reserveRange(kernelPhysBaseValue, kernelSizeValue)

  if freeFrameCountValue == 0'u64:
    return meNoFrames
  meOk

proc memoryInit*(): MemoryError =
  ## Validate Limine memory responses and initialize the frame allocator.
  ## Returns meOk on success, or a failure reason.
  if memoryReady:
    return meOk

  let hhdmResp = hhdmResponse()
  if hhdmResp == nil:
    return meMissingHhdm
  let offset = hhdmResp.offset
  if offset == 0'u64:
    return meHhdmZero
  if not isPageAligned(offset):
    return meHhdmUnaligned
  if not isCanonical(offset):
    return meHhdmNonCanonical
  hhdmOffsetValue = offset

  let mapResp = memmapResponse()
  if mapResp == nil:
    return meMissingMemmap
  let count = mapResp.entryCount
  if count == 0'u64:
    return meMemmapEmpty
  if count > uint64(MaxMemmapEntries):
    return meMemmapTooMany
  let entriesPtr = mapResp.entries
  if entriesPtr == nil:
    return meMemmapEntriesNull

  var localEntries: array[MaxMemmapEntries, MemmapEntry]
  var entryPointers: array[MaxMemmapEntries, uint64]
  for i in 0 ..< int(count):
    let ep = entriesPtr[i]
    if ep == nil:
      return meMemmapEntryNull
    entryPointers[i] = cast[uint64](ep)
    localEntries[i] = MemmapEntry(
      base: ep.base,
      length: ep.length,
      typ: ep.typ
    )

  let mapError = validateMemmap(localEntries.toOpenArray(0, int(count) - 1))
  if mapError != meOk:
    return mapError

  memmapCountValue = int(count)
  for i in 0 ..< memmapCountValue:
    memmapEntries[i] = localEntries[i]

  if not validHhdmPointer(cast[uint64](hhdmResp), 16'u64):
    return meHhdmResponseOutside
  if not validHhdmPointer(cast[uint64](mapResp), 24'u64):
    return meMemmapResponseOutside
  if not validHhdmPointer(cast[uint64](entriesPtr), count * 8'u64):
    return meEntriesArrayOutside
  for i in 0 ..< int(count):
    if not validHhdmPointer(entryPointers[i], 24'u64):
      return meEntryOutside

  let execResp = executableAddressResponse()
  if execResp == nil:
    return meMissingExec
  if not validHhdmPointer(cast[uint64](execResp), 24'u64):
    return meExecResponseOutside

  let physBase = execResp.physicalBase
  let virtBase = execResp.virtualBase
  if not isPageAligned(physBase):
    return meExecPhysUnaligned
  if not isPageAligned(virtBase):
    return meExecVirtUnaligned

  let kernelStart = cast[uint64](addr kernelStartSymbol)
  let kernelEnd = cast[uint64](addr kernelEndSymbol)
  if kernelEnd <= kernelStart:
    return meKernelRange
  if virtBase != kernelStart:
    return meExecVirtMismatch
  let kernelSpan = kernelEnd - kernelStart
  if kernelSpan > MaxU64 - PageMask:
    return meKernelSpanOverflow
  let alignedSpan = alignUpPage(kernelSpan)
  if physBase > MaxU64 - alignedSpan:
    return meKernelPhysOverflow
  if isUsableRange(physBase, alignedSpan):
    return meKernelOverlapsUsable
  if not isHhdmMapped(physBase, alignedSpan):
    return meKernelNotHhdm

  kernelPhysBaseValue = physBase
  kernelVirtBaseValue = virtBase
  kernelSizeValue = alignedSpan

  let bitmapError = initializeBitmap()
  if bitmapError != meOk:
    return bitmapError

  memoryReady = true
  meOk

# --- Physical-ownership self-test ----------------------------------------

proc memTestFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: MEM FAIL: ")
  discard serial.writeString(reason)
  discard serial.writeString("\n")
  katanaHalt()

proc expectMapRejected(entries: openArray[MemmapEntry], reason: string) =
  if validateMemmap(entries) == meOk:
    memTestFail(reason)

proc memTestRequested*(): bool =
  when KatanaMemTest >= 0:
    KatanaMemTest > 0
  else:
    false

proc runMemorySelfTest*() =
  ## Exercise validation, allocation, release, reuse, and exhaustion.
  var valid: array[2, MemmapEntry]
  valid[0] = MemmapEntry(base: 0x1000'u64, length: 0x1000'u64,
                         typ: MemmapUsable)
  valid[1] = MemmapEntry(base: 0x2000'u64, length: 0x1000'u64,
                         typ: MemmapReserved)
  if validateMemmap(valid) != meOk:
    memTestFail("valid synthetic memory map rejected")

  var bad: array[1, MemmapEntry]
  bad[0] = MemmapEntry(base: 0xFFFFFFFFFFFFF000'u64,
                       length: 0x2000'u64, typ: MemmapReserved)
  expectMapRejected(bad, "overflowing memory map accepted")

  bad[0] = MemmapEntry(base: 0x1001'u64, length: 0x1000'u64,
                       typ: MemmapUsable)
  expectMapRejected(bad, "unaligned usable map accepted")

  bad[0] = MemmapEntry(base: 0x1000'u64, length: 0'u64,
                       typ: MemmapReserved)
  expectMapRejected(bad, "zero-length map accepted")

  bad[0] = MemmapEntry(base: 0x1000'u64, length: 0x1000'u64,
                       typ: 9'u64)
  expectMapRejected(bad, "unknown memory-map type accepted")

  var overlap: array[2, MemmapEntry]
  overlap[0] = MemmapEntry(base: 0x1000'u64, length: 0x1000'u64,
                           typ: MemmapUsable)
  overlap[1] = MemmapEntry(base: 0x1800'u64, length: 0x1000'u64,
                           typ: MemmapReserved)
  expectMapRejected(overlap, "overlapping usable map accepted")

  var unsorted: array[2, MemmapEntry]
  unsorted[0] = MemmapEntry(base: 0x2000'u64, length: 0x1000'u64,
                            typ: MemmapReserved)
  unsorted[1] = MemmapEntry(base: 0x1000'u64, length: 0x1000'u64,
                            typ: MemmapUsable)
  expectMapRejected(unsorted, "unsorted memory map accepted")

  let initialFree = freeFrameCountValue
  let frameA = allocFrame()
  let frameB = allocFrame()
  if frameA == 0'u64 or frameB == 0'u64:
    memTestFail("initial allocation failed")
  if frameA == frameB:
    memTestFail("allocator returned the same frame twice")
  if not isPageAligned(frameA) or not isPageAligned(frameB):
    memTestFail("allocator returned an unaligned frame")
  if freeFrameCountValue != initialFree - 2'u64:
    memTestFail("free-frame count did not decrease")

  var virtA: uint64
  if not physToVirt(frameA, FrameSize, virtA):
    memTestFail("allocated frame is not HHDM mapped")
  let wordsA = cast[ptr UncheckedArray[uint64]](virtA)
  for i in 0 ..< int(FrameSize div 8'u64):
    wordsA[i] = 0xA5A55A5A12345678'u64

  if not freeFrame(frameA):
    memTestFail("valid free rejected")
  if freeFrame(frameA):
    memTestFail("double free accepted")
  if freeFrame(frameA + 1'u64):
    memTestFail("unaligned free accepted")
  if freeFrame(kernelPhysBaseValue):
    memTestFail("free of kernel frame accepted")
  if freeFrame(0'u64):
    memTestFail("free of reserved frame zero accepted")

  let frameC = allocFrame()
  if frameC != frameA:
    memTestFail("freed frame was not reused")
  for i in 0 ..< int(FrameSize div 8'u64):
    if wordsA[i] != 0'u64:
      memTestFail("allocated frame was not zeroed")
  if not freeFrame(frameB) or not freeFrame(frameC):
    memTestFail("cleanup free failed")
  if freeFrameCountValue != initialFree:
    memTestFail("free-frame count did not return to initial value")

  var allocated = 0'u64
  var lastFrame = 0'u64
  while true:
    let frame = allocFrame()
    if frame == 0'u64:
      break
    lastFrame = frame
    inc allocated
    if allocated > initialFree:
      memTestFail("allocator over-allocated")
  if allocated != initialFree:
    memTestFail("allocator did not exhaust exactly")
  if freeFrameCountValue != 0'u64:
    memTestFail("free-frame count nonzero at exhaustion")
  if allocFrame() != 0'u64:
    memTestFail("allocation succeeded after exhaustion")
  if not freeFrame(lastFrame):
    memTestFail("free failed after exhaustion")
  if allocFrame() == 0'u64:
    memTestFail("allocation failed after freeing one frame")

  discard serial.writeString("KATANA: MEM OK\n")
  katanaHalt()
