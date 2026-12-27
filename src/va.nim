## Bounded static kernel virtual-address window allocator.
##
## All dynamic kernel MMIO and test mappings are carved from one documented
## arena. The allocator is a fixed-capacity table of live windows with a
## generation tag per window, so release is safe against stale handles and no
## heap or dynamic growth is required. Allocation is deterministic first-fit.

import ./address

const
  VaArenaBase* = 0x0000004000000000'u64
  VaArenaSize* = 0x0000001000000000'u64 # 64 GiB
  MaxVaWindows* = 32
  MaxU64 = 0xFFFFFFFFFFFFFFFF'u64

type
  VaError* = enum
    vaOk,
    vaInvalidRequest,
    vaOutOfMemory,
    vaStaleHandle

  VaWindow* = object
    base*: uint64
    size*: uint64
    slot*: int
    generation*: uint32

  VaSlot = object
    base: uint64
    size: uint64
    used: bool
    generation: uint32

  VaAllocator* = object
    arenaBase*: uint64
    arenaSize*: uint64
    slots: array[MaxVaWindows, VaSlot]
    nextGeneration: uint32

var kernelVaAllocator = VaAllocator(
  arenaBase: VaArenaBase,
  arenaSize: VaArenaSize,
  nextGeneration: 1'u32
)

proc isPowerOfTwo(value: uint64): bool {.inline.} =
  value != 0'u64 and (value and (value - 1'u64)) == 0'u64

proc alignCandidate(value, alignment: uint64,
                    outAligned: var uint64): bool =
  if (value and (alignment - 1'u64)) == 0'u64:
    outAligned = value
    return true
  let add = alignment - (value and (alignment - 1'u64))
  if value > MaxU64 - add:
    return false
  outAligned = value + add
  true

proc vaAllocatorInit*(a: var VaAllocator, base, size: uint64) =
  a.arenaBase = base
  a.arenaSize = size
  a.nextGeneration = 1'u32
  for i in 0 ..< MaxVaWindows:
    a.slots[i] = VaSlot()

proc vaAllocIn*(a: var VaAllocator, size, alignment: uint64,
                outWindow: var VaWindow): VaError =
  outWindow = VaWindow()
  if not isPageAligned(size) or size == 0'u64 or
      alignment < PageSize or not isPowerOfTwo(alignment):
    return vaInvalidRequest
  if a.arenaSize == 0'u64 or a.arenaBase > MaxU64 - a.arenaSize:
    return vaInvalidRequest
  let arenaEnd = a.arenaBase + a.arenaSize
  if size > a.arenaSize:
    return vaOutOfMemory

  var slotIndex = -1
  for i in 0 ..< MaxVaWindows:
    if not a.slots[i].used:
      slotIndex = i
      break
  if slotIndex < 0:
    return vaOutOfMemory

  var candidate: uint64
  if not alignCandidate(a.arenaBase, alignment, candidate):
    return vaOutOfMemory
  while true:
    if candidate > arenaEnd or size > arenaEnd - candidate:
      return vaOutOfMemory
    var moved = false
    for i in 0 ..< MaxVaWindows:
      if not a.slots[i].used:
        continue
      let usedBase = a.slots[i].base
      if usedBase > MaxU64 - a.slots[i].size:
        return vaOutOfMemory
      let usedEnd = usedBase + a.slots[i].size
      if candidate < usedEnd and usedBase < candidate + size:
        var nextCandidate: uint64
        if not alignCandidate(usedEnd, alignment, nextCandidate):
          return vaOutOfMemory
        candidate = nextCandidate
        moved = true
        break
    if not moved:
      break

  var generation = a.nextGeneration
  if generation == 0'u32:
    generation = 1'u32
  a.nextGeneration = generation + 1'u32
  if a.nextGeneration == 0'u32:
    a.nextGeneration = 1'u32

  a.slots[slotIndex] = VaSlot(
    base: candidate,
    size: size,
    used: true,
    generation: generation
  )
  outWindow = VaWindow(
    base: candidate,
    size: size,
    slot: slotIndex,
    generation: generation
  )
  vaOk

proc vaReleaseIn*(a: var VaAllocator, window: VaWindow): VaError =
  if window.slot < 0 or window.slot >= MaxVaWindows:
    return vaStaleHandle
  let slot = addr a.slots[window.slot]
  if not slot[].used or slot[].base != window.base or
      slot[].size != window.size or slot[].generation != window.generation:
    return vaStaleHandle
  slot[].used = false
  vaOk

proc vaWindowActiveIn*(a: VaAllocator, window: VaWindow): bool =
  if window.slot < 0 or window.slot >= MaxVaWindows:
    return false
  let slot = a.slots[window.slot]
  slot.used and slot.base == window.base and slot.size == window.size and
    slot.generation == window.generation

proc vaInit*() =
  vaAllocatorInit(kernelVaAllocator, VaArenaBase, VaArenaSize)

proc vaAlloc*(size, alignment: uint64, outWindow: var VaWindow): VaError =
  vaAllocIn(kernelVaAllocator, size, alignment, outWindow)

proc vaAllocPages*(pages: uint64, outWindow: var VaWindow): VaError =
  if pages == 0'u64 or pages > MaxU64 div PageSize:
    outWindow = VaWindow()
    return vaInvalidRequest
  vaAllocIn(kernelVaAllocator, pages * PageSize, PageSize, outWindow)

proc vaRelease*(window: VaWindow): VaError =
  vaReleaseIn(kernelVaAllocator, window)

proc vaWindowActive*(window: VaWindow): bool =
  vaWindowActiveIn(kernelVaAllocator, window)
