## Single system console terminal device.
##
## Reading drains the interrupt-fed console input ring through the fixed
## line discipline: canonical mode buffers/edits whole lines and echoes through
## the terminal sink, while raw mode passes bytes through verbatim. Writing
## uses the terminal sink so framebuffer ANSI rendering and raw COM1 mirroring
## stay unchanged.

import ./console
import ./consoleinput
import ./exceptions
import ./line
import ./signals

const
  TtyAccessRead* = 0'u8
  TtyAccessWrite* = 1'u8
  TtyAccessReadWrite* = 2'u8
  TtyAccessMask* = 3'u8

var
  lineDisc: LineDiscipline
  lineReady = false

proc ensureLine() {.inline.} =
  if not lineReady:
    lineInit(lineDisc)
    lineReady = true

proc ttyInit*() =
  var guard = irqLock()
  lineInit(lineDisc)
  lineReady = true
  irqUnlock(guard)

proc ttyCanRead*(access: uint8): bool {.inline.} =
  (access and TtyAccessWrite) == 0'u8 or
    (access and TtyAccessReadWrite) == TtyAccessReadWrite

proc ttyCanWrite*(access: uint8): bool {.inline.} =
  (access and TtyAccessWrite) != 0'u8 or
    (access and TtyAccessReadWrite) == TtyAccessReadWrite

proc ttyWriteBytes*(src: ptr uint8, length: uint64): bool =
  ## Render/write bytes through the console terminal sink. Returns false only
  ## when the underlying framebuffer or serial sink reports failure.
  if src.isNil and length > 0'u64:
    return false
  let bytes = cast[ptr UncheckedArray[uint8]](src)
  var i = 0'u64
  while i < length:
    if not consoleWriteTerminalChar(char(bytes[int(i)])):
      return false
    i = i + 1'u64
  true

proc writeEcho(res: var LineFeedResult) =
  if res.echoLen > 0'u32:
    discard ttyWriteBytes(addr res.echo[0], uint64(res.echoLen))
  var n = res.eraseBackspaces
  var seq = [8'u8, 32'u8, 8'u8]
  while n > 0'u32:
    discard ttyWriteBytes(addr seq[0], 3'u64)
    n = n - 1'u32

proc ttyGetFlags*(): uint64 =
  ensureLine()
  var guard = irqLock()
  result = lineDisc.flags
  irqUnlock(guard)

proc ttySetFlags*(flags: uint64): bool =
  ensureLine()
  var guard = irqLock()
  result = lineSetFlags(lineDisc, flags)
  irqUnlock(guard)

proc ttyIsCanonical*(): bool =
  ensureLine()
  var guard = irqLock()
  result = lineIsCanonical(lineDisc)
  irqUnlock(guard)

proc ttyAuditSnapshot*(): LineAudit =
  ensureLine()
  var guard = irqLock()
  result = lineDisc.audit
  irqUnlock(guard)

proc ttyPeekInput*(dst: ptr uint8, maxLen: uint64, outGot: var uint64,
    outEvent: var uint64, outSignal: var uint64): bool =
  ## Peek ready terminal input without consuming it. Raw mode copies raw ring
  ## bytes; canonical mode first drains the raw ring through the line
  ## discipline (echoing and returning any SIGINT event), then peeks completed
  ## lines or EOF/interrupt events. Returns false when a blocking read should
  ## wait on the console channel.
  outGot = 0'u64
  outEvent = 0'u64
  outSignal = 0'u64
  ensureLine()
  if not ttyIsCanonical():
    return consoleInputPeek(dst, maxLen, outGot)
  var guard = irqLock()
  if not lineIsCanonical(lineDisc):
    irqUnlock(guard)
    return consoleInputPeek(dst, maxLen, outGot)
  while true:
    var rawByte = 0'u8
    var n = 0'u64
    if not consoleInputPeek(addr rawByte, 1'u64, n) or n == 0'u64:
      break
    consoleInputConsume(1'u64)
    var res: LineFeedResult
    lineFeed(lineDisc, rawByte, res)
    writeEcho(res)
    if res.event == leSigInt:
      outSignal = SignalInt
  result = linePeek(lineDisc, dst, maxLen, outGot, outEvent)
  irqUnlock(guard)

proc ttyConsumeInput*(amount: uint64, event: uint64) =
  ensureLine()
  if not ttyIsCanonical():
    if amount > 0'u64:
      consoleInputConsume(amount)
    return
  var guard = irqLock()
  if amount > 0'u64:
    lineConsume(lineDisc, amount)
  elif event != 0'u64:
    lineConsumeEvent(lineDisc)
  irqUnlock(guard)

proc ttyInputWaitBlocked*() {.inline.} =
  consoleInputWaitBlocked()

proc ttyInputWaitChannel*(): pointer {.inline.} =
  consoleWaitChannelAddr()
