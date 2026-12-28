## Fixed IRQ ownership layer for external device vectors.
##
## Each vector is claimed by one owner, starts masked, is activated only by an
## explicit unmask after the handler and device are ready, and must be masked
## again before release. The layer installs one dispatch trampoline per vector,
## invokes the owner's top-half handler with its context, and owns EOI so a
## handler cannot forget or double-acknowledge the local APIC. Audit counters
## make duplicate claims, illegal transitions, stale handles, and interrupts
## delivered while masked observable.

import ./exceptions
import ./apic

const
  MaxIrqObjects* = 16
  IrqVectorFirst* = 0x40'u8
  IrqVectorCount* = 32'u8

type
  IrqOwner* = enum
    irqOwnerNone,
    irqOwnerTest,
    irqOwnerVirtioBlk,
    irqOwnerConsole,
    irqOwnerKeyboard

  IrqState* = enum
    irqStateFree,
    irqStateMasked,
    irqStateActive

  IrqHandle* = object
    slot*: uint8
    epoch*: uint32

  IrqError* = enum
    ieOk,
    ieBadOwner,
    ieBadHandler,
    ieOwnerBusy,
    ieNoSlot,
    ieNoVector,
    ieRegisterFailed,
    ieBadHandle,
    ieStaleHandle,
    ieBadState,
    ieMustMask,
    ieMaskFailed,
    ieUnmaskFailed,
    ieUnregisterFailed

  IrqOwnedHandler* = proc(frame: ptr ExceptionFrame,
    ctx: pointer) {.nimcall.}
  IrqMaskHook* = proc(ctx: pointer, masked: bool): bool {.nimcall.}

  IrqOwnershipAudit* = object
    allocCount*: uint64
    releaseCount*: uint64
    unmaskCount*: uint64
    maskCount*: uint64
    ownerBusyRefusals*: uint64
    noSlotRefusals*: uint64
    noVectorRefusals*: uint64
    registerFailures*: uint64
    unregisterFailures*: uint64
    badOwnerRefusals*: uint64
    badHandlerRefusals*: uint64
    badHandleRefusals*: uint64
    staleHandleRefusals*: uint64
    badStateRefusals*: uint64
    mustMaskRefusals*: uint64
    maskHookFailures*: uint64
    unmaskHookFailures*: uint64
    activeNow*: int
    maskedNow*: int
    handlerCalls*: uint64
    maskedIrqCount*: uint64
    unownedIrqCount*: uint64
    lastTopHalfTsc*: uint64
    maxTopHalfTsc*: uint64

  IrqSlot = object
    state: IrqState
    epoch: uint32
    owner: IrqOwner
    vector: uint8
    handler: IrqOwnedHandler
    handlerCtx: pointer
    maskHook: IrqMaskHook
    maskCtx: pointer
    deliveryCount: uint64

var
  slots: array[MaxIrqObjects, IrqSlot]
  slotByVector: array[256, uint8]
  audit: IrqOwnershipAudit

proc checkHandle(handle: IrqHandle): IrqError {.inline.} =
  if int(handle.slot) >= MaxIrqObjects or handle.epoch == 0'u32:
    return ieBadHandle
  let slot = slots[int(handle.slot)]
  if slot.epoch != handle.epoch:
    return ieStaleHandle
  if slot.state == irqStateFree:
    return ieStaleHandle
  ieOk

proc validHandle(handle: IrqHandle): IrqError {.inline.} =
  result = checkHandle(handle)
  if result == ieBadHandle:
    audit.badHandleRefusals = audit.badHandleRefusals + 1'u64
  elif result == ieStaleHandle:
    audit.staleHandleRefusals = audit.staleHandleRefusals + 1'u64

proc irqDispatch(frame: ptr ExceptionFrame) {.nimcall.} =
  if frame.vector > 255'u64:
    audit.unownedIrqCount = audit.unownedIrqCount + 1'u64
    discard apicEoi()
    return
  let vector = uint8(frame.vector)
  let slotMark = slotByVector[int(vector)]
  let start = readTsc()
  if slotMark == 0'u8:
    audit.unownedIrqCount = audit.unownedIrqCount + 1'u64
  else:
    let slot = addr slots[int(slotMark) - 1]
    if slot.state == irqStateActive and not slot.handler.isNil:
      let handler = slot.handler
      let handlerCtx = slot.handlerCtx
      handler(frame, handlerCtx)
      slot.deliveryCount = slot.deliveryCount + 1'u64
      audit.handlerCalls = audit.handlerCalls + 1'u64
    else:
      audit.maskedIrqCount = audit.maskedIrqCount + 1'u64
  discard apicEoi()
  let stop = readTsc()
  let duration = if stop >= start: stop - start else: 0'u64
  audit.lastTopHalfTsc = duration
  if duration > audit.maxTopHalfTsc:
    audit.maxTopHalfTsc = duration

proc findFreeVector(): int =
  for i in 0 ..< int(IrqVectorCount):
    let candidate = uint8(int(IrqVectorFirst) + i)
    var used = false
    for j in 0 ..< MaxIrqObjects:
      if slots[j].state != irqStateFree and slots[j].vector == candidate:
        used = true
        break
    if not used:
      return i
  -1

proc irqAlloc*(owner: IrqOwner, handler: IrqOwnedHandler,
    handlerCtx: pointer = nil, maskHook: IrqMaskHook = nil,
    maskCtx: pointer = nil, outHandle: var IrqHandle): IrqError =
  outHandle = IrqHandle()
  if owner == irqOwnerNone:
    audit.badOwnerRefusals = audit.badOwnerRefusals + 1'u64
    return ieBadOwner
  if handler.isNil:
    audit.badHandlerRefusals = audit.badHandlerRefusals + 1'u64
    return ieBadHandler
  for i in 0 ..< MaxIrqObjects:
    if slots[i].state != irqStateFree and slots[i].owner == owner:
      audit.ownerBusyRefusals = audit.ownerBusyRefusals + 1'u64
      return ieOwnerBusy
  var slotIndex = -1
  for i in 0 ..< MaxIrqObjects:
    if slots[i].state == irqStateFree:
      slotIndex = i
      break
  if slotIndex < 0:
    audit.noSlotRefusals = audit.noSlotRefusals + 1'u64
    return ieNoSlot
  let vectorIndex = findFreeVector()
  if vectorIndex < 0:
    audit.noVectorRefusals = audit.noVectorRefusals + 1'u64
    return ieNoVector
  let vector = uint8(int(IrqVectorFirst) + vectorIndex)
  if not registerIrqHandler(int(vector), irqDispatch):
    audit.registerFailures = audit.registerFailures + 1'u64
    return ieRegisterFailed

  var epoch = slots[slotIndex].epoch
  inc epoch
  if epoch == 0'u32:
    epoch = 1'u32
  slots[slotIndex] = IrqSlot(
    state: irqStateMasked,
    epoch: epoch,
    owner: owner,
    vector: vector,
    handler: handler,
    handlerCtx: handlerCtx,
    maskHook: maskHook,
    maskCtx: maskCtx,
    deliveryCount: 0'u64)
  slotByVector[int(vector)] = uint8(slotIndex + 1)
  audit.allocCount = audit.allocCount + 1'u64
  outHandle = IrqHandle(slot: uint8(slotIndex), epoch: epoch)
  ieOk

proc irqUnmask*(handle: IrqHandle): IrqError =
  let handleErr = validHandle(handle)
  if handleErr != ieOk:
    return handleErr
  let slot = addr slots[int(handle.slot)]
  if slot.state != irqStateMasked:
    audit.badStateRefusals = audit.badStateRefusals + 1'u64
    return ieBadState
  if not slot.maskHook.isNil:
    if not slot.maskHook(slot.maskCtx, false):
      audit.unmaskHookFailures = audit.unmaskHookFailures + 1'u64
      return ieUnmaskFailed
  slot.state = irqStateActive
  audit.unmaskCount = audit.unmaskCount + 1'u64
  ieOk

proc irqMask*(handle: IrqHandle): IrqError =
  let handleErr = validHandle(handle)
  if handleErr != ieOk:
    return handleErr
  let slot = addr slots[int(handle.slot)]
  if slot.state != irqStateActive:
    audit.badStateRefusals = audit.badStateRefusals + 1'u64
    return ieBadState
  if not slot.maskHook.isNil:
    if not slot.maskHook(slot.maskCtx, true):
      audit.maskHookFailures = audit.maskHookFailures + 1'u64
      return ieMaskFailed
  slot.state = irqStateMasked
  audit.maskCount = audit.maskCount + 1'u64
  ieOk

proc irqRelease*(handle: IrqHandle): IrqError =
  let handleErr = validHandle(handle)
  if handleErr != ieOk:
    return handleErr
  let slot = addr slots[int(handle.slot)]
  if slot.state == irqStateActive:
    audit.mustMaskRefusals = audit.mustMaskRefusals + 1'u64
    return ieMustMask
  if slot.state != irqStateMasked:
    audit.badStateRefusals = audit.badStateRefusals + 1'u64
    return ieBadState
  let vector = slot.vector
  if not unregisterIrqHandler(int(vector)):
    audit.unregisterFailures = audit.unregisterFailures + 1'u64
    return ieUnregisterFailed
  slotByVector[int(vector)] = 0'u8
  let epoch = slot.epoch
  slot[] = IrqSlot(epoch: epoch, state: irqStateFree)
  audit.releaseCount = audit.releaseCount + 1'u64
  ieOk

proc irqVector*(handle: IrqHandle): uint8 =
  if checkHandle(handle) != ieOk:
    return 0'u8
  slots[int(handle.slot)].vector

proc irqStateOf*(handle: IrqHandle): IrqState =
  if checkHandle(handle) != ieOk:
    return irqStateFree
  slots[int(handle.slot)].state

proc irqDeliveryCount*(handle: IrqHandle): uint64 =
  if checkHandle(handle) != ieOk:
    return 0'u64
  slots[int(handle.slot)].deliveryCount

proc irqOwnershipAudit*(): IrqOwnershipAudit =
  var guard = irqLock()
  result = audit
  result.activeNow = 0
  result.maskedNow = 0
  for i in 0 ..< MaxIrqObjects:
    case slots[i].state
    of irqStateActive:
      inc result.activeNow
    of irqStateMasked:
      inc result.maskedNow
    of irqStateFree:
      discard
  irqUnlock(guard)
