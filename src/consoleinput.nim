## Interrupt-driven COM1 console input: a bounded byte ring fed by the serial
## IRQ top half and drained by blocking SYS_READ on fd 0.

import ./serial
import ./acpi
import ./ioapic
import ./irq
import ./exceptions
import ./tasks

const
  ConsoleRingSize* = 256
  ConsoleCom1Gsi* = 4'u32
  ConsoleIsrDrainLimit = 64
  ConsoleGsi = ConsoleCom1Gsi

type
  ConsoleInputError* = enum
    ciOk,
    ciNoIoApic,
    ciIoApicFailed,
    ciIrqFailed,
    ciRouteFailed,
    ciUnmaskFailed

  ConsoleInputAudit* = object
    rxIrqs*: uint64
    rxBytes*: uint64
    ringOverflows*: uint64
    ringHighWater*: uint32
    waitBlocks*: uint64
    wakeups*: uint64
    consumedBytes*: uint64
    irqVector*: uint8
    gsi*: uint32

var
  consoleRing: array[ConsoleRingSize, uint8]
  ringHead = 0'u32
  ringTail = 0'u32
  ringCount = 0'u32
  consoleWaitChannel: uint32 = 0'u32
  consoleInputReadyValue = false

  rxIrqCountValue {.volatile.}: uint64 = 0
  rxByteCountValue {.volatile.}: uint64 = 0
  ringOverflowCountValue {.volatile.}: uint64 = 0
  ringHighWaterValue {.volatile.}: uint32 = 0'u32
  consoleWaitBlockCountValue {.volatile.}: uint64 = 0
  consoleWakeCountValue {.volatile.}: uint64 = 0
  consumedByteCountValue {.volatile.}: uint64 = 0

  consoleIrqHandle: IrqHandle
  consoleIrqVectorValue {.volatile.}: uint8 = 0'u8

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc bootFailConsole*(err: ConsoleInputError) {.noreturn.} =
  discard serial.writeString("KATANA: BOOT FAIL: ")
  case err
  of ciOk: discard serial.writeString("no console input error")
  of ciNoIoApic: discard serial.writeString("no I/O APIC in MADT")
  of ciIoApicFailed: discard serial.writeString("I/O APIC initialization failed")
  of ciIrqFailed: discard serial.writeString("console IRQ allocation failed")
  of ciRouteFailed: discard serial.writeString("console IRQ routing failed")
  of ciUnmaskFailed: discard serial.writeString("console IRQ unmask failed")
  discard serial.writeString("\n")
  katanaHalt()

proc ringPushLocked(value: uint8): bool =
  if ringCount >= uint32(ConsoleRingSize):
    ringOverflowCountValue = ringOverflowCountValue + 1'u64
    return false
  consoleRing[int(ringTail)] = value
  ringTail = (ringTail + 1'u32) mod uint32(ConsoleRingSize)
  ringCount = ringCount + 1'u32
  if ringCount > ringHighWaterValue:
    ringHighWaterValue = ringCount
  true

proc ringPopLocked(): int =
  if ringCount == 0'u32:
    return -1
  result = int(consoleRing[int(ringHead)])
  ringHead = (ringHead + 1'u32) mod uint32(ConsoleRingSize)
  ringCount = ringCount - 1'u32

proc consoleIrqHandler(frame: ptr ExceptionFrame,
    ctx: pointer) {.nimcall.} =
  discard frame
  discard ctx
  rxIrqCountValue = rxIrqCountValue + 1'u64
  var pushed = false
  var drained = 0
  while drained < ConsoleIsrDrainLimit and serial.rxReady():
    let b = serial.readByteNow()
    if ringPushLocked(b):
      rxByteCountValue = rxByteCountValue + 1'u64
      pushed = true
    inc drained
  if pushed:
    let woke = taskWakeChannelFromIrq(addr consoleWaitChannel)
    if woke > 0'u64:
      consoleWakeCountValue = consoleWakeCountValue + woke

proc consoleIrqMaskHook(ctx: pointer, masked: bool): bool {.nimcall.} =
  discard ctx
  ioapicSetGsiMasked(ConsoleGsi, masked)

proc consoleInputInit*(): ConsoleInputError =
  if consoleInputReadyValue:
    return ciOk
  let madt = madtInfo()
  if madt.ioApicCount == 0'u32 or madt.ioApicPhys == 0'u64:
    return ciNoIoApic
  if ioapicInit(madt.ioApicPhys, madt.ioApicGsiBase) != iaOk:
    return ciIoApicFailed
  if ConsoleGsi < madt.ioApicGsiBase:
    return ciRouteFailed
  if irqAlloc(irqOwnerConsole, consoleIrqHandler, nil, consoleIrqMaskHook,
      nil, consoleIrqHandle) != ieOk:
    return ciIrqFailed
  let vector = irqVector(consoleIrqHandle)
  if ioapicRouteGsi(ConsoleGsi, vector, madt.bspApicId) != iaOk:
    discard irqRelease(consoleIrqHandle)
    return ciRouteFailed
  consoleIrqVectorValue = vector
  serial.enableRxIrq()
  if irqUnmask(consoleIrqHandle) != ieOk:
    serial.disableRxIrq()
    discard irqMask(consoleIrqHandle)
    discard irqRelease(consoleIrqHandle)
    return ciUnmaskFailed
  consoleInputReadyValue = true
  ciOk

proc consoleWaitChannelAddr*(): pointer {.inline.} =
  cast[pointer](addr consoleWaitChannel)

proc consoleInputReady*(): bool {.inline.} =
  consoleInputReadyValue

proc consoleInputPeek*(dst: ptr uint8, maxLen: uint64,
    outN: var uint64): bool =
  ## Copy up to `maxLen` buffered bytes without consuming them.
  outN = 0'u64
  var guard = irqLock()
  if maxLen == 0'u64 or ringCount == 0'u32 or dst.isNil:
    result = ringCount > 0'u32
    irqUnlock(guard)
    return
  var n = maxLen
  if n > uint64(ringCount):
    n = uint64(ringCount)
  let d = cast[ptr UncheckedArray[uint8]](dst)
  var i = 0'u64
  while i < n:
    d[int(i)] = consoleRing[int((ringHead + uint32(i)) mod
      uint32(ConsoleRingSize))]
    i = i + 1'u64
  outN = n
  result = true
  irqUnlock(guard)

proc consoleInputConsume*(amount: uint64) =
  var guard = irqLock()
  var consumed = amount
  if consumed > uint64(ringCount):
    consumed = uint64(ringCount)
  var n = 0'u64
  while n < consumed:
    discard ringPopLocked()
    n = n + 1'u64
  consumedByteCountValue = consumedByteCountValue + consumed
  irqUnlock(guard)

proc consoleInputWaitBlocked*() {.inline.} =
  consoleWaitBlockCountValue = consoleWaitBlockCountValue + 1'u64

proc consoleInputHasData*(): bool {.inline.} =
  ringCount > 0'u32

proc consoleInputAudit*(): ConsoleInputAudit =
  var guard = irqLock()
  result.rxIrqs = rxIrqCountValue
  result.rxBytes = rxByteCountValue
  result.ringOverflows = ringOverflowCountValue
  result.ringHighWater = ringHighWaterValue
  result.waitBlocks = consoleWaitBlockCountValue
  result.wakeups = consoleWakeCountValue
  result.consumedBytes = consumedByteCountValue
  result.irqVector = consoleIrqVectorValue
  result.gsi = ConsoleGsi
  irqUnlock(guard)

proc consoleInputResetForTest*() =
  var guard = irqLock()
  ringHead = 0'u32
  ringTail = 0'u32
  ringCount = 0'u32
  rxIrqCountValue = 0'u64
  rxByteCountValue = 0'u64
  ringOverflowCountValue = 0'u64
  ringHighWaterValue = 0'u32
  consoleWaitBlockCountValue = 0'u64
  consoleWakeCountValue = 0'u64
  consumedByteCountValue = 0'u64
  irqUnlock(guard)

proc consoleInputInjectForTest*(value: uint8): bool =
  var guard = irqLock()
  result = ringPushLocked(value)
  irqUnlock(guard)

proc consoleInputTakeForTest*(): int =
  var guard = irqLock()
  result = ringPopLocked()
  irqUnlock(guard)
