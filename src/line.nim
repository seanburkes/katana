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
  LineKillRingEntries* = 8
  SearchPrefixCells = 20'u32
  SearchFailedPrefixCells = 27'u32
  SearchForwardPrefixCells = 12'u32
  SearchForwardFailedPrefixCells = 19'u32
  SearchSuffixCells = 3'u32
  PasteEndMarker: array[6, uint8] = [
    0x1B'u8, uint8(ord('[')), uint8(ord('2')), uint8(ord('0')),
    uint8(ord('1')), uint8(ord('~'))]

type
  LineEvent* = enum
    leNone,
    leSigInt,
    leSigTstp

  KillDirection = enum
    kdNone,
    kdBackward,
    kdForward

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
    wordMoves*: uint64
    wordKills*: uint64
    killCoalesces*: uint64
    yankPops*: uint64
    reverseSearches*: uint64
    forwardSearches*: uint64
    searchCancels*: uint64
    pastes*: uint64
    pasteBytes*: uint64
    pasteDrops*: uint64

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
    escParam2: uint32
    escHasParam2: bool
    escInParam2: bool
    escParamOverflow: bool
    history: array[LineHistoryEntries, array[LineHistorySize, uint8]]
    historyLen: array[LineHistoryEntries, uint16]
    historyCount: uint32
    historyNext: uint32
    historyPos: uint32
    historyDraft: array[LineHistorySize, uint8]
    historyDraftLen: uint32
    historyDraftCursor: uint32
    searchActive: bool
    searchForward: bool
    searchQuery: array[LineHistorySize, uint8]
    searchQueryLen: uint32
    searchMatchPos: uint32
    searchScreenCells: uint32
    pasteActive: bool
    pasteBuf: array[LineEditSize, uint8]
    pasteLen: uint32
    pasteOverflow: bool
    pasteMarkerPos: uint8
    killRing: array[LineKillRingEntries, array[LineHistorySize, uint8]]
    killRingLen: array[LineKillRingEntries, uint16]
    killRingCount: uint32
    killRingNewest: uint32
    killChainDir: KillDirection
    yankActive: bool
    yankStart: uint32
    yankEnd: uint32
    yankIndex: uint32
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

proc resetSearch(ld: var LineDiscipline) =
  ld.searchActive = false
  ld.searchForward = false
  ld.searchQueryLen = 0'u32
  ld.searchMatchPos = 0'u32
  ld.searchScreenCells = 0'u32

proc resetPaste(ld: var LineDiscipline) =
  ld.pasteActive = false
  ld.pasteLen = 0'u32
  ld.pasteOverflow = false
  ld.pasteMarkerPos = 0'u8

proc resetEscape(ld: var LineDiscipline) =
  ld.escState = esGround
  ld.escParam = 0'u32
  ld.escHasParam = false
  ld.escParam2 = 0'u32
  ld.escHasParam2 = false
  ld.escInParam2 = false
  ld.escParamOverflow = false

proc lineSetFlags*(ld: var LineDiscipline, flags: uint64): bool =
  if (flags and not TtyFlagMask) != 0'u64:
    return false
  let wasCanonical = lineIsCanonical(ld)
  ld.flags = flags
  if wasCanonical and not lineIsCanonical(ld):
    utf8Reset(ld.decoder)
    resetEscape(ld)
    resetSearch(ld)
    resetPaste(ld)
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

proc breakKillChain(ld: var LineDiscipline) {.inline.} =
  ld.killChainDir = kdNone
  ld.yankActive = false

proc resetEdit(ld: var LineDiscipline) =
  ld.editLen = 0'u32
  ld.editCount = 0'u32
  ld.editCells = 0'u32
  ld.editCursor = 0'u32
  ld.yankActive = false
  ld.killChainDir = kdNone
  resetSearch(ld)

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

proc wordStartBefore(ld: LineDiscipline, pos: uint32): uint32 =
  var start = pos
  while start > 0'u32 and
      isSpaceScalar(ld.editScalars[int(start - 1'u32)].codepoint):
    start = start - 1'u32
  while start > 0'u32 and
      not isSpaceScalar(ld.editScalars[int(start - 1'u32)].codepoint):
    start = start - 1'u32
  start

proc wordEndAfter(ld: LineDiscipline, pos: uint32): uint32 =
  var stop = pos
  while stop < ld.editCount and
      isSpaceScalar(ld.editScalars[int(stop)].codepoint):
    stop = stop + 1'u32
  while stop < ld.editCount and
      not isSpaceScalar(ld.editScalars[int(stop)].codepoint):
    stop = stop + 1'u32
  stop

proc captureKillRange(ld: LineDiscipline, startIdx, endIdx: uint32,
    dst: var array[LineHistorySize, uint8]): uint32 =
  result = 0'u32
  var idx = startIdx
  while idx < endIdx:
    let rec = ld.editScalars[int(idx)]
    let start = int(rec.start)
    let length = int(rec.length)
    var j = 0
    while j < length:
      if result < uint32(LineHistorySize):
        dst[int(result)] = ld.edit[start + j]
        result = result + 1'u32
      inc j
    inc idx

proc recordKill(ld: var LineDiscipline, src: openArray[uint8],
    length: uint32, direction: KillDirection) =
  if length == 0'u32:
    return
  if ld.killRingCount > 0'u32 and ld.killChainDir == direction:
    let idx = int(ld.killRingNewest)
    let oldLen = uint32(ld.killRingLen[idx])
    if oldLen + length <= uint32(LineHistorySize):
      if direction == kdForward:
        var i = 0'u32
        while i < length:
          ld.killRing[idx][int(oldLen + i)] = src[int(i)]
          inc i
      else:
        var i = oldLen
        while i > 0'u32:
          i = i - 1'u32
          ld.killRing[idx][int(i + length)] = ld.killRing[idx][int(i)]
        i = 0'u32
        while i < length:
          ld.killRing[idx][int(i)] = src[int(i)]
          inc i
      ld.killRingLen[idx] = uint16(oldLen + length)
      ld.audit.killCoalesces = ld.audit.killCoalesces + 1'u64
      return
  if ld.killRingCount == 0'u32:
    ld.killRingNewest = 0'u32
    ld.killRingCount = 1'u32
  else:
    ld.killRingNewest = (ld.killRingNewest + 1'u32) mod
      uint32(LineKillRingEntries)
    if ld.killRingCount < uint32(LineKillRingEntries):
      ld.killRingCount = ld.killRingCount + 1'u32
  let idx = int(ld.killRingNewest)
  var i = 0'u32
  while i < length:
    ld.killRing[idx][int(i)] = src[int(i)]
    inc i
  ld.killRingLen[idx] = uint16(length)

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
    res: var LineFeedResult, echoOn, compactAtEnd: bool,
    direction: KillDirection): bool =
  if startIdx >= endIdx or endIdx > ld.editCount or
      ld.editCursor > ld.editCount:
    return false
  let oldCursorCells = cursorCells(ld)
  let oldCells = ld.editCells
  let atEnd = ld.editCursor == ld.editCount and endIdx == ld.editCount
  var captured: array[LineHistorySize, uint8]
  let capturedLen = captureKillRange(ld, startIdx, endIdx, captured)
  leaveHistory(ld)
  ld.yankActive = false
  let killedCells = removeRange(ld, startIdx, endIdx)
  recordKill(ld, captured, capturedLen, direction)
  ld.killChainDir = direction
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
  let start = wordStartBefore(ld, ld.editCursor)
  if start == ld.editCursor:
    return
  if applyKill(ld, start, ld.editCursor, res, echoOn, true, kdBackward):
    ld.audit.wordErases = ld.audit.wordErases + 1'u64

proc killWordAfterCursor(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  if ld.editCursor >= ld.editCount:
    return
  let stop = wordEndAfter(ld, ld.editCursor)
  if stop == ld.editCursor:
    return
  if applyKill(ld, ld.editCursor, stop, res, echoOn, false, kdForward):
    ld.audit.wordKills = ld.audit.wordKills + 1'u64

proc killToStart(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  if ld.editCursor == 0'u32 or ld.editLen == 0'u32:
    return
  if applyKill(ld, 0'u32, ld.editCursor, res, echoOn, true, kdBackward):
    ld.audit.lineKills = ld.audit.lineKills + 1'u64

proc killToEnd(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  if ld.editCursor >= ld.editCount:
    return
  if applyKill(ld, ld.editCursor, ld.editCount, res, echoOn, false, kdForward):
    ld.audit.tailKills = ld.audit.tailKills + 1'u64

proc countTextScalars(src: openArray[uint8], length: int): uint32 =
  var dec: Utf8Decoder
  utf8Reset(dec)
  result = 0'u32
  var i = 0
  while i < length:
    let step = utf8Feed(dec, src[i])
    inc i
    if step.status == usScalar and
        not (step.codepoint >= 0x80'u32 and step.codepoint <= 0x9F'u32):
      result = result + 1'u32

proc insertDecodedAtCursor(ld: var LineDiscipline, src: openArray[uint8],
    length: int) =
  var dec: Utf8Decoder
  utf8Reset(dec)
  var i = 0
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

proc insertTextAtCursor(ld: var LineDiscipline, src: openArray[uint8],
    length: int, res: var LineFeedResult, echoOn: bool): bool =
  if length <= 0:
    return false
  let scalarCount = countTextScalars(src, length)
  if scalarCount == 0'u32:
    return false
  if ld.editLen + uint32(length) + 1'u32 > uint32(LineEditSize) or
      ld.editCount + scalarCount > uint32(LineEditSize):
    ld.audit.overflows = ld.audit.overflows + 1'u64
    return false
  let oldCursorCells = cursorCells(ld)
  let oldCells = ld.editCells
  leaveHistory(ld)
  insertDecodedAtCursor(ld, src, length)
  redrawLine(ld, res, oldCursorCells, oldCells, echoOn)
  true

proc yank(ld: var LineDiscipline, res: var LineFeedResult, echoOn: bool) =
  breakKillChain(ld)
  if ld.killRingCount == 0'u32:
    return
  let idx = int(ld.killRingNewest)
  let n = int(ld.killRingLen[idx])
  var copy: array[LineHistorySize, uint8]
  var i = 0
  while i < n:
    copy[i] = ld.killRing[idx][i]
    inc i
  let startCursor = ld.editCursor
  if insertTextAtCursor(ld, copy, n, res, echoOn):
    ld.audit.yanks = ld.audit.yanks + 1'u64
    ld.yankActive = true
    ld.yankStart = startCursor
    ld.yankEnd = ld.editCursor
    ld.yankIndex = 0'u32

proc yankPop(ld: var LineDiscipline, res: var LineFeedResult, echoOn: bool) =
  ld.killChainDir = kdNone
  if not ld.yankActive or ld.killRingCount <= 1'u32:
    return
  if ld.yankEnd < ld.yankStart or ld.yankEnd > ld.editCount:
    return
  let nextIndex = (ld.yankIndex + 1'u32) mod ld.killRingCount
  let idx = int((ld.killRingNewest + uint32(LineKillRingEntries) -
    nextIndex) mod uint32(LineKillRingEntries))
  let n = int(ld.killRingLen[idx])
  if n <= 0:
    return
  var copy: array[LineHistorySize, uint8]
  var i = 0
  while i < n:
    copy[i] = ld.killRing[idx][i]
    inc i
  let newScalars = countTextScalars(copy, n)
  if newScalars == 0'u32:
    return
  var oldBytes = 0'u32
  var k = ld.yankStart
  while k < ld.yankEnd:
    oldBytes = oldBytes + uint32(ld.editScalars[int(k)].length)
    inc k
  let oldScalars = ld.yankEnd - ld.yankStart
  if ld.editLen - oldBytes + uint32(n) + 1'u32 > uint32(LineEditSize) or
      ld.editCount - oldScalars + newScalars > uint32(LineEditSize):
    ld.audit.overflows = ld.audit.overflows + 1'u64
    return
  let oldCursorCells = cursorCells(ld)
  let oldCells = ld.editCells
  leaveHistory(ld)
  discard removeRange(ld, ld.yankStart, ld.yankEnd)
  insertDecodedAtCursor(ld, copy, n)
  ld.yankEnd = ld.editCursor
  redrawLine(ld, res, oldCursorCells, oldCells, echoOn)
  ld.yankIndex = nextIndex
  ld.audit.yankPops = ld.audit.yankPops + 1'u64

proc appendScalar(ld: var LineDiscipline, width: uint8,
    encoded: array[4, uint8], encodedLen: uint8, codepoint: uint32,
    res: var LineFeedResult, echoOn: bool) =
  if encodedLen == 0'u8:
    ld.audit.utf8Invalid = ld.audit.utf8Invalid + 1'u64
    return
  let oldCursorCells = cursorCells(ld)
  let oldCells = ld.editCells
  let atEnd = ld.editCursor == ld.editCount
  breakKillChain(ld)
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
  breakKillChain(ld)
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
  breakKillChain(ld)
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
  breakKillChain(ld)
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

proc wordLeft(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  breakKillChain(ld)
  if ld.editCursor == 0'u32:
    return
  let target = wordStartBefore(ld, ld.editCursor)
  if target == ld.editCursor:
    return
  moveCursorTo(ld, target, res, echoOn)
  ld.audit.wordMoves = ld.audit.wordMoves + 1'u64

proc wordRight(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  breakKillChain(ld)
  if ld.editCursor >= ld.editCount:
    return
  let target = wordEndAfter(ld, ld.editCursor)
  if target == ld.editCursor:
    return
  moveCursorTo(ld, target, res, echoOn)
  ld.audit.wordMoves = ld.audit.wordMoves + 1'u64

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
  breakKillChain(ld)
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
  breakKillChain(ld)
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

proc echoText(res: var LineFeedResult, s: static string) =
  for i in 0 ..< s.len:
    echoByte(res, uint8(ord(s[i])))

proc textDisplayCells(src: openArray[uint8], length: int): uint32 =
  var dec: Utf8Decoder
  utf8Reset(dec)
  result = 0'u32
  var i = 0
  while i < length:
    let step = utf8Feed(dec, src[i])
    inc i
    if step.status == usScalar and
        not (step.codepoint >= 0x80'u32 and step.codepoint <= 0x9F'u32):
      result = result + uint32(utf8CellWidth(step.codepoint))

proc historyAgeIndex(ld: LineDiscipline, age: uint32): int =
  int((ld.historyNext + uint32(LineHistoryEntries) - age) mod
    uint32(LineHistoryEntries))

proc historyEntryContains(ld: LineDiscipline, idx: int,
    query: openArray[uint8], queryLen: int): bool =
  let n = int(ld.historyLen[idx])
  if queryLen == 0:
    return true
  if queryLen > n:
    return false
  var start = 0
  while start + queryLen <= n:
    var j = 0
    while j < queryLen and
        ld.history[idx][start + j] == query[j]:
      inc j
    if j == queryLen:
      return true
    inc start
  false

proc findHistoryMatchBackward(ld: LineDiscipline,
    startAge: uint32): uint32 =
  var age = if startAge < 1'u32: 1'u32 else: startAge
  while age <= ld.historyCount:
    let idx = historyAgeIndex(ld, age)
    if historyEntryContains(ld, idx, ld.searchQuery,
        int(ld.searchQueryLen)):
      return age
    age = age + 1'u32
  0'u32

proc findHistoryMatchForward(ld: LineDiscipline,
    startAge: uint32): uint32 =
  if ld.historyCount == 0'u32:
    return 0'u32
  var age =
    if startAge > ld.historyCount: ld.historyCount else: startAge
  while age >= 1'u32:
    let idx = historyAgeIndex(ld, age)
    if historyEntryContains(ld, idx, ld.searchQuery,
        int(ld.searchQueryLen)):
      return age
    age = age - 1'u32
  0'u32

proc searchStatusPrefixCells(ld: LineDiscipline): uint32 =
  if ld.searchForward:
    if ld.searchMatchPos != 0'u32: SearchForwardPrefixCells
    else: SearchForwardFailedPrefixCells
  else:
    if ld.searchMatchPos != 0'u32: SearchPrefixCells
    else: SearchFailedPrefixCells

proc searchStatusCells(ld: LineDiscipline): uint32 =
  result = searchStatusPrefixCells(ld) +
    textDisplayCells(ld.searchQuery, int(ld.searchQueryLen)) +
    SearchSuffixCells
  if ld.searchMatchPos != 0'u32:
    let idx = historyAgeIndex(ld, ld.searchMatchPos)
    result = result + textDisplayCells(ld.history[idx],
      int(ld.historyLen[idx]))

proc emitSearchStatus(ld: LineDiscipline, res: var LineFeedResult) =
  if ld.searchForward:
    if ld.searchMatchPos != 0'u32:
      echoText(res, "(i-search) '")
    else:
      echoText(res, "(failed i-search) '")
  else:
    if ld.searchMatchPos != 0'u32:
      echoText(res, "(reverse-i-search) '")
    else:
      echoText(res, "(failed reverse-i-search) '")
  var i = 0'u32
  while i < ld.searchQueryLen:
    echoByte(res, ld.searchQuery[int(i)])
    i = i + 1'u32
  echoText(res, "': ")
  if ld.searchMatchPos != 0'u32:
    let idx = historyAgeIndex(ld, ld.searchMatchPos)
    let n = uint32(ld.historyLen[idx])
    var j = 0'u32
    while j < n:
      echoByte(res, ld.history[idx][int(j)])
      j = j + 1'u32

proc redrawSearchStatus(ld: var LineDiscipline, res: var LineFeedResult,
    oldCursorCells, oldCells: uint32, echoOn: bool) =
  let newCells = searchStatusCells(ld)
  if echoOn:
    if oldCursorCells > 0'u32:
      echoRepeat(res, 8'u8, oldCursorCells)
    emitSearchStatus(ld, res)
    let maxCells = if oldCells > newCells: oldCells else: newCells
    if maxCells > newCells:
      echoRepeat(res, 32'u8, maxCells - newCells)
      echoRepeat(res, 8'u8, maxCells - newCells)
  ld.searchScreenCells = newCells

proc searchStep(ld: var LineDiscipline, forward: bool,
    res: var LineFeedResult, echoOn: bool) =
  breakKillChain(ld)
  if not ld.searchActive:
    ld.searchActive = true
    ld.searchForward = forward
    ld.searchQueryLen = 0'u32
    ld.searchMatchPos =
      if forward: findHistoryMatchForward(ld, ld.historyCount)
      else: findHistoryMatchBackward(ld, 1'u32)
    let oldCursorCells = cursorCells(ld)
    let oldCells = ld.editCells
    redrawSearchStatus(ld, res, oldCursorCells, oldCells, echoOn)
    if forward:
      ld.audit.forwardSearches = ld.audit.forwardSearches + 1'u64
    else:
      ld.audit.reverseSearches = ld.audit.reverseSearches + 1'u64
    return
  if ld.searchForward != forward:
    let oldScreenCells = ld.searchScreenCells
    var startAge = 0'u32
    if forward:
      if ld.searchMatchPos == 0'u32:
        startAge = ld.historyCount
      elif ld.searchMatchPos > 1'u32:
        startAge = ld.searchMatchPos - 1'u32
    else:
      if ld.searchMatchPos == 0'u32:
        startAge = 1'u32
      else:
        startAge = ld.searchMatchPos + 1'u32
    var nextPos = 0'u32
    if startAge != 0'u32:
      nextPos =
        if forward: findHistoryMatchForward(ld, startAge)
        else: findHistoryMatchBackward(ld, startAge)
    ld.searchForward = forward
    if nextPos != 0'u32:
      ld.searchMatchPos = nextPos
    redrawSearchStatus(ld, res, oldScreenCells, oldScreenCells, echoOn)
    if forward:
      ld.audit.forwardSearches = ld.audit.forwardSearches + 1'u64
    else:
      ld.audit.reverseSearches = ld.audit.reverseSearches + 1'u64
    return
  if ld.searchMatchPos == 0'u32:
    return
  var nextPos = 0'u32
  if forward:
    if ld.searchMatchPos > 1'u32:
      nextPos = findHistoryMatchForward(ld, ld.searchMatchPos - 1'u32)
  else:
    nextPos = findHistoryMatchBackward(ld, ld.searchMatchPos + 1'u32)
  if nextPos == 0'u32:
    return
  ld.searchMatchPos = nextPos
  let oldScreenCells = ld.searchScreenCells
  redrawSearchStatus(ld, res, oldScreenCells, oldScreenCells, echoOn)
  if forward:
    ld.audit.forwardSearches = ld.audit.forwardSearches + 1'u64
  else:
    ld.audit.reverseSearches = ld.audit.reverseSearches + 1'u64

proc searchQueryChanged(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  let oldScreenCells = ld.searchScreenCells
  ld.searchMatchPos =
    if ld.searchForward: findHistoryMatchForward(ld, ld.historyCount)
    else: findHistoryMatchBackward(ld, 1'u32)
  redrawSearchStatus(ld, res, oldScreenCells, oldScreenCells, echoOn)

proc appendSearchQuery(ld: var LineDiscipline, src: openArray[uint8],
    length: int, res: var LineFeedResult, echoOn: bool) =
  if length <= 0:
    return
  if ld.searchQueryLen + uint32(length) > uint32(LineHistorySize):
    ld.audit.overflows = ld.audit.overflows + 1'u64
    return
  var i = 0
  while i < length:
    ld.searchQuery[int(ld.searchQueryLen) + i] = src[i]
    inc i
  ld.searchQueryLen = ld.searchQueryLen + uint32(length)
  searchQueryChanged(ld, res, echoOn)

proc removeSearchQueryScalar(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  if ld.searchQueryLen == 0'u32:
    return
  var n = ld.searchQueryLen - 1'u32
  while n > 0'u32 and (ld.searchQuery[int(n)] and 0xC0'u8) == 0x80'u8:
    n = n - 1'u32
  ld.searchQueryLen = n
  searchQueryChanged(ld, res, echoOn)

proc acceptSearch(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  if not ld.searchActive:
    return
  let oldScreenCells = ld.searchScreenCells
  let matchPos = ld.searchMatchPos
  ld.searchActive = false
  ld.searchForward = false
  ld.searchQueryLen = 0'u32
  ld.searchMatchPos = 0'u32
  ld.searchScreenCells = 0'u32
  if matchPos != 0'u32:
    let idx = historyAgeIndex(ld, matchPos)
    let n = int(ld.historyLen[idx])
    loadEditBytes(ld, ld.history[idx], n, uint32(n))
  ld.historyPos = 0'u32
  redrawLine(ld, res, oldScreenCells, oldScreenCells, echoOn)

proc cancelSearch(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  if not ld.searchActive:
    return
  let oldScreenCells = ld.searchScreenCells
  ld.searchActive = false
  ld.searchForward = false
  ld.searchQueryLen = 0'u32
  ld.searchMatchPos = 0'u32
  ld.searchScreenCells = 0'u32
  redrawLine(ld, res, oldScreenCells, oldScreenCells, echoOn)

proc submitEditLine(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  if echoOn:
    echoChar(res, uint8(ord('\n')))
  if ld.editLen + 1'u32 >= uint32(LineEditSize):
    ld.audit.overflows = ld.audit.overflows + 1'u64
  resetEscape(ld)
  flushEditLine(ld, true)
  ld.audit.bytesIn = ld.audit.bytesIn + 1'u64

proc appendPasteByte(ld: var LineDiscipline, value: uint8) =
  if ld.pasteOverflow:
    ld.audit.pasteDrops = ld.audit.pasteDrops + 1'u64
    return
  if ld.pasteLen >= uint32(LineEditSize):
    ld.pasteOverflow = true
    ld.audit.overflows = ld.audit.overflows + 1'u64
    ld.audit.pasteDrops = ld.audit.pasteDrops + 1'u64
    return
  ld.pasteBuf[int(ld.pasteLen)] = value
  ld.pasteLen = ld.pasteLen + 1'u32

proc pasteAsciiData(ld: var LineDiscipline, value: uint8) =
  if value == 9'u8 or value == 10'u8 or value == 13'u8:
    appendPasteByte(ld, 32'u8)
  elif value >= 32'u8 and value < 127'u8:
    appendPasteByte(ld, value)
  else:
    ld.audit.pasteDrops = ld.audit.pasteDrops + 1'u64

proc appendPasteScalar(ld: var LineDiscipline, cp: uint32) =
  if cp <= 0x9F'u32:
    ld.audit.pasteDrops = ld.audit.pasteDrops + 1'u64
    return
  var encoded: array[4, uint8]
  let n = utf8Encode(cp, encoded)
  if n == 0'u8:
    ld.audit.utf8Invalid = ld.audit.utf8Invalid + 1'u64
    ld.audit.pasteDrops = ld.audit.pasteDrops + 1'u64
    return
  var i = 0'u8
  while i < n:
    appendPasteByte(ld, encoded[int(i)])
    inc i

proc startPaste(ld: var LineDiscipline) =
  ld.pasteActive = true
  ld.pasteLen = 0'u32
  ld.pasteOverflow = false
  ld.pasteMarkerPos = 0'u8

proc flushPasteMarkerPrefix(ld: var LineDiscipline, count: uint8) =
  var i = 0'u8
  while i < count:
    pasteAsciiData(ld, PasteEndMarker[int(i)])
    inc i

proc finishPaste(ld: var LineDiscipline, res: var LineFeedResult,
    echoOn: bool) =
  ld.pasteActive = false
  ld.pasteMarkerPos = 0'u8
  ld.audit.pastes = ld.audit.pastes + 1'u64
  if ld.pasteOverflow:
    ld.pasteLen = 0'u32
    ld.pasteOverflow = false
    return
  let n = int(ld.pasteLen)
  ld.pasteLen = 0'u32
  if n > 0:
    breakKillChain(ld)
    if insertTextAtCursor(ld, ld.pasteBuf, n, res, echoOn):
      ld.audit.pasteBytes = ld.audit.pasteBytes + uint64(n)

proc handlePasteByte(ld: var LineDiscipline, b: uint8,
    res: var LineFeedResult, echoOn: bool): bool =
  if ld.pasteMarkerPos > 0'u8:
    if b == PasteEndMarker[int(ld.pasteMarkerPos)]:
      if ld.pasteMarkerPos == 5'u8:
        finishPaste(ld, res, echoOn)
      else:
        ld.pasteMarkerPos = ld.pasteMarkerPos + 1'u8
      return true
    flushPasteMarkerPrefix(ld, ld.pasteMarkerPos)
    ld.pasteMarkerPos = 0'u8
  if b == 0x1B'u8:
    ld.pasteMarkerPos = 1'u8
    return true
  if b >= 0x80'u8:
    return false
  pasteAsciiData(ld, b)
  true

proc handleSearchAsciiByte(ld: var LineDiscipline, ch: uint8,
    res: var LineFeedResult, echoOn: bool): bool =
  if ch == 3'u8 or ch == 26'u8:
    cancelSearch(ld, res, echoOn)
    return false
  if ch == 18'u8: # Ctrl-R: start, switch, or advance reverse search
    searchStep(ld, false, res, echoOn)
    return true
  if ch == 19'u8: # Ctrl-S: start, switch, or advance forward search
    searchStep(ld, true, res, echoOn)
    return true
  if ch == 7'u8: # Ctrl-G: cancel search and restore the draft
    cancelSearch(ld, res, echoOn)
    ld.audit.searchCancels = ld.audit.searchCancels + 1'u64
    return true
  if ch == 8'u8 or ch == 127'u8:
    removeSearchQueryScalar(ld, res, echoOn)
    return true
  if ch == uint8(ord('\r')) or ch == uint8(ord('\n')):
    acceptSearch(ld, res, echoOn)
    submitEditLine(ld, res, echoOn)
    return true
  if ch >= 32'u8 and ch < 127'u8:
    var bytes: array[1, uint8]
    bytes[0] = ch
    appendSearchQuery(ld, bytes, 1, res, echoOn)
  true

proc appendAsciiPrintable(ld: var LineDiscipline, ch: uint8,
    res: var LineFeedResult, echoOn: bool) =
  var bytes: array[4, uint8]
  bytes[0] = ch
  appendScalar(ld, 1'u8, bytes, 1'u8, uint32(ch), res, echoOn)

proc processAsciiByte(ld: var LineDiscipline, ch: uint8, res: var LineFeedResult,
    echoOn: bool) =
  if ch == 27'u8: # ESC starts a bounded input escape sequence
    resetEscape(ld)
    ld.escState = esEsc
    return
  if ld.searchActive:
    if handleSearchAsciiByte(ld, ch, res, echoOn):
      return
  if ch == uint8(ord('\r')) or ch == uint8(ord('\n')):
    submitEditLine(ld, res, echoOn)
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
  elif ch == 18'u8: # Ctrl-R: incremental reverse history search
    searchStep(ld, false, res, echoOn)
  elif ch == 19'u8: # Ctrl-S: incremental forward history search
    searchStep(ld, true, res, echoOn)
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
  if ld.pasteActive:
    appendPasteScalar(ld, cp)
    return
  if cp <= 0x9F'u32:
    # C1 controls are valid UTF-8 but not printable line input.
    return
  let width = utf8CellWidth(cp)
  var encoded: array[4, uint8]
  let encodedLen = utf8Encode(cp, encoded)
  if encodedLen == 0'u8:
    ld.audit.utf8Invalid = ld.audit.utf8Invalid + 1'u64
    return
  if ld.searchActive:
    appendSearchQuery(ld, encoded, int(encodedLen), res, echoOn)
    return
  appendScalar(ld, width, encoded, encodedLen, cp, res, echoOn)

proc handleEscapeByte(ld: var LineDiscipline, b: uint8,
    res: var LineFeedResult, echoOn: bool): bool =
  if ld.searchActive:
    case ld.escState
    of esGround:
      return false
    of esEsc:
      if b == uint8(ord('[')):
        resetEscape(ld)
        ld.escState = esCsi
        return true
      resetEscape(ld)
      ld.audit.escapesIgnored = ld.audit.escapesIgnored + 1'u64
      if b < 0x20'u8 or b >= 0x7F'u8:
        return false
      return true
    of esCsi:
      if b >= 0x40'u8 and b <= 0x7E'u8:
        resetEscape(ld)
        ld.audit.escapesIgnored = ld.audit.escapesIgnored + 1'u64
        return true
      if b == 0x1B'u8:
        resetEscape(ld)
        ld.escState = esEsc
        ld.audit.escapesIgnored = ld.audit.escapesIgnored + 1'u64
        return true
      if b < 0x20'u8 or b >= 0x7F'u8:
        resetEscape(ld)
        ld.audit.escapesIgnored = ld.audit.escapesIgnored + 1'u64
        return false
      return true
  case ld.escState
  of esGround:
    return false
  of esEsc:
    if b == uint8(ord('[')):
      resetEscape(ld)
      ld.escState = esCsi
      return true
    if b == 0x1B'u8:
      ld.audit.escapesIgnored = ld.audit.escapesIgnored + 1'u64
      return true
    if b == uint8(ord('b')) or b == uint8(ord('f')) or
        b == uint8(ord('d')) or b == uint8(ord('y')):
      let alt = b
      resetEscape(ld)
      case alt
      of uint8(ord('b')):
        wordLeft(ld, res, echoOn)
      of uint8(ord('f')):
        wordRight(ld, res, echoOn)
      of uint8(ord('d')):
        killWordAfterCursor(ld, res, echoOn)
      of uint8(ord('y')):
        yankPop(ld, res, echoOn)
      else:
        discard
      return true
    ld.audit.escapesIgnored = ld.audit.escapesIgnored + 1'u64
    resetEscape(ld)
    return false
  of esCsi:
    if b >= 0x40'u8 and b <= 0x7E'u8:
      let final = b
      let hasParam = ld.escHasParam
      let param = ld.escParam
      let hasParam2 = ld.escHasParam2
      let param2 = ld.escParam2
      let overflow = ld.escParamOverflow
      resetEscape(ld)
      var recognized = true
      if overflow:
        recognized = false
      else:
        case final
        of uint8(ord('A')):
          historyPrevious(ld, res, echoOn)
        of uint8(ord('B')):
          historyNext(ld, res, echoOn)
        of uint8(ord('C')):
          if hasParam2 and (param2 == 5'u32 or param2 == 3'u32):
            wordRight(ld, res, echoOn)
          else:
            cursorRight(ld, res, echoOn)
        of uint8(ord('D')):
          if hasParam2 and (param2 == 5'u32 or param2 == 3'u32):
            wordLeft(ld, res, echoOn)
          else:
            cursorLeft(ld, res, echoOn)
        of uint8(ord('H')):
          cursorHome(ld, res, echoOn)
        of uint8(ord('F')):
          cursorEnd(ld, res, echoOn)
        of uint8(ord('~')):
          if hasParam and not hasParam2:
            case param
            of 1'u32, 7'u32:
              cursorHome(ld, res, echoOn)
            of 4'u32, 8'u32:
              cursorEnd(ld, res, echoOn)
            of 3'u32:
              deleteAtCursor(ld, res, echoOn)
            of 200'u32:
              startPaste(ld)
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
    # Parameter/intermediate bytes (0x20..0x3F): up to two numeric params.
    if b == uint8(ord(';')):
      if ld.escInParam2 or ld.escParamOverflow:
        ld.escParamOverflow = true
      else:
        ld.escInParam2 = true
      return true
    if b >= uint8(ord('0')) and b <= uint8(ord('9')):
      let digit = uint32(b - uint8(ord('0')))
      if not ld.escParamOverflow:
        if ld.escInParam2:
          ld.escHasParam2 = true
          if ld.escParam2 > 999'u32:
            ld.escParamOverflow = true
          else:
            ld.escParam2 = ld.escParam2 * 10'u32 + digit
            if ld.escParam2 > 9999'u32:
              ld.escParamOverflow = true
        else:
          ld.escHasParam = true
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
  ## scalars are echoed as their original bytes; cursor keys and Alt-B/F move
  ## by scalar/word with bounded redraw; kills fill a bounded kill ring and
  ## Ctrl-Y/Alt-Y yank/rotate it; Up/Down browse command history; Ctrl-R runs
  ## an incremental reverse history search over that bounded ring. Bracketed
  ## paste markers capture literal text and commit it on the closing marker.
  res = LineFeedResult()
  if not lineIsCanonical(ld):
    return
  let echoOn = (ld.flags and TtyEcho) != 0'u64
  var b = ch
  while true:
    if ld.pasteActive:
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
          ld.audit.pasteDrops = ld.audit.pasteDrops + 1'u64
          if not step.reprocess:
            return
      if handlePasteByte(ld, b, res, echoOn):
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
        ld.audit.pasteDrops = ld.audit.pasteDrops + 1'u64
        if not step.reprocess:
          return
      continue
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
