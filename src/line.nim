## Pure fixed-capacity terminal line discipline.
##
## The interrupt top half in `consoleinput.nim` only fills the raw byte ring;
## this module turns that raw byte stream into canonical input lines with
## bounded kernel echo and line editing. UTF-8 input is decoded incrementally
## into scalars, and editing/erasing tracks display cell width and a scalar
## cursor. It has no hardware or console dependencies so the rules can be
## unit-tested before the terminal is up.

import ./utf8

const
  TtyIcanon* = 1'u64
  TtyEcho* = 2'u64
  TtyIsig* = 4'u64
  TtyFlagMask* = TtyIcanon or TtyEcho or TtyIsig
  TtyDefaultFlags* = TtyIcanon or TtyEcho or TtyIsig

  LineEditSize* = 256
  LineCookedSize* = 256
  LineEchoMax* = 1024
  LineHistoryEntries* = 8
  LineHistorySize* = LineEditSize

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
    cursorMoves*: uint64
    historyRecalls*: uint64
    escapesIgnored*: uint64
    wordErases*: uint64
    tailKills*: uint64
    yanks*: uint64

  EditScalar = object
    start: uint16
    length: uint8
    width: uint8
    codepoint: uint32

  EscState = enum
    esGround,
    esEsc,
    esCsi

  LineDiscipline* = object
    flags*: uint64
    decoder: Utf8Decoder
    edit: array[LineEditSize, uint8]
    editLen: uint32
    editCount: uint32
    editCells: uint32
    editCursor: uint32
    editScalars: array[LineEditSize, EditScalar]
    escState: EscState
    escParam: uint32
    escHasParam: bool
    escParamOverflow: bool
    history: array[LineHistoryEntries, array[LineHistorySize, uint8]]
    historyLen: array[LineHistoryEntries, uint16]
    historyCount: uint32
    historyNext: uint32
    historyPos: uint32
    historyDraft: array[LineHistorySize, uint8]
    historyDraftLen: uint32
    historyDraftCursor: uint32
    killBuf: array[LineHistorySize, uint8]
    killBufLen: uint32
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

proc resetEscape(ld: var LineDiscipline) =
  ld.escState = esGround
  ld.escParam = 0'u32
  ld.escHasParam = false
  ld.escParamOverflow = false

proc lineSetFlags*(ld: var LineDiscipline, flags: uint64): bool =
  if (flags and not TtyFlagMask) != 0'u64:
    return false
  let wasCanonical = lineIsCanonical(ld)
  ld.flags = flags
  if wasCanonical and not lineIsCanonical(ld):
    utf8Reset(ld.decoder)
    resetEscape(ld)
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

proc echoRepeat(res: var LineFeedResult, value: uint8, count: uint32) =
  var n = count
  while n > 0'u32:
    echoByte(res, value)
    n = n - 1'u32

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
  ld.editCursor = 0'u32

proc cursorCells(ld: LineDiscipline): uint32 =
  var i = 0'u32
  result = 0'u32
  while i < ld.editCursor:
    result = result + uint32(ld.editScalars[int(i)].width)
    i = i + 1'u32

proc redrawLine(ld: LineDiscipline, res: var LineFeedResult,
    oldCursorCells, oldCells: uint32, echoOn: bool) =
  ## Full-row redraw using only backspaces, the new UTF-8 line, spaces to
  ## blank any old suffix, and backspaces to the new cursor column.
  if not echoOn:
    return
  echoRepeat(res, 8'u8, oldCursorCells)
  var i = 0'u32
  while i < ld.editLen:
    echoByte(res, ld.edit[int(i)])
    i = i + 1'u32
  let newCursorCells = cursorCells(ld)
  let maxCells = if oldCells > ld.editCells: oldCells else: ld.editCells
  if maxCells > ld.editCells:
    echoRepeat(res, 32'u8, maxCells - ld.editCells)
  if maxCells > newCursorCells:
    echoRepeat(res, 8'u8, maxCells - newCursorCells)

proc insertScalarAt(ld: var LineDiscipline, width: uint8,
    encoded: array[4, uint8], encodedLen: uint8,
    codepoint: uint32): bool =
  if encodedLen == 0'u8 or ld.editCursor > ld.editCount:
    return false
  if ld.editLen + uint32(encodedLen) + 1'u32 > uint32(LineEditSize) or
      ld.editCount >= uint32(LineEditSize):
    return false
  let bytePos =
    if ld.editCursor < ld.editCount:
      uint32(ld.editScalars[int(ld.editCursor)].start)
    else:
      ld.editLen
  var i = int(ld.editLen)
  while i > int(bytePos):
    ld.edit[i - 1 + int(encodedLen)] = ld.edit[i - 1]
    dec i
  var s = int(ld.editCount)
  while s > int(ld.editCursor):
    ld.editScalars[s] = ld.editScalars[s - 1]
    ld.editScalars[s].start = uint16(
      uint32(ld.editScalars[s].start) + uint32(encodedLen))
    dec s
  var j = 0'u8
  while j < encodedLen:
    ld.edit[int(bytePos + uint32(j))] = encoded[int(j)]
    inc j
  ld.editScalars[int(ld.editCursor)] = EditScalar(
    start: uint16(bytePos),
    length: encodedLen,
    width: width,
    codepoint: codepoint)
  ld.editLen = ld.editLen + uint32(encodedLen)
  ld.editCount = ld.editCount + 1'u32
  ld.editCells = ld.editCells + uint32(width)
  ld.editCursor = ld.editCursor + 1'u32
  true

proc removeScalarAt(ld: var LineDiscipline, index: uint32,
    removed: var EditScalar): bool =
  if index >= ld.editCount:
    return false
  removed = ld.editScalars[int(index)]
  let start = uint32(removed.start)
  let length = uint32(removed.length)
  var i = start
  while i + length < ld.editLen:
    ld.edit[int(i)] = ld.edit[int(i + length)]
    inc i
  var s = index + 1'u32
  while s < ld.editCount:
    ld.editScalars[int(s - 1'u32)] = ld.editScalars[int(s)]
    ld.editScalars[int(s - 1'u32)].start = uint16(
      uint32(ld.editScalars[int(s - 1'u32)].start) - length)
    inc s
  ld.editLen = ld.editLen - length
  ld.editCount = ld.editCount - 1'u32
  ld.editCells = ld.editCells - uint32(removed.width)
  if index < ld.editCursor:
    ld.editCursor = ld.editCursor - 1'u32
  true

proc leaveHistory(ld: var LineDiscipline) =
  if ld.historyPos != 0'u32:
    ld.historyPos = 0'u32

proc isSpaceScalar(cp: uint32): bool {.inline.} =
  cp == 0x20'u32 or (cp >= 0x09'u32 and cp <= 0x0D'u32) or
    cp == 0x00A0'u32 or cp == 0x3000'u32

proc captureKillRange(ld: var LineDiscipline, startIdx, endIdx: uint32) =
  ld.killBufLen = 0'u32
  var idx = startIdx
  while idx < endIdx:
    let rec = ld.editScalars[int(idx)]
    let start = int(rec.start)
    let length = int(rec.length)
    var j = 0
    while j < length:
      if ld.killBufLen < uint32(LineHistorySize):
        ld.killBuf[int(ld.killBufLen)] = ld.edit[start + j]
        ld.killBufLen = ld.killBufLen + 1'u32
      inc j
    inc idx

proc removeRange(ld: var LineDiscipline, startIdx, endIdx: uint32): uint32 =
  var remaining = endIdx - startIdx
  result = 0'u32
  while remaining > 0'u32:
    var removed: EditScalar
    if not removeScalarAt(ld, startIdx, removed):
      break
    result = result + uint32(removed.width)
    remaining = remaining - 1'u32

proc applyKill(ld: var LineDiscipline, startIdx, endIdx: uint32,
    res: var LineFeedResult, echoOn, compactAtEnd: bool): bool =
  if startIdx >= endIdx or endIdx > ld.editCount or
      ld.editCursor > ld.editCount:
    return false
  let oldCursorCells = cursorCells(ld)
  let oldCells = ld.editCells
  let atEnd = ld.editCursor == ld.editCount and endIdx == ld.editCount
  leaveHistory(ld)
  captureKillRange(ld, startIdx, endIdx)
  let killedCells = removeRange(ld, startIdx, endIdx)
  if echoOn:
    if compactAtEnd and atEnd:
      res.eraseBackspaces = killedCells
    else:
      redrawLine(ld, res, oldCursorCells, oldCells, true)
  true

proc eraseWordBeforeCursor(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  if ld.editCursor == 0'u32:
    return
  var start = ld.editCursor
  while start > 0'u32 and
      isSpaceScalar(ld.editScalars[int(start - 1'u32)].codepoint):
    start = start - 1'u32
  while start > 0'u32 and
      not isSpaceScalar(ld.editScalars[int(start - 1'u32)].codepoint):
    start = start - 1'u32
  if start == ld.editCursor:
    return
  if applyKill(ld, start, ld.editCursor, res, echoOn, true):
    ld.audit.wordErases = ld.audit.wordErases + 1'u64

proc killToStart(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  if ld.editCursor == 0'u32 or ld.editLen == 0'u32:
    return
  if applyKill(ld, 0'u32, ld.editCursor, res, echoOn, true):
    ld.audit.lineKills = ld.audit.lineKills + 1'u64

proc killToEnd(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  if ld.editCursor >= ld.editCount:
    return
  if applyKill(ld, ld.editCursor, ld.editCount, res, echoOn, false):
    ld.audit.tailKills = ld.audit.tailKills + 1'u64

proc insertTextAtCursor(ld: var LineDiscipline, src: openArray[uint8],
    length: int, res: var LineFeedResult, echoOn: bool): bool =
  if length <= 0:
    return false
  var dec: Utf8Decoder
  utf8Reset(dec)
  var scalarCount = 0'u32
  var i = 0
  while i < length:
    let step = utf8Feed(dec, src[i])
    inc i
    if step.status == usScalar and
        not (step.codepoint >= 0x80'u32 and step.codepoint <= 0x9F'u32):
      scalarCount = scalarCount + 1'u32
  if scalarCount == 0'u32:
    return false
  if ld.editLen + uint32(length) + 1'u32 > uint32(LineEditSize) or
      ld.editCount + scalarCount > uint32(LineEditSize):
    ld.audit.overflows = ld.audit.overflows + 1'u64
    return false
  let oldCursorCells = cursorCells(ld)
  let oldCells = ld.editCells
  leaveHistory(ld)
  utf8Reset(dec)
  i = 0
  while i < length:
    let step = utf8Feed(dec, src[i])
    inc i
    if step.status == usScalar and
        not (step.codepoint >= 0x80'u32 and step.codepoint <= 0x9F'u32):
      var encoded: array[4, uint8]
      let encodedLen = utf8Encode(step.codepoint, encoded)
      if encodedLen > 0'u8:
        discard insertScalarAt(ld, utf8CellWidth(step.codepoint), encoded,
          encodedLen, step.codepoint)
  redrawLine(ld, res, oldCursorCells, oldCells, echoOn)
  true

proc yank(ld: var LineDiscipline, res: var LineFeedResult, echoOn: bool) =
  if ld.killBufLen == 0'u32:
    return
  let n = int(ld.killBufLen)
  var copy: array[LineHistorySize, uint8]
  var i = 0
  while i < n:
    copy[i] = ld.killBuf[i]
    inc i
  if insertTextAtCursor(ld, copy, n, res, echoOn):
    ld.audit.yanks = ld.audit.yanks + 1'u64

proc appendScalar(ld: var LineDiscipline, width: uint8,
    encoded: array[4, uint8], encodedLen: uint8, codepoint: uint32,
    res: var LineFeedResult, echoOn: bool) =
  if encodedLen == 0'u8:
    ld.audit.utf8Invalid = ld.audit.utf8Invalid + 1'u64
    return
  let oldCursorCells = cursorCells(ld)
  let oldCells = ld.editCells
  let atEnd = ld.editCursor == ld.editCount
  leaveHistory(ld)
  if not insertScalarAt(ld, width, encoded, encodedLen, codepoint):
    ld.audit.overflows = ld.audit.overflows + 1'u64
    return
  ld.audit.bytesIn = ld.audit.bytesIn + uint64(encodedLen)
  if echoOn:
    if atEnd:
      var i = 0'u8
      while i < encodedLen:
        echoByte(res, encoded[int(i)])
        inc i
    else:
      redrawLine(ld, res, oldCursorCells, oldCells, true)

proc popScalarBeforeCursor(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  if ld.editCursor == 0'u32:
    return
  let oldCursorCells = cursorCells(ld)
  let oldCells = ld.editCells
  let atEnd = ld.editCursor == ld.editCount
  leaveHistory(ld)
  var removed: EditScalar
  if not removeScalarAt(ld, ld.editCursor - 1'u32, removed):
    return
  ld.audit.erases = ld.audit.erases + 1'u64
  if echoOn:
    if atEnd:
      res.eraseBackspaces = uint32(removed.width)
    else:
      redrawLine(ld, res, oldCursorCells, oldCells, true)

proc deleteAtCursor(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  if ld.editCursor >= ld.editCount:
    return
  let oldCursorCells = cursorCells(ld)
  let oldCells = ld.editCells
  leaveHistory(ld)
  var removed: EditScalar
  if not removeScalarAt(ld, ld.editCursor, removed):
    return
  ld.audit.erases = ld.audit.erases + 1'u64
  redrawLine(ld, res, oldCursorCells, oldCells, echoOn)

proc moveCursorTo(ld: var LineDiscipline, newCursor: uint32,
    res: var LineFeedResult, echoOn: bool) =
  if newCursor > ld.editCount or newCursor == ld.editCursor:
    return
  let oldCursorCells = cursorCells(ld)
  let oldCells = ld.editCells
  ld.editCursor = newCursor
  ld.audit.cursorMoves = ld.audit.cursorMoves + 1'u64
  redrawLine(ld, res, oldCursorCells, oldCells, echoOn)

proc cursorLeft(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  if ld.editCursor > 0'u32:
    moveCursorTo(ld, ld.editCursor - 1'u32, res, echoOn)

proc cursorRight(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  if ld.editCursor < ld.editCount:
    moveCursorTo(ld, ld.editCursor + 1'u32, res, echoOn)

proc cursorHome(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  moveCursorTo(ld, 0'u32, res, echoOn)

proc cursorEnd(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  moveCursorTo(ld, ld.editCount, res, echoOn)

proc loadEditBytes(ld: var LineDiscipline, src: openArray[uint8], length: int,
    cursor: uint32) =
  resetEdit(ld)
  var dec: Utf8Decoder
  utf8Reset(dec)
  var i = 0
  while i < length:
    let step = utf8Feed(dec, src[i])
    inc i
    if step.status == usScalar:
      let cp = step.codepoint
      if cp >= 0x80'u32 and cp <= 0x9F'u32:
        continue
      var encoded: array[4, uint8]
      let encodedLen = utf8Encode(cp, encoded)
      if encodedLen > 0'u8:
        discard insertScalarAt(ld, utf8CellWidth(cp), encoded, encodedLen, cp)
  if cursor <= ld.editCount:
    ld.editCursor = cursor
  else:
    ld.editCursor = ld.editCount

proc pushHistory(ld: var LineDiscipline) =
  if ld.editLen == 0'u32:
    ld.historyPos = 0'u32
    return
  let idx = int(ld.historyNext)
  let n = int(ld.editLen)
  ld.historyLen[idx] = uint16(n)
  var i = 0
  while i < n:
    ld.history[idx][i] = ld.edit[int(i)]
    inc i
  ld.historyNext = (ld.historyNext + 1'u32) mod uint32(LineHistoryEntries)
  if ld.historyCount < uint32(LineHistoryEntries):
    ld.historyCount = ld.historyCount + 1'u32
  ld.historyPos = 0'u32

proc loadHistoryEntry(ld: var LineDiscipline, pos: uint32): bool =
  if pos == 0'u32 or pos > ld.historyCount:
    return false
  let idx = int((ld.historyNext + uint32(LineHistoryEntries) - pos) mod
    uint32(LineHistoryEntries))
  let n = int(ld.historyLen[idx])
  loadEditBytes(ld, ld.history[idx], n, uint32(n))
  true

proc historyPrevious(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  if ld.historyCount == 0'u32:
    return
  let oldCursorCells = cursorCells(ld)
  let oldCells = ld.editCells
  if ld.historyPos == 0'u32:
    ld.historyDraftLen = ld.editLen
    var i = 0'u32
    while i < ld.editLen:
      ld.historyDraft[int(i)] = ld.edit[int(i)]
      i = i + 1'u32
    ld.historyDraftCursor = ld.editCursor
    if not loadHistoryEntry(ld, 1'u32):
      return
    ld.historyPos = 1'u32
  elif ld.historyPos < ld.historyCount:
    let nextPos = ld.historyPos + 1'u32
    if not loadHistoryEntry(ld, nextPos):
      return
    ld.historyPos = nextPos
  else:
    return
  ld.audit.historyRecalls = ld.audit.historyRecalls + 1'u64
  redrawLine(ld, res, oldCursorCells, oldCells, echoOn)

proc historyNext(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  if ld.historyPos == 0'u32:
    return
  let oldCursorCells = cursorCells(ld)
  let oldCells = ld.editCells
  if ld.historyPos > 1'u32:
    let nextPos = ld.historyPos - 1'u32
    if not loadHistoryEntry(ld, nextPos):
      return
    ld.historyPos = nextPos
  else:
    let n = int(ld.historyDraftLen)
    var draft: array[LineHistorySize, uint8]
    var i = 0
    while i < n:
      draft[i] = ld.historyDraft[i]
      inc i
    loadEditBytes(ld, draft, n, ld.historyDraftCursor)
    ld.historyPos = 0'u32
  ld.audit.historyRecalls = ld.audit.historyRecalls + 1'u64
  redrawLine(ld, res, oldCursorCells, oldCells, echoOn)

proc flushEditLine(ld: var LineDiscipline, appendNewline: bool) =
  var i = 0'u32
  while i < ld.editLen:
    discard appendCooked(ld, ld.edit[int(i)])
    i = i + 1'u32
  pushHistory(ld)
  if appendNewline:
    discard appendCooked(ld, uint8(ord('\n')))
  resetEdit(ld)
  ld.historyPos = 0'u32
  ld.audit.lines = ld.audit.lines + 1'u64

proc appendAsciiPrintable(ld: var LineDiscipline, ch: uint8,
    res: var LineFeedResult, echoOn: bool) =
  var bytes: array[4, uint8]
  bytes[0] = ch
  appendScalar(ld, 1'u8, bytes, 1'u8, uint32(ch), res, echoOn)

proc processAsciiByte(ld: var LineDiscipline, ch: uint8, res: var LineFeedResult,
    echoOn: bool) =
  if ch == 27'u8: # ESC starts a bounded input escape sequence
    ld.escState = esEsc
    ld.escParam = 0'u32
    ld.escHasParam = false
    ld.escParamOverflow = false
    return
  if ch == uint8(ord('\r')) or ch == uint8(ord('\n')):
    if echoOn:
      echoChar(res, uint8(ord('\n')))
    if ld.editLen + 1'u32 >= uint32(LineEditSize):
      ld.audit.overflows = ld.audit.overflows + 1'u64
    resetEscape(ld)
    flushEditLine(ld, true)
    ld.audit.bytesIn = ld.audit.bytesIn + 1'u64
  elif ch == 8'u8 or ch == 127'u8:
    popScalarBeforeCursor(ld, res, echoOn)
  elif ch == 1'u8: # Ctrl-A: start of line
    cursorHome(ld, res, echoOn)
  elif ch == 2'u8: # Ctrl-B: one scalar left
    cursorLeft(ld, res, echoOn)
  elif ch == 5'u8: # Ctrl-E: end of line
    cursorEnd(ld, res, echoOn)
  elif ch == 6'u8: # Ctrl-F: one scalar right
    cursorRight(ld, res, echoOn)
  elif ch == 11'u8: # Ctrl-K: kill from cursor to end
    killToEnd(ld, res, echoOn)
  elif ch == 21'u8: # Ctrl-U: kill from start of line to cursor
    killToStart(ld, res, echoOn)
  elif ch == 23'u8: # Ctrl-W: erase the word before the cursor
    eraseWordBeforeCursor(ld, res, echoOn)
  elif ch == 25'u8: # Ctrl-Y: yank the most recently killed text
    yank(ld, res, echoOn)
  elif ch == 3'u8: # Ctrl-C
    if (ld.flags and TtyIsig) != 0'u64:
      resetEdit(ld)
      ld.historyPos = 0'u32
      utf8Reset(ld.decoder)
      resetEscape(ld)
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
      ld.historyPos = 0'u32
      utf8Reset(ld.decoder)
      resetEscape(ld)
      ld.audit.suspends = ld.audit.suspends + 1'u64
      ld.interruptPending = ld.interruptPending + 1'u32
      res.event = leSigTstp
      if echoOn:
        echoChar(res, uint8(ord('^')))
        echoChar(res, uint8(ord('Z')))
        echoChar(res, uint8(ord('\n')))
  elif ch == 4'u8: # Ctrl-D: canonical end-of-file or partial-line flush
    if ld.editLen == 0'u32:
      ld.historyPos = 0'u32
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
  appendScalar(ld, width, encoded, encodedLen, cp, res, echoOn)

proc handleEscapeByte(ld: var LineDiscipline, b: uint8,
    res: var LineFeedResult, echoOn: bool): bool =
  case ld.escState
  of esGround:
    return false
  of esEsc:
    if b == uint8(ord('[')):
      ld.escState = esCsi
      ld.escParam = 0'u32
      ld.escHasParam = false
      ld.escParamOverflow = false
      return true
    if b == 0x1B'u8:
      ld.audit.escapesIgnored = ld.audit.escapesIgnored + 1'u64
      return true
    ld.audit.escapesIgnored = ld.audit.escapesIgnored + 1'u64
    resetEscape(ld)
    return false
  of esCsi:
    if b >= 0x40'u8 and b <= 0x7E'u8:
      let final = b
      let hasParam = ld.escHasParam
      let param = ld.escParam
      let overflow = ld.escParamOverflow
      resetEscape(ld)
      var recognized = true
      case final
      of uint8(ord('A')):
        historyPrevious(ld, res, echoOn)
      of uint8(ord('B')):
        historyNext(ld, res, echoOn)
      of uint8(ord('C')):
        cursorRight(ld, res, echoOn)
      of uint8(ord('D')):
        cursorLeft(ld, res, echoOn)
      of uint8(ord('H')):
        cursorHome(ld, res, echoOn)
      of uint8(ord('F')):
        cursorEnd(ld, res, echoOn)
      of uint8(ord('~')):
        if hasParam and not overflow:
          case param
          of 1'u32, 7'u32:
            cursorHome(ld, res, echoOn)
          of 4'u32, 8'u32:
            cursorEnd(ld, res, echoOn)
          of 3'u32:
            deleteAtCursor(ld, res, echoOn)
          else:
            recognized = false
        else:
          recognized = false
      else:
        recognized = false
      if not recognized:
        ld.audit.escapesIgnored = ld.audit.escapesIgnored + 1'u64
      return true
    if b == 0x1B'u8:
      ld.audit.escapesIgnored = ld.audit.escapesIgnored + 1'u64
      resetEscape(ld)
      ld.escState = esEsc
      return true
    if b < 0x20'u8 or b >= 0x7F'u8:
      ld.audit.escapesIgnored = ld.audit.escapesIgnored + 1'u64
      resetEscape(ld)
      return false
    # Parameter/intermediate bytes (0x20..0x3F): accumulate digits only.
    if b >= uint8(ord('0')) and b <= uint8(ord('9')):
      let digit = uint32(b - uint8(ord('0')))
      ld.escHasParam = true
      if not ld.escParamOverflow:
        if ld.escParam > 999'u32:
          ld.escParamOverflow = true
        else:
          ld.escParam = ld.escParam * 10'u32 + digit
          if ld.escParam > 9999'u32:
            ld.escParamOverflow = true
    else:
      ld.escParamOverflow = true
    return true

proc lineFeed*(ld: var LineDiscipline, ch: uint8,
    res: var LineFeedResult) =
  ## Feed one raw input byte through the canonical line discipline. UTF-8
  ## scalars are echoed as their original bytes; cursor keys edit the current
  ## line with bounded redraw output; Up/Down browse command history.
  res = LineFeedResult()
  if not lineIsCanonical(ld):
    return
  let echoOn = (ld.flags and TtyEcho) != 0'u64
  var b = ch
  while true:
    if ld.escState != esGround:
      if handleEscapeByte(ld, b, res, echoOn):
        return
      # The parser canceled on a control/non-ASCII byte: replay it normally.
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
