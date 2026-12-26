## Typed address helpers shared by physical memory and paging code.

type
  PhysAddr* = distinct uint64
  VirtAddr* = distinct uint64
  FrameIndex* = distinct uint64

const
  PageSize* = 4096'u64
  PageMask* = PageSize - 1'u64
  PageShift* = 12

proc phys*(value: uint64): PhysAddr {.inline.} =
  PhysAddr(value)

proc virt*(value: uint64): VirtAddr {.inline.} =
  VirtAddr(value)

proc raw*(address: PhysAddr): uint64 {.inline.} =
  uint64(address)

proc raw*(address: VirtAddr): uint64 {.inline.} =
  uint64(address)

proc frameIndex*(address: PhysAddr): FrameIndex {.inline.} =
  FrameIndex(raw(address) shr PageShift)

proc framePhys*(index: FrameIndex): PhysAddr {.inline.} =
  PhysAddr(uint64(index) shl PageShift)

proc isPageAligned*(address: uint64): bool {.inline.} =
  (address and PageMask) == 0'u64

proc alignDownPage*(address: uint64): uint64 {.inline.} =
  address and not PageMask

proc alignUpPage*(address: uint64): uint64 {.inline.} =
  (address + PageMask) and not PageMask

proc isCanonical*(address: uint64): bool {.inline.} =
  ## Four-level x86-64 canonical check: bits 63:47 are all copies of bit 47.
  let upper = address shr 47
  upper == 0'u64 or upper == 0x1FFFF'u64
