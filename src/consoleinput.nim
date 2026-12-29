## Interrupt-driven console input: one bounded byte ring fed by the COM1 UART
## and PS/2 keyboard IRQ top halves and drained by blocking SYS_READ on fd 0.

import ./serial
import ./keyboard
import ./acpi
import ./ioapic
import ./irq
import ./exceptions
import ./tasks

const
  ConsoleRingSize* = 256
  ConsoleCom1Gsi* = 4'u32
  ConsoleKeyboardIrq* = 1'u8
  ConsoleIsrDrainLimit = 64
  KeyboardIsrDrainLimit = 64

type
  ConsoleInputByteHook* = proc(value: uint8): bool {.nimcall.}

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
    keyboardIrqs*: uint64
    keyboardBytes*: uint64
    keyboardScancodes*: uint64
    keyboardDrops*: uint64
    keyboardReady*: bool
    keyboardError*: uint32
    keyboardIrqVector*: uint8
    keyboardGsi*: uint32

var
  consoleRing: array[ConsoleRingSize, uint8]
  ringHead = 0'u32
  ringTail = 0'u32
  ringCount = 0'u32
  consoleWaitChannel: uint32 = 0'u32
  consoleInputReadyValue = false
  consoleGsiValue = ConsoleCom1Gsi
  keyboardState: KeyboardState
  keyboardReadyValue = false
  keyboardErrorValue = 0'u32
  keyboardGsiValue = uint32(ConsoleKeyboardIrq)

  rxIrqCountValue {.volatile.}: uint64 = 0
  rxByteCountValue {.volatile.}: uint64 = 0
  ringOverflowCountValue {.volatile.}: uint64 = 0
  ringHighWaterValue {.volatile.}: uint32 = 0'u32
  consoleWaitBlockCountValue {.volatile.}: uint64 = 0
  consoleWakeCountValue {.volatile.}: uint64 = 0
  consumedByteCountValue {.volatile.}: uint64 = 0
  keyboardIrqCountValue {.volatile.}: uint64 = 0
  keyboardByteCountValue {.volatile.}: uint64 = 0
  keyboardScancodeCountValue {.volatile.}: uint64 = 0
  keyboardDropCountValue {.volatile.}: uint64 = 0

  consoleIrqHandle: IrqHandle
  consoleIrqVectorValue {.volatile.}: uint8 = 0'u8
  keyboardIrqHandle: IrqHandle
  keyboardIrqVectorValue {.volatile.}: uint8 = 0'u8
  inputByteHook: ConsoleInputByteHook = nil

proc setConsoleInputByteHook*(hook: ConsoleInputByteHook) =
  inputByteHook = hook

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

proc wakeConsoleReaders() =
  let woke = taskWakeChannelFromIrq(addr consoleWaitChannel)
  if woke > 0'u64:
    consoleWakeCountValue = consoleWakeCountValue + woke

proc consoleIrqHandler(frame: ptr ExceptionFrame,
    ctx: pointer) {.nimcall.} =
  discard frame
  discard ctx
  rxIrqCountValue = rxIrqCountValue + 1'u64
  var pushed = false
  var drained = 0
  while drained < ConsoleIsrDrainLimit and serial.rxReady():
    let b = serial.readByteNow()
    if not inputByteHook.isNil and inputByteHook(b):
      rxByteCountValue = rxByteCountValue + 1'u64
      consumedByteCountValue = consumedByteCountValue + 1'u64
      pushed = true
    elif ringPushLocked(b):
      rxByteCountValue = rxByteCountValue + 1'u64
      pushed = true
    inc drained
  if pushed:
    wakeConsoleReaders()

proc keyboardIrqHandler(frame: ptr ExceptionFrame,
    ctx: pointer) {.nimcall.} =
  discard frame
  discard ctx
  keyboardIrqCountValue = keyboardIrqCountValue + 1'u64
  var pushed = false
  var drained = 0
  while drained < KeyboardIsrDrainLimit and keyboard.keyboardHasOutput():
    let scan = keyboard.keyboardReadScancode()
    keyboardScancodeCountValue = keyboardScancodeCountValue + 1'u64
    let translated = keyboard.keyboardHandleScancode(keyboardState, scan)
    if translated >= 0:
      let b = uint8(translated)
      if not inputByteHook.isNil and inputByteHook(b):
        keyboardByteCountValue = keyboardByteCountValue + 1'u64
        consumedByteCountValue = consumedByteCountValue + 1'u64
        pushed = true
      elif ringPushLocked(b):
        keyboardByteCountValue = keyboardByteCountValue + 1'u64
        pushed = true
      else:
        keyboardDropCountValue = keyboardDropCountValue + 1'u64
    inc drained
  if pushed:
    wakeConsoleReaders()

proc consoleIrqMaskHook(ctx: pointer, masked: bool): bool {.nimcall.} =
  discard ctx
  ioapicSetGsiMasked(consoleGsiValue, masked)

proc keyboardIrqMaskHook(ctx: pointer, masked: bool): bool {.nimcall.} =
  discard ctx
  ioapicSetGsiMasked(keyboardGsiValue, masked)

proc resolveIrq(madt: MadtInfo, sourceIrq: uint8,
    outGsi: var uint32, outActiveLow, outLevel: var bool): bool =
  var flags = 0'u16
  if not madtResolveLegacyIrq(madt, sourceIrq, outGsi, flags):
    return false
  if not madtDecodeIrqTrigger(flags, outActiveLow, outLevel):
    return false
  outGsi >= madt.ioApicGsiBase

proc setupKeyboardInput(madt: MadtInfo) =
  ## Initialize the PS/2 keyboard and its IRQ route as an optional input source.
  ## Failure disables the controller and leaves the serial shell usable.
  keyboardErrorValue = uint32(ord(keyboard.keyboardInit()))
  if keyboardErrorValue != 0'u32:
    return
  keyboardResetState(keyboardState)
  var gsi = 0'u32
  var activeLow = false
  var level = false
  if not resolveIrq(madt, ConsoleKeyboardIrq, gsi, activeLow, level):
    keyboardErrorValue = 0x100'u32
    keyboard.keyboardShutdown()
    return
  keyboardGsiValue = gsi
  if irqAlloc(irqOwnerKeyboard, keyboardIrqHandler, nil, keyboardIrqMaskHook,
      nil, keyboardIrqHandle) != ieOk:
    keyboardErrorValue = 0x100'u32
    keyboard.keyboardShutdown()
    return
  let vector = irqVector(keyboardIrqHandle)
  if ioapicRouteGsiEx(gsi, vector, madt.bspApicId, activeLow, level) != iaOk:
    keyboardErrorValue = 0x100'u32
    discard irqRelease(keyboardIrqHandle)
    keyboard.keyboardShutdown()
    return
  keyboardIrqVectorValue = vector
  if irqUnmask(keyboardIrqHandle) != ieOk:
    keyboardErrorValue = 0x100'u32
    discard irqRelease(keyboardIrqHandle)
    keyboard.keyboardShutdown()
    return
  keyboardReadyValue = true

proc consoleInputInit*(): ConsoleInputError =
  if consoleInputReadyValue:
    return ciOk
  let madt = madtInfo()
  if madt.ioApicCount == 0'u32 or madt.ioApicPhys == 0'u64:
    return ciNoIoApic
  if ioapicInit(madt.ioApicPhys, madt.ioApicGsiBase) != iaOk:
    return ciIoApicFailed
  var gsi = 0'u32
  var activeLow = false
  var level = false
  if not resolveIrq(madt, uint8(ConsoleCom1Gsi), gsi, activeLow, level):
    return ciRouteFailed
  consoleGsiValue = gsi
  if irqAlloc(irqOwnerConsole, consoleIrqHandler, nil, consoleIrqMaskHook,
      nil, consoleIrqHandle) != ieOk:
    return ciIrqFailed
  let vector = irqVector(consoleIrqHandle)
  if ioapicRouteGsiEx(gsi, vector, madt.bspApicId, activeLow, level) != iaOk:
    discard irqRelease(consoleIrqHandle)
    return ciRouteFailed
  consoleIrqVectorValue = vector
  serial.enableRxIrq()
  if irqUnmask(consoleIrqHandle) != ieOk:
    serial.disableRxIrq()
    discard irqMask(consoleIrqHandle)
    discard irqRelease(consoleIrqHandle)
    return ciUnmaskFailed
  setupKeyboardInput(madt)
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

proc consoleInputWake*() =
  wakeConsoleReaders()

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
  result.gsi = consoleGsiValue
  result.keyboardIrqs = keyboardIrqCountValue
  result.keyboardBytes = keyboardByteCountValue
  result.keyboardScancodes = keyboardScancodeCountValue
  result.keyboardDrops = keyboardDropCountValue
  result.keyboardReady = keyboardReadyValue
  result.keyboardError = keyboardErrorValue
  result.keyboardIrqVector = keyboardIrqVectorValue
  result.keyboardGsi = keyboardGsiValue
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
  keyboardIrqCountValue = 0'u64
  keyboardByteCountValue = 0'u64
  keyboardScancodeCountValue = 0'u64
  keyboardDropCountValue = 0'u64
  keyboardResetState(keyboardState)
  irqUnlock(guard)

proc consoleInputInjectForTest*(value: uint8): bool =
  var guard = irqLock()
  result = ringPushLocked(value)
  irqUnlock(guard)

proc consoleInputInjectScancodeForTest*(scancode: uint8): int =
  ## Drive the keyboard model into the shared ring; returns the pushed byte,
  ## -1 when the scancode produced no character, or -2 when the ring was full.
  var guard = irqLock()
  keyboardScancodeCountValue = keyboardScancodeCountValue + 1'u64
  let translated = keyboard.keyboardHandleScancode(keyboardState, scancode)
  if translated < 0:
    result = -1
  elif ringPushLocked(uint8(translated)):
    keyboardByteCountValue = keyboardByteCountValue + 1'u64
    result = translated
  else:
    keyboardDropCountValue = keyboardDropCountValue + 1'u64
    result = -2
  irqUnlock(guard)

proc consoleInputTakeForTest*(): int =
  var guard = irqLock()
  result = ringPopLocked()
  irqUnlock(guard)
