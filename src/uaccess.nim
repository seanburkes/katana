## Fault-safe user memory access. The kernel never dereferences a ring-3
## pointer directly; every copy is range-checked, runs with interrupts masked
## so the active address space cannot switch, and recovers from a kernel #PF
## by rewriting the saved trap frame to a fixup return path. Faults outside an
## active copy keep the kernel's fail-closed exception behavior.

import ./paging
import ./exceptions

const
  MaxU64 = 0xFFFFFFFFFFFFFFFF'u64

type
  UaccessError* = enum
    uaOk,
    uaFault,
    uaInvalidRange

  UaccessAudit* = object
    fromUserCalls*: uint64
    fromUserFaults*: uint64
    toUserCalls*: uint64
    toUserFaults*: uint64
    stringCalls*: uint64
    rejectedRanges*: uint64
    recoveredFaults*: uint64

var
  katanaUaccessActive {.importc: "katana_uaccess_active".}: uint64
  katanaUaccessFixup {.importc: "katana_uaccess_fixup".}: uint64

  fromUserCallCount {.volatile.}: uint64 = 0
  fromUserFaultCount {.volatile.}: uint64 = 0
  toUserCallCount {.volatile.}: uint64 = 0
  toUserFaultCount {.volatile.}: uint64 = 0
  stringCallCount {.volatile.}: uint64 = 0
  rejectedRangeCount {.volatile.}: uint64 = 0
  recoveredFaultCount {.volatile.}: uint64 = 0

proc katanaCopyUserMem(dst, src, length: uint64): uint64
  {.importc: "katana_copy_user_mem", cdecl.}

proc userRangeOk(va, length: uint64): bool {.inline.} =
  if va < UserAddressSpaceBase or va >= UserAddressSpaceLimit:
    return false
  if length > UserAddressSpaceLimit - va:
    return false
  true

proc kernelFaultHook(frame: ptr ExceptionFrame, vector: int): bool {.nimcall.} =
  if vector != 14 or katanaUaccessActive == 0'u64:
    return false
  let fixup = katanaUaccessFixup
  if fixup == 0'u64:
    return false
  katanaUaccessActive = 0'u64
  katanaUaccessFixup = 0'u64
  recoveredFaultCount = recoveredFaultCount + 1'u64
  frame.rip = fixup
  frame.rax = 1'u64
  true

proc uaccessInit*() =
  ## Install the recoverable-kernel-fault hook. Safe to call once early in
  ## boot, after exceptionsInit and before any user access.
  setKernelFaultHook(kernelFaultHook)

proc uaccessAuditSnapshot*(): UaccessAudit =
  var guard = irqLock()
  result.fromUserCalls = fromUserCallCount
  result.fromUserFaults = fromUserFaultCount
  result.toUserCalls = toUserCallCount
  result.toUserFaults = toUserFaultCount
  result.stringCalls = stringCallCount
  result.rejectedRanges = rejectedRangeCount
  result.recoveredFaults = recoveredFaultCount
  irqUnlock(guard)

proc copyFromUser*(dst: pointer, srcVa: uint64, length: uint64): UaccessError =
  ## Copy `length` bytes from user virtual address `srcVa` into trusted kernel
  ## memory at `dst`. Zero length succeeds without touching either pointer.
  if length == 0'u64:
    return uaOk
  if dst == nil or not userRangeOk(srcVa, length):
    rejectedRangeCount = rejectedRangeCount + 1'u64
    return uaInvalidRange
  fromUserCallCount = fromUserCallCount + 1'u64
  var guard = irqLock()
  let faulted = katanaCopyUserMem(cast[uint64](dst), srcVa, length)
  irqUnlock(guard)
  if faulted != 0'u64:
    fromUserFaultCount = fromUserFaultCount + 1'u64
    return uaFault
  uaOk

proc copyToUser*(dstVa: uint64, src: pointer, length: uint64): UaccessError =
  ## Copy `length` bytes from trusted kernel memory at `src` to user virtual
  ## address `dstVa`. On a fault earlier destination bytes may already have
  ## been written; callers that expose data must stage through kernel memory.
  if length == 0'u64:
    return uaOk
  if src == nil or not userRangeOk(dstVa, length):
    rejectedRangeCount = rejectedRangeCount + 1'u64
    return uaInvalidRange
  toUserCallCount = toUserCallCount + 1'u64
  var guard = irqLock()
  # Break COW mappings in the destination range before the raw copy; pages
  # that remain readonly or unmapped still recover through the fault fixup.
  discard prepareUserWriteRange(dstVa, length)
  let faulted = katanaCopyUserMem(dstVa, cast[uint64](src), length)
  irqUnlock(guard)
  if faulted != 0'u64:
    toUserFaultCount = toUserFaultCount + 1'u64
    return uaFault
  uaOk

proc copyStringFromUser*(dst: ptr uint8, dstCapacity: uint64, srcVa: uint64,
    outLength: var uint64): UaccessError =
  ## Copy a NUL-terminated user string into `dst`, including its terminator.
  ## Fails with uaInvalidRange if no terminator fits in `dstCapacity`, and
  ## with uaFault/uaInvalidRange from the underlying byte copy on bad memory.
  outLength = 0'u64
  stringCallCount = stringCallCount + 1'u64
  if dst == nil or dstCapacity == 0'u64:
    rejectedRangeCount = rejectedRangeCount + 1'u64
    return uaInvalidRange
  let outBytes = cast[ptr UncheckedArray[uint8]](dst)
  var i = 0'u64
  while true:
    if i >= dstCapacity:
      return uaInvalidRange
    if i > MaxU64 - srcVa:
      rejectedRangeCount = rejectedRangeCount + 1'u64
      return uaInvalidRange
    var b: uint8 = 0'u8
    let err = copyFromUser(addr b, srcVa + i, 1'u64)
    if err != uaOk:
      return err
    outBytes[int(i)] = b
    if b == 0'u8:
      outLength = i
      return uaOk
    i = i + 1'u64
