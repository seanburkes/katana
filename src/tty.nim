## Single system console terminal device.
##
## Canonical input is processed directly by the IRQ-fed input hook: the top
## half feeds the pure line discipline, queues echo bytes, and invokes the
## registered terminal-signal hook. Echo is drained on trap return. Raw mode
## leaves bytes in the console raw ring for syscall peek/consume. Writing uses
## the terminal sink so framebuffer ANSI rendering and raw COM1 mirroring stay
## unchanged. The terminal also owns its controlling session and foreground
## process group for job control.

import ./console
import ./consoleinput
import ./exceptions
import ./line
import ./signals
import ./scheduler

const
  TtyAccessRead* = 0'u8
  TtyAccessWrite* = 1'u8
  TtyAccessReadWrite* = 2'u8
  TtyAccessMask* = 3'u8
  TtyEchoRingSize* = 1024
  TtyReplyRingSize* = 256

type
  TtySignalProc* = proc(sig: uint64) {.nimcall.}

var
  lineDisc: LineDiscipline
  lineReady = false
  inputHookRegistered = false
  ttySignalHook: TtySignalProc = nil
  echoRing: array[TtyEchoRingSize, uint8]
  echoHead = 0'u32
  echoTail = 0'u32
  echoCount = 0'u32
  echoDrops = 0'u64
  replyRing: array[TtyReplyRingSize, uint8]
  replyHead = 0'u32
  replyTail = 0'u32
  replyCount = 0'u32
  replyDrops = 0'u64
  ttySessionIdValue {.volatile.}: TaskId = 0'u32
  ttyForegroundPgidValue {.volatile.}: TaskId = 0'u32

proc ensureLine() {.inline.} =
  if not lineReady:
    lineInit(lineDisc)
    lineReady = true

proc echoPushLocked(value: uint8) =
  if echoCount >= uint32(TtyEchoRingSize):
    echoDrops = echoDrops + 1'u64
    return
  echoRing[int(echoTail)] = value
  echoTail = (echoTail + 1'u32) mod uint32(TtyEchoRingSize)
  echoCount = echoCount + 1'u32

proc queueEchoLocked(res: LineFeedResult) =
  var i = 0'u32
  while i < res.echoLen:
    echoPushLocked(res.echo[int(i)])
    i = i + 1'u32
  var n = res.eraseBackspaces
  while n > 0'u32:
    echoPushLocked(8'u8)
    echoPushLocked(32'u8)
    echoPushLocked(8'u8)
    n = n - 1'u32

proc ttyInputByteHook(value: uint8): bool {.nimcall.} =
  ensureLine()
  if not lineIsCanonical(lineDisc):
    return false
  var res: LineFeedResult
  lineFeed(lineDisc, value, res)
  queueEchoLocked(res)
  if res.event != leNone:
    let sig = if res.event == leSigInt: SignalInt else: SignalTstp
    if not ttySignalHook.isNil:
      ttySignalHook(sig)
  true

proc ttyResponseHook(src: ptr uint8, length: uint64) {.nimcall.} =
  if src.isNil or length == 0'u64:
    return
  let bytes = cast[ptr UncheckedArray[uint8]](src)
  var guard = irqLock()
  var i = 0'u64
  while i < length:
    if replyCount >= uint32(TtyReplyRingSize):
      replyDrops = replyDrops + 1'u64
    else:
      replyRing[int(replyTail)] = bytes[int(i)]
      replyTail = (replyTail + 1'u32) mod uint32(TtyReplyRingSize)
      replyCount = replyCount + 1'u32
    i = i + 1'u64
  irqUnlock(guard)
  consoleInputWake()

proc ttyInit*() =
  var guard = irqLock()
  lineInit(lineDisc)
  lineReady = true
  echoHead = 0'u32
  echoTail = 0'u32
  echoCount = 0'u32
  echoDrops = 0'u64
  replyHead = 0'u32
  replyTail = 0'u32
  replyCount = 0'u32
  replyDrops = 0'u64
  ttySessionIdValue = 0'u32
  ttyForegroundPgidValue = 0'u32
  irqUnlock(guard)
  setConsoleInputByteHook(ttyInputByteHook)
  setConsoleResponseHook(ttyResponseHook)
  inputHookRegistered = true

proc ttySetSignalHook*(hook: TtySignalProc) =
  ttySignalHook = hook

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

proc ttyDrainPendingEcho*() =
  ## Drain queued echo bytes from the IRQ line-discipline hook. Called from
  ## the trap-return auxiliary hook so printing stays out of the IRQ top half.
  if not lineReady:
    return
  var chunk: array[64, uint8]
  while true:
    var n = 0'u64
    var guard = irqLock()
    while n < uint64(chunk.len) and echoCount > 0'u32:
      chunk[int(n)] = echoRing[int(echoHead)]
      echoHead = (echoHead + 1'u32) mod uint32(TtyEchoRingSize)
      echoCount = echoCount - 1'u32
      n = n + 1'u64
    irqUnlock(guard)
    if n == 0'u64:
      break
    discard ttyWriteBytes(addr chunk[0], n)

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

proc ttyEchoDrops*(): uint64 =
  ensureLine()
  var guard = irqLock()
  result = echoDrops
  irqUnlock(guard)

proc ttyAcquireControlling*(sid, pgid: TaskId): bool =
  var guard = irqLock()
  if ttySessionIdValue == 0'u32:
    ttySessionIdValue = sid
    ttyForegroundPgidValue = pgid
    irqUnlock(guard)
    return true
  irqUnlock(guard)
  false

proc ttySessionOwner*(): TaskId =
  var guard = irqLock()
  result = ttySessionIdValue
  irqUnlock(guard)

proc ttyForegroundPgrp*(): TaskId =
  var guard = irqLock()
  result = ttyForegroundPgidValue
  irqUnlock(guard)

proc ttyClearReadInterrupt*() =
  ## Drop a pending canonical interrupt event when a terminal signal was
  ## delivered to a foreground job rather than to the waiting shell itself.
  ensureLine()
  var guard = irqLock()
  lineClearInterrupt(lineDisc)
  irqUnlock(guard)

proc ttySetForegroundPgrp*(pgid: TaskId): bool =
  var guard = irqLock()
  if ttySessionIdValue == 0'u32:
    irqUnlock(guard)
    return false
  ttyForegroundPgidValue = pgid
  irqUnlock(guard)
  true

proc ttyResetSessionForTest*() =
  var guard = irqLock()
  ttySessionIdValue = 0'u32
  ttyForegroundPgidValue = 0'u32
  irqUnlock(guard)

proc ttyPeekInput*(dst: ptr uint8, maxLen: uint64, outGot: var uint64,
    outEvent: var uint64, outSignal: var uint64): bool =
  ## Peek ready terminal input without consuming it. Raw mode copies raw ring
  ## bytes. Canonical mode returns completed lines or EOF/interrupt events
  ## already produced by the IRQ input hook (with a raw-ring fallback when the
  ## hook is not registered, as in direct kernel tests).
  outGot = 0'u64
  outEvent = 0'u64
  outSignal = 0'u64
  ensureLine()
  var guard = irqLock()
  if replyCount > 0'u32 and not dst.isNil and maxLen > 0'u64:
    var n = maxLen
    if n > uint64(replyCount):
      n = uint64(replyCount)
    let d = cast[ptr UncheckedArray[uint8]](dst)
    var i = 0'u64
    while i < n:
      d[int(i)] = replyRing[int((replyHead + uint32(i)) mod
        uint32(TtyReplyRingSize))]
      i = i + 1'u64
    outGot = n
    outEvent = 2'u64
    irqUnlock(guard)
    return true
  irqUnlock(guard)
  if not ttyIsCanonical():
    return consoleInputPeek(dst, maxLen, outGot)
  guard = irqLock()
  if not inputHookRegistered:
    while true:
      var rawByte = 0'u8
      var n = 0'u64
      if not consoleInputPeek(addr rawByte, 1'u64, n) or n == 0'u64:
        break
      consoleInputConsume(1'u64)
      var res: LineFeedResult
      lineFeed(lineDisc, rawByte, res)
      queueEchoLocked(res)
      if res.event != leNone:
        let sig = if res.event == leSigInt: SignalInt else: SignalTstp
        if not ttySignalHook.isNil:
          ttySignalHook(sig)
  result = linePeek(lineDisc, dst, maxLen, outGot, outEvent)
  irqUnlock(guard)

proc ttyConsumeInput*(amount: uint64, event: uint64) =
  ensureLine()
  if event == 2'u64:
    var guard = irqLock()
    var consumed = amount
    if consumed > uint64(replyCount):
      consumed = uint64(replyCount)
    var i = 0'u64
    while i < consumed:
      replyHead = (replyHead + 1'u32) mod uint32(TtyReplyRingSize)
      replyCount = replyCount - 1'u32
      i = i + 1'u64
    irqUnlock(guard)
    return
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
