## Pure fixed-capacity terminal line discipline.
##
## The interrupt top half in `consoleinput.nim` only fills the raw byte ring;
## this module turns that raw byte stream into canonical input lines with
## bounded kernel echo and line editing. UTF-8 input is decoded incrementally
## into scalars, and editing/erasing tracks display cell width. It has no
## hardware or console dependencies so the rules can be unit-tested before the
## terminal is up.

import ./utf8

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
    utf8Invalid*: uint64

  EditScalar = object
    start: uint16
    length: uint8
    width: uint8

  LineDiscipline* = object
    flags*: uint64
    decoder: Utf8Decoder
    edit: array[LineEditSize, uint8]
    editLen: uint32
    editCount: uint32
    editCells: uint32
    editScalars: array[LineEditSize, EditScalar]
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
  utf8Reset(ld.decoder)

proc lineIsCanonical*(ld: LineDiscipline): bool {.inline.} =
  (ld.flags and TtyIcanon) != 0'u64

proc lineSetFlags*(ld: var LineDiscipline, flags: uint64): bool =
  if (flags and not TtyFlagMask) != 0'u64:
    return false
  let wasCanonical = lineIsCanonical(ld)
  ld.flags = flags
  if wasCanonical and not lineIsCanonical(ld):
    utf8Reset(ld.decoder)
  true

proc lineHasInput*(ld: LineDiscipline): bool {.inline.} =
  ld.cookedCount > 0'u32 or ld.eofPending > 0'u32 or
    ld.interruptPending > 0'u32

proc echoByte(res: var LineFeedResult, value: uint8) =
  if res.echoLen < uint32(LineEchoMax):
    res.echo[int(res.echoLen)] = value
    res.echoLen = res.echoLen + 1'u32

proc echoChar(res: var LineFeedResult, value: uint8) {.inline.} =
  echoByte(res, value)

proc appendCooked(ld: var LineDiscipline, value: uint8): bool =
  if ld.cookedCount >= uint32(LineCookedSize):
    ld.audit.overflows = ld.audit.overflows + 1'u64
    return false
  ld.cooked[int(ld.cookedTail)] = value
  ld.cookedTail = (ld.cookedTail + 1'u32) mod uint32(LineCookedSize)
  ld.cookedCount = ld.cookedCount + 1'u32
  true

proc resetEdit(ld: var LineDiscipline) =
  ld.editLen = 0'u32
  ld.editCount = 0'u32
  ld.editCells = 0'u32

proc flushEditLine(ld: var LineDiscipline, appendNewline: bool) =
  var i = 0'u32
  while i < ld.editLen:
    discard appendCooked(ld, ld.edit[int(i)])
    i = i + 1'u32
  if appendNewline:
    discard appendCooked(ld, uint8(ord('\n')))
  resetEdit(ld)
  ld.audit.lines = ld.audit.lines + 1'u64

proc appendScalar(ld: var LineDiscipline, width: uint8,
    encoded: array[4, uint8], encodedLen: uint8, res: var LineFeedResult,
    echoOn: bool) =
  if encodedLen == 0'u8:
    ld.audit.utf8Invalid = ld.audit.utf8Invalid + 1'u64
    return
  if ld.editLen + uint32(encodedLen) + 1'u32 > uint32(LineEditSize) or
      ld.editCount >= uint32(LineEditSize):
    ld.audit.overflows = ld.audit.overflows + 1'u64
    return
  let start = ld.editLen
  var i = 0'u8
  while i < encodedLen:
    ld.edit[int(start + uint32(i))] = encoded[int(i)]
    inc i
  ld.editScalars[int(ld.editCount)] = EditScalar(
    start: uint16(start),
    length: encodedLen,
    width: width)
  ld.editLen = ld.editLen + uint32(encodedLen)
  ld.editCount = ld.editCount + 1'u32
  ld.editCells = ld.editCells + uint32(width)
  ld.audit.bytesIn = ld.audit.bytesIn + uint64(encodedLen)
  if echoOn:
    i = 0'u8
    while i < encodedLen:
      echoByte(res, encoded[int(i)])
      inc i

proc popScalar(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  if ld.editCount == 0'u32:
    return
  dec ld.editCount
  let rec = ld.editScalars[int(ld.editCount)]
  ld.editLen = ld.editLen - uint32(rec.length)
  ld.editCells = ld.editCells - uint32(rec.width)
  ld.audit.erases = ld.audit.erases + 1'u64
  if echoOn:
    res.eraseBackspaces = uint32(rec.width)

proc appendAsciiPrintable(ld: var LineDiscipline, ch: uint8,
    res: var LineFeedResult, echoOn: bool) =
  var bytes: array[4, uint8]
  bytes[0] = ch
  appendScalar(ld, 1'u8, bytes, 1'u8, res, echoOn)

proc processAsciiByte(ld: var LineDiscipline, ch: uint8, res: var LineFeedResult,
    echoOn: bool) =
  if ch == uint8(ord('\r')) or ch == uint8(ord('\n')):
    if echoOn:
      echoChar(res, uint8(ord('\n')))
    if ld.editLen + 1'u32 >= uint32(LineEditSize):
      ld.audit.overflows = ld.audit.overflows + 1'u64
    flushEditLine(ld, true)
    ld.audit.bytesIn = ld.audit.bytesIn + 1'u64
  elif ch == 8'u8 or ch == 127'u8:
    popScalar(ld, res, echoOn)
  elif ch == 21'u8: # Ctrl-U: erase the entire current edit line
    if ld.editLen > 0'u32:
      ld.audit.lineKills = ld.audit.lineKills + 1'u64
      if echoOn:
        res.eraseBackspaces = ld.editCells
      resetEdit(ld)
  elif ch == 3'u8: # Ctrl-C
    if (ld.flags and TtyIsig) != 0'u64:
      resetEdit(ld)
      utf8Reset(ld.decoder)
      ld.audit.interrupts = ld.audit.interrupts + 1'u64
      ld.interruptPending = ld.interruptPending + 1'u32
      res.event = leSigInt
      if echoOn:
        echoChar(res, uint8(ord('^')))
        echoChar(res, uint8(ord('C')))
        echoChar(res, uint8(ord('\n')))
  elif ch == 26'u8: # Ctrl-Z
    if (ld.flags and TtyIsig) != 0'u64:
      resetEdit(ld)
      utf8Reset(ld.decoder)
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
    appendAsciiPrintable(ld, ch, res, echoOn)
  else:
    # Other C0/DEL control bytes are ignored in canonical mode.
    discard

proc processScalar(ld: var LineDiscipline, cp: uint32,
    res: var LineFeedResult, echoOn: bool) =
  if cp <= 0x9F'u32:
    # C1 controls are valid UTF-8 but not printable line input.
    return
  let width = utf8CellWidth(cp)
  var encoded: array[4, uint8]
  let encodedLen = utf8Encode(cp, encoded)
  if encodedLen == 0'u8:
    ld.audit.utf8Invalid = ld.audit.utf8Invalid + 1'u64
    return
  appendScalar(ld, width, encoded, encodedLen, res, echoOn)

proc lineFeed*(ld: var LineDiscipline, ch: uint8,
    res: var LineFeedResult) =
  ## Feed one raw input byte through the canonical line discipline. UTF-8
  ## scalars are echoed as their original bytes; Backspace removes one scalar
  ## and requests as many cell erases as its display width. The caller writes
  ## `res.echo` to the terminal sink and `res.eraseBackspaces` copies of
  ## `\b \b` when kernel echo is enabled.
  res = LineFeedResult()
  if not lineIsCanonical(ld):
    return
  let echoOn = (ld.flags and TtyEcho) != 0'u64
  var b = ch
  while true:
    if ld.decoder.remaining > 0'u8:
      let step = utf8Feed(ld.decoder, b)
      case step.status
      of usNeedMore:
        return
      of usScalar:
        processScalar(ld, step.codepoint, res, echoOn)
        return
      of usInvalid:
        ld.audit.utf8Invalid = ld.audit.utf8Invalid + 1'u64
        if not step.reprocess:
          return
        # The byte was not a continuation; replay it from ground state.
    else:
      if b < 0x80'u8:
        processAsciiByte(ld, b, res, echoOn)
        return
      let step = utf8Feed(ld.decoder, b)
      case step.status
      of usNeedMore:
        return
      of usScalar:
        processScalar(ld, step.codepoint, res, echoOn)
        return
      of usInvalid:
        ld.audit.utf8Invalid = ld.audit.utf8Invalid + 1'u64
        if not step.reprocess:
          return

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
