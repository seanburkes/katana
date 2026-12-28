## Pure fixed-capacity terminal line discipline.
##
## The interrupt top half in `consoleinput.nim` only fills the raw byte ring;
## this module turns that raw byte stream into canonical input lines with
## bounded kernel echo and line editing. It has no hardware or console
## dependencies so the rules can be unit-tested before the terminal is up.

const
  TtyIcanon* = 1'u64
  TtyEcho* = 2'u64
  TtyIsig* = 4'u64
  TtyFlagMask* = TtyIcanon or TtyEcho or TtyIsig
  TtyDefaultFlags* = TtyIcanon or TtyEcho or TtyIsig

  LineEditSize* = 256
  LineCookedSize* = 256
  LineEchoMax = 4

type
  LineEvent* = enum
    leNone,
    leSigInt,
    leSigTstp

  LineFeedResult* = object
    echoLen*: uint32
    echo*: array[LineEchoMax, uint8]
    eraseBackspaces*: uint32
    event*: LineEvent

  LineAudit* = object
    lines*: uint64
    bytesIn*: uint64
    bytesOut*: uint64
    erases*: uint64
    lineKills*: uint64
    interrupts*: uint64
    suspends*: uint64
    eofs*: uint64
    overflows*: uint64

  LineDiscipline* = object
    flags*: uint64
    edit: array[LineEditSize, uint8]
    editLen: uint32
    cooked: array[LineCookedSize, uint8]
    cookedHead: uint32
    cookedTail: uint32
    cookedCount: uint32
    eofPending: uint32
    interruptPending: uint32
    audit*: LineAudit

proc lineInit*(ld: var LineDiscipline,
    flags: uint64 = TtyDefaultFlags) =
  ld = LineDiscipline()
  ld.flags = flags and TtyFlagMask

proc lineSetFlags*(ld: var LineDiscipline, flags: uint64): bool =
  if (flags and not TtyFlagMask) != 0'u64:
    return false
  ld.flags = flags
  true

proc lineIsCanonical*(ld: LineDiscipline): bool {.inline.} =
  (ld.flags and TtyIcanon) != 0'u64

proc lineHasInput*(ld: LineDiscipline): bool {.inline.} =
  ld.cookedCount > 0'u32 or ld.eofPending > 0'u32 or
    ld.interruptPending > 0'u32

proc echoChar(res: var LineFeedResult, value: uint8) =
  if res.echoLen < uint32(LineEchoMax):
    res.echo[int(res.echoLen)] = value
    res.echoLen = res.echoLen + 1'u32

proc appendCooked(ld: var LineDiscipline, value: uint8): bool =
  if ld.cookedCount >= uint32(LineCookedSize):
    ld.audit.overflows = ld.audit.overflows + 1'u64
    return false
  ld.cooked[int(ld.cookedTail)] = value
  ld.cookedTail = (ld.cookedTail + 1'u32) mod uint32(LineCookedSize)
  ld.cookedCount = ld.cookedCount + 1'u32
  true

proc flushEditLine(ld: var LineDiscipline, appendNewline: bool) =
  var i = 0'u32
  while i < ld.editLen:
    discard appendCooked(ld, ld.edit[int(i)])
    i = i + 1'u32
  if appendNewline:
    discard appendCooked(ld, uint8(ord('\n')))
  ld.editLen = 0'u32
  ld.audit.lines = ld.audit.lines + 1'u64

proc lineFeed*(ld: var LineDiscipline, ch: uint8,
    res: var LineFeedResult) =
  ## Feed one raw input byte through the canonical line discipline. The caller
  ## writes `res.echo` to the terminal sink and `res.eraseBackspaces` copies of
  ## `\b \b` when kernel echo is enabled.
  res = LineFeedResult()
  if not lineIsCanonical(ld):
    return
  let echoOn = (ld.flags and TtyEcho) != 0'u64
  if ch == uint8(ord('\r')) or ch == uint8(ord('\n')):
    if echoOn:
      echoChar(res, uint8(ord('\n')))
    if ld.editLen + 1'u32 >= uint32(LineEditSize):
      ld.audit.overflows = ld.audit.overflows + 1'u64
    flushEditLine(ld, true)
    ld.audit.bytesIn = ld.audit.bytesIn + 1'u64
  elif ch == 8'u8 or ch == 127'u8:
    if ld.editLen > 0'u32:
      ld.editLen = ld.editLen - 1'u32
      ld.audit.erases = ld.audit.erases + 1'u64
      if echoOn:
        res.eraseBackspaces = 1'u32
  elif ch == 21'u8: # Ctrl-U: erase the entire current edit line
    if ld.editLen > 0'u32:
      ld.audit.lineKills = ld.audit.lineKills + 1'u64
      if echoOn:
        res.eraseBackspaces = ld.editLen
      ld.editLen = 0'u32
  elif ch == 3'u8: # Ctrl-C
    if (ld.flags and TtyIsig) != 0'u64:
      ld.editLen = 0'u32
      ld.audit.interrupts = ld.audit.interrupts + 1'u64
      ld.interruptPending = ld.interruptPending + 1'u32
      res.event = leSigInt
      if echoOn:
        echoChar(res, uint8(ord('^')))
        echoChar(res, uint8(ord('C')))
        echoChar(res, uint8(ord('\n')))
  elif ch == 26'u8: # Ctrl-Z
    if (ld.flags and TtyIsig) != 0'u64:
      ld.editLen = 0'u32
      ld.audit.suspends = ld.audit.suspends + 1'u64
      ld.interruptPending = ld.interruptPending + 1'u32
      res.event = leSigTstp
      if echoOn:
        echoChar(res, uint8(ord('^')))
        echoChar(res, uint8(ord('Z')))
        echoChar(res, uint8(ord('\n')))
  elif ch == 4'u8: # Ctrl-D: canonical end-of-file or partial-line flush
    if ld.editLen == 0'u32:
      ld.eofPending = ld.eofPending + 1'u32
      ld.audit.eofs = ld.audit.eofs + 1'u64
    else:
      flushEditLine(ld, false)
      ld.audit.eofs = ld.audit.eofs + 1'u64
  elif ch >= 32'u8 and ch < 127'u8:
    if ld.editLen + 2'u32 <= uint32(LineEditSize):
      ld.edit[int(ld.editLen)] = ch
      ld.editLen = ld.editLen + 1'u32
      ld.audit.bytesIn = ld.audit.bytesIn + 1'u64
      if echoOn:
        echoChar(res, ch)
    else:
      ld.audit.overflows = ld.audit.overflows + 1'u64
  else:
    # Other control bytes are ignored in canonical mode for this milestone.
    discard

proc linePeek*(ld: var LineDiscipline, dst: ptr uint8, maxLen: uint64,
    outN: var uint64, outEvent: var uint64): bool =
  ## Copy up to one canonical line (stopping after `\n`) without consuming it.
  ## `outEvent` is 1 for a zero-length EOF/interrupt event when no cooked bytes
  ## are available.
  outN = 0'u64
  outEvent = 0'u64
  if maxLen > 0'u64 and ld.cookedCount > 0'u32 and not dst.isNil:
    var n = maxLen
    if n > uint64(ld.cookedCount):
      n = uint64(ld.cookedCount)
    let d = cast[ptr UncheckedArray[uint8]](dst)
    var i = 0'u64
    while i < n:
      let b = ld.cooked[int((ld.cookedHead + uint32(i)) mod
        uint32(LineCookedSize))]
      d[int(i)] = b
      i = i + 1'u64
      if b == uint8(ord('\n')):
        break
    outN = i
    return true
  if ld.interruptPending > 0'u32 or ld.eofPending > 0'u32:
    outEvent = 1'u64
    return true
  false

proc lineConsume*(ld: var LineDiscipline, amount: uint64) =
  var consumed = amount
  if consumed > uint64(ld.cookedCount):
    consumed = uint64(ld.cookedCount)
  var i = 0'u64
  while i < consumed:
    ld.cookedHead = (ld.cookedHead + 1'u32) mod uint32(LineCookedSize)
    ld.cookedCount = ld.cookedCount - 1'u32
    i = i + 1'u64
  ld.audit.bytesOut = ld.audit.bytesOut + consumed

proc lineClearInterrupt*(ld: var LineDiscipline) =
  ld.interruptPending = 0'u32

proc lineConsumeEvent*(ld: var LineDiscipline) =
  if ld.interruptPending > 0'u32:
    ld.interruptPending = ld.interruptPending - 1'u32
  elif ld.eofPending > 0'u32:
    ld.eofPending = ld.eofPending - 1'u32
