## Pure helpers for the split-virtqueue layout and the bounded in-flight chain
## table. Nothing here touches hardware or allocates, so deterministic tests can
## prove ring slot masking/wrap, descriptor-chain head bounds, and generation-
## tagged handle lifecycle rules before the live driver uses them.

const
  VqMaxInflight* = 4
  VqMaxQueueSize* = 16'u16
  VqDescriptorsPerChain* = 3'u16
  VqMaxRequestSectors* = 8'u32

type
  VqHandle* = object
    slot*: uint8
    generation*: uint16

  VqSlotState* = enum
    vqsFree,
    vqsActive,
    vqsCompleted

  VqSlot* = object
    state*: VqSlotState
    generation*: uint16

  VqTable* = object
    slots*: array[VqMaxInflight, VqSlot]
    nextGeneration*: uint16

proc vqNextGeneration*(current: uint16): uint16 {.inline.} =
  result = current + 1'u16
  if result == 0'u16:
    result = 1'u16

proc vqAllocSlot*(t: var VqTable, outHandle: var VqHandle): bool =
  ## Reserve a free chain slot and return its generation-tagged handle.
  for i in 0 ..< VqMaxInflight:
    if t.slots[i].state == vqsFree:
      let gen = if t.nextGeneration == 0'u16: 1'u16 else: t.nextGeneration
      t.nextGeneration = vqNextGeneration(gen)
      t.slots[i] = VqSlot(state: vqsActive, generation: gen)
      outHandle = VqHandle(slot: uint8(i), generation: gen)
      return true
  false

proc vqHandleSlot(t: VqTable, handle: VqHandle): int =
  if int(handle.slot) >= VqMaxInflight:
    return -1
  let s = t.slots[int(handle.slot)]
  if s.state == vqsFree or handle.generation == 0'u16 or
      s.generation != handle.generation:
    return -1
  int(handle.slot)

proc vqHandleValid*(t: VqTable, handle: VqHandle): bool =
  vqHandleSlot(t, handle) >= 0

proc vqHandleActive*(t: VqTable, handle: VqHandle): bool =
  let slot = vqHandleSlot(t, handle)
  slot >= 0 and t.slots[slot].state == vqsActive

proc vqHandleCompleted*(t: VqTable, handle: VqHandle): bool =
  let slot = vqHandleSlot(t, handle)
  slot >= 0 and t.slots[slot].state == vqsCompleted

proc vqCompleteSlot*(t: var VqTable, handle: VqHandle): bool =
  let slot = vqHandleSlot(t, handle)
  if slot < 0 or t.slots[slot].state != vqsActive:
    return false
  t.slots[slot].state = vqsCompleted
  true

proc vqReleaseSlot*(t: var VqTable, handle: VqHandle): bool =
  let slot = vqHandleSlot(t, handle)
  if slot < 0 or t.slots[slot].state != vqsCompleted:
    return false
  t.slots[slot].state = vqsFree
  true

proc vqActiveCount*(t: VqTable): int =
  for i in 0 ..< VqMaxInflight:
    if t.slots[i].state == vqsActive:
      inc result

proc vqOccupiedCount*(t: VqTable): int =
  for i in 0 ..< VqMaxInflight:
    if t.slots[i].state != vqsFree:
      inc result

proc vqClearTable*(t: var VqTable) =
  t = VqTable()

proc vqRingSlot*(index, qsize: uint16): uint16 {.inline.} =
  ## Split-ring slot for an index; qsize is required to be a power of two.
  index and (qsize - 1'u16)

proc vqNextIndex*(index: uint16): uint16 {.inline.} =
  index + 1'u16

proc vqChainHead*(slot: int): uint16 {.inline.} =
  uint16(slot * int(VqDescriptorsPerChain))

proc vqChainSlotFromUsedId*(usedId: uint32, qsize: uint16,
                            outSlot: var int): bool =
  ## A used id is the head descriptor of a fixed 3-descriptor chain. Validate
  ## alignment, slot range, and that the whole chain lies inside the queue.
  if usedId > 0xFFFF'u32:
    return false
  let head = uint16(usedId)
  if head mod VqDescriptorsPerChain != 0'u16:
    return false
  let slot = int(head div VqDescriptorsPerChain)
  if slot < 0 or slot >= VqMaxInflight:
    return false
  if uint32(head) + uint32(VqDescriptorsPerChain) > uint32(qsize):
    return false
  outSlot = slot
  true

proc vqSectorSpanValid*(sector: uint64, count: uint32,
                        capacity: uint64): bool =
  if count == 0'u32 or count > VqMaxRequestSectors or capacity == 0'u64:
    return false
  if sector >= capacity:
    return false
  uint64(count) <= capacity - sector
