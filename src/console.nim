## Bounded bitmap-font terminal over the framebuffer with serial fallback.
##
## The layout is a pure model; the live terminal layers a bounded VT/ANSI
## parser, a per-cell character/attribute shadow, a 16-color palette, cursor
## movement/visibility, erase/clear operations, and save/restore state on top.
## Rendering is static, allocation-free, and task-context only.

import ./framebuffer
import ./font8x16
import ./serial
import ./ansi
import ./terminput
import ./utf8

const
  ConsoleForeground* = 0x00FFFFFF'u32
  ConsoleBackground* = 0x00000000'u32
  ConsoleTabWidth* = 8'u64
  MaxConsoleCols* = 320
  MaxConsoleRows* = 128
  MaxConsoleCells = MaxConsoleCols * MaxConsoleRows

  ConsoleDefaultFg* = 15'u8
  ConsoleDefaultBg* = 0'u8
  ConsoleAttrBold* = 1'u8
  ConsoleAttrReverse* = 2'u8

  ConsolePalette*: array[16, uint32] = [
    0x000000'u32, 0xAA0000'u32, 0x00AA00'u32, 0xAA5500'u32,
    0x0000AA'u32, 0xAA00AA'u32, 0x00AAAA'u32, 0xAAAAAA'u32,
    0x555555'u32, 0xFF5555'u32, 0x55FF55'u32, 0xFFFF55'u32,
    0x5555FF'u32, 0xFF55FF'u32, 0x55FFFF'u32, 0xFFFFFF'u32
  ]

type
  ConsoleMode* = enum
    cmUninitialized
    cmFramebuffer
    cmSerial

  ConsoleLayout* = object
    cols*: uint64
    rows*: uint64
    col*: uint64
    row*: uint64
    scrolls*: uint64
    marginTop*: uint64
    marginBottom*: uint64

  ConsoleOp* = enum
    coNone
    coDraw
    coScrollThenDraw
    coScroll

  ConsoleCell = object
    cp: uint32
    width: uint8 # 0 = wide continuation, 1 = narrow, 2 = wide lead
    fg: uint8
    bg: uint8
    attrs: uint8

  SavedCursor = object
    valid: bool
    col: uint64
    row: uint64
    fg: uint8
    bg: uint8
    attrs: uint8
    visible: bool

proc consoleLayoutInit*(cols, rows: uint64): ConsoleLayout =
  result.cols = if cols == 0'u64: 1'u64 else: cols
  result.rows = if rows == 0'u64: 1'u64 else: rows
  result.col = 0'u64
  result.row = 0'u64
  result.scrolls = 0'u64
  result.marginTop = 0'u64
  result.marginBottom = result.rows - 1'u64

proc consoleSetScrollMargins*(layout: var ConsoleLayout, top, bottom: uint64):
    bool =
  ## Set zero-based inclusive scroll margins. Requires top <= bottom < rows.
  if layout.rows == 0'u64 or top > bottom or bottom >= layout.rows:
    return false
  layout.marginTop = top
  layout.marginBottom = bottom
  true

proc advanceLineLayout(layout: var ConsoleLayout): bool =
  ## Move down one line, scrolling the scroll region when on its bottom margin.
  let bottom = if layout.marginBottom < layout.rows: layout.marginBottom
    else: layout.rows - 1'u64
  if layout.row == bottom:
    layout.row = bottom
    inc layout.scrolls
    return true
  if layout.row + 1'u64 < layout.rows:
    layout.row = layout.row + 1'u64
  false

proc placeWidthLayout(layout: var ConsoleLayout, cellWidth: uint64,
                      outX, outY: var uint64): ConsoleOp =
  outX = 0'u64
  outY = 0'u64
  if cellWidth == 0'u64:
    return coNone
  var width = cellWidth
  if width > layout.cols:
    width = 1'u64
  var needScroll = false
  if layout.col + width > layout.cols:
    layout.col = 0'u64
    needScroll = advanceLineLayout(layout)
  outX = layout.col
  outY = layout.row
  layout.col = layout.col + width
  if needScroll:
    coScrollThenDraw
  else:
    coDraw

proc consolePutCharLayout*(layout: var ConsoleLayout, ch: char,
                           outX, outY: var uint64): ConsoleOp =
  ## Advance the pure layout state for one printable/control character.
  outX = 0'u64
  outY = 0'u64
  if ch == '\n':
    layout.col = 0'u64
    if advanceLineLayout(layout):
      return coScroll
    return coNone
  if ch == '\r':
    layout.col = 0'u64
    return coNone
  if ch == '\t':
    let nextCol = ((layout.col div ConsoleTabWidth) + 1'u64) * ConsoleTabWidth
    if nextCol >= layout.cols:
      layout.col = 0'u64
      if advanceLineLayout(layout):
        return coScroll
      return coNone
    layout.col = nextCol
    return coNone
  if ch == '\b' or ch == char(127):
    if layout.col > 0'u64:
      dec layout.col
    return coNone

  let code = ord(ch)
  if code < FontFirst or code > FontLast:
    return coNone
  placeWidthLayout(layout, 1'u64, outX, outY)

proc consolePutScalarLayout*(layout: var ConsoleLayout, cp: uint32,
                             outX, outY: var uint64): ConsoleOp =
  ## Advance the pure layout state for one decoded Unicode scalar. Combining
  ## scalars (width 0) leave the cursor untouched; wide scalars wrap before
  ## drawing when fewer than two columns remain.
  outX = 0'u64
  outY = 0'u64
  if cp < 0x80'u32:
    let ch = char(cp)
    if cp < 0x20'u32 or cp == 0x7F'u32:
      return consolePutCharLayout(layout, ch, outX, outY)
  let width = uint64(utf8CellWidth(cp))
  if width == 0'u64:
    return coNone
  placeWidthLayout(layout, width, outX, outY)

type
  AltReturnState = object
    valid: bool
    saved: SavedCursor
    marginTop: uint64
    marginBottom: uint64

  ConsoleResponseHook* = proc(src: ptr uint8, len: uint64) {.nimcall.}

var
  consoleModeValue = cmUninitialized
  consoleLayoutValue: ConsoleLayout
  mainCells: array[MaxConsoleCells, ConsoleCell]
  altCells: array[MaxConsoleCells, ConsoleCell]
  usingAltScreenValue = false
  altReturn: AltReturnState
  ansiParser: AnsiParser
  byteDecoder: Utf8Decoder
  currentFg: uint8 = ConsoleDefaultFg
  currentBg: uint8 = ConsoleDefaultBg
  currentAttrs: uint8 = 0'u8
  cursorVisibleValue = true
  savedCursor: SavedCursor
  inputModes: TerminalInputModes
  responseHook: ConsoleResponseHook = nil

proc setConsoleResponseHook*(hook: ConsoleResponseHook) =
  responseHook = hook

proc consoleBracketedPasteEnabled*(): bool {.inline.} =
  inputModes.bracketedPaste

proc consoleMouseMode*(): MouseMode {.inline.} =
  inputModes.mouseMode

proc consoleMouseSgrEnabled*(): bool {.inline.} =
  inputModes.mouseSgr

proc defaultCell(): ConsoleCell {.inline.} =
  ConsoleCell(cp: 32'u32, width: 1'u8, fg: ConsoleDefaultFg,
    bg: ConsoleDefaultBg, attrs: 0'u8)

proc blankCell(bg: uint8): ConsoleCell {.inline.} =
  ConsoleCell(cp: 32'u32, width: 1'u8, fg: ConsoleDefaultFg, bg: bg,
    attrs: 0'u8)

proc cellIndex(col, row: uint64): int {.inline.} =
  int(row * consoleLayoutValue.cols + col)

proc cellAt(col, row: uint64): ConsoleCell {.inline.} =
  if col >= consoleLayoutValue.cols or row >= consoleLayoutValue.rows:
    return defaultCell()
  let idx = cellIndex(col, row)
  if usingAltScreenValue: altCells[idx] else: mainCells[idx]

proc setCell(col, row: uint64, cell: ConsoleCell) {.inline.} =
  if col < consoleLayoutValue.cols and row < consoleLayoutValue.rows:
    let idx = cellIndex(col, row)
    if usingAltScreenValue: altCells[idx] = cell
    else: mainCells[idx] = cell

proc clearCellGrid(cell: ConsoleCell) =
  let count = int(consoleLayoutValue.cols * consoleLayoutValue.rows)
  for i in 0 ..< count:
    if i < MaxConsoleCells:
      if usingAltScreenValue: altCells[i] = cell
      else: mainCells[i] = cell

proc scrollRegionCellsUp(topRow, bottomRow, n: uint64, blank: ConsoleCell) =
  if topRow > bottomRow or bottomRow >= consoleLayoutValue.rows or n == 0'u64:
    return
  let cols = consoleLayoutValue.cols
  let regionRows = bottomRow - topRow + 1'u64
  if n >= regionRows:
    var row = topRow
    while row <= bottomRow:
      var col = 0'u64
      while col < cols:
        setCell(col, row, blank)
        inc col
      inc row
    return
  var row = topRow
  while row + n <= bottomRow:
    var col = 0'u64
    while col < cols:
      setCell(col, row, cellAt(col, row + n))
      inc col
    inc row
  while row <= bottomRow:
    var col = 0'u64
    while col < cols:
      setCell(col, row, blank)
      inc col
    inc row

proc scrollRegionCellsDown(topRow, bottomRow, n: uint64, blank: ConsoleCell) =
  if topRow > bottomRow or bottomRow >= consoleLayoutValue.rows or n == 0'u64:
    return
  let cols = consoleLayoutValue.cols
  let regionRows = bottomRow - topRow + 1'u64
  if n >= regionRows:
    var row = topRow
    while row <= bottomRow:
      var col = 0'u64
      while col < cols:
        setCell(col, row, blank)
        inc col
      inc row
    return
  var row = bottomRow
  while row >= topRow + n:
    var col = 0'u64
    while col < cols:
      setCell(col, row, cellAt(col, row - n))
      inc col
    if row == 0'u64:
      break
    dec row
  row = topRow
  while row < topRow + n:
    var col = 0'u64
    while col < cols:
      setCell(col, row, blank)
      inc col
    inc row

proc normalizeRow(row: uint64): bool =
  ## Repair wide-cell pairing after an edit: a wide lead with no adjacent
  ## continuation becomes a narrow fallback cell, and a continuation with no
  ## preceding wide lead becomes a blank cell. Returns true if any cell changed.
  if row >= consoleLayoutValue.rows:
    return false
  let cols = consoleLayoutValue.cols
  var col = 0'u64
  while col < cols:
    let cell = cellAt(col, row)
    if cell.width == 2'u8:
      if col + 1'u64 < cols and cellAt(col + 1'u64, row).width == 0'u8:
        col = col + 2'u64
        continue
      setCell(col, row, ConsoleCell(cp: cell.cp, width: 1'u8,
        fg: cell.fg, bg: cell.bg, attrs: cell.attrs))
      result = true
    elif cell.width == 0'u8:
      setCell(col, row, blankCell(cell.bg))
      result = true
    inc col

proc cellEffectiveColors(cell: ConsoleCell, invert: bool,
                         fgRgb, bgRgb: var uint32) =
  var fg = cell.fg
  var bg = cell.bg
  if (cell.attrs and ConsoleAttrBold) != 0'u8 and fg < 8'u8:
    fg = fg + 8'u8
  if (cell.attrs and ConsoleAttrReverse) != 0'u8:
    let tmp = fg
    fg = bg
    bg = tmp
  if invert:
    let tmp = fg
    fg = bg
    bg = tmp
  fgRgb = ConsolePalette[int(fg and 15'u8)]
  bgRgb = ConsolePalette[int(bg and 15'u8)]

proc drawGlyphCellStyled(col, row: uint64, ch: char,
                         fgColor, bgColor: uint32) =
  let baseX = col * FontWidth
  let baseY = row * FontHeight
  var gy = 0
  while gy < FontHeight:
    let bits = glyphRow(ch, gy)
    var gx = 0
    while gx < FontWidth:
      let color =
        if (bits and (1'u8 shl (7 - gx))) != 0'u8:
          fgColor
        else:
          bgColor
      discard putPixel(baseX + uint64(gx), baseY + uint64(gy), color)
      inc gx
    inc gy

proc drawWideBoxHalf(col, row: uint64, continuation: bool,
                     fgColor, bgColor: uint32) =
  ## Draw the left or right 8-pixel half of a 16x16 hollow fallback box for
  ## wide scalars the ASCII bitmap font cannot represent.
  var leadCol = col
  if continuation and col > 0'u64:
    leadCol = col - 1'u64
  let baseX = leadCol * uint64(FontWidth)
  let baseY = row * uint64(FontHeight)
  let boxWidth = uint64(FontWidth * 2)
  let firstGx = if continuation: uint64(FontWidth) else: 0'u64
  let endGx = firstGx + uint64(FontWidth)
  var gy = 0
  while gy < FontHeight:
    var gx = firstGx
    while gx < endGx:
      let border = gy == 0 or gy == FontHeight - 1 or
        gx == 0 or gx == boxWidth - 1'u64
      discard putPixel(baseX + gx, baseY + uint64(gy),
        if border: fgColor else: bgColor)
      inc gx
    inc gy

proc drawCell(col, row: uint64, cell: ConsoleCell, invert: bool) =
  var fgRgb = 0'u32
  var bgRgb = 0'u32
  cellEffectiveColors(cell, invert, fgRgb, bgRgb)
  if cell.width == 0'u8:
    drawWideBoxHalf(col, row, true, fgRgb, bgRgb)
  elif cell.width == 2'u8:
    drawWideBoxHalf(col, row, false, fgRgb, bgRgb)
  elif cell.cp >= uint32(FontFirst) and cell.cp <= uint32(FontLast):
    drawGlyphCellStyled(col, row, char(cell.cp), fgRgb, bgRgb)
  else:
    drawGlyphCellStyled(col, row, '?', fgRgb, bgRgb)

proc drawCursorAtCurrent() =
  if consoleModeValue != cmFramebuffer or not cursorVisibleValue:
    return
  if consoleLayoutValue.col >= consoleLayoutValue.cols or
      consoleLayoutValue.row >= consoleLayoutValue.rows:
    return
  drawCell(consoleLayoutValue.col, consoleLayoutValue.row,
    cellAt(consoleLayoutValue.col, consoleLayoutValue.row), true)

proc eraseCursorAtCurrent() =
  if consoleModeValue != cmFramebuffer or not cursorVisibleValue:
    return
  if consoleLayoutValue.col >= consoleLayoutValue.cols or
      consoleLayoutValue.row >= consoleLayoutValue.rows:
    return
  drawCell(consoleLayoutValue.col, consoleLayoutValue.row,
    cellAt(consoleLayoutValue.col, consoleLayoutValue.row), false)

proc activeBgRgb(): uint32 {.inline.} =
  ConsolePalette[int(currentBg and 15'u8)]

proc redrawRow(row: uint64) =
  if consoleModeValue != cmFramebuffer:
    return
  var col = 0'u64
  while col < consoleLayoutValue.cols:
    drawCell(col, row, cellAt(col, row), false)
    inc col

proc redrawRegion(topRow, bottomRow: uint64) =
  if consoleModeValue != cmFramebuffer:
    return
  var row = topRow
  while row <= bottomRow and row < consoleLayoutValue.rows:
    redrawRow(row)
    inc row

proc redrawAllCells() =
  if consoleModeValue != cmFramebuffer:
    return
  discard fillScreen(ConsoleBackground)
  var row = 0'u64
  while row < consoleLayoutValue.rows:
    redrawRow(row)
    inc row

proc consoleScrollScreen() =
  let top = consoleLayoutValue.marginTop
  let bottom = if consoleLayoutValue.marginBottom < consoleLayoutValue.rows:
    consoleLayoutValue.marginBottom else: consoleLayoutValue.rows - 1'u64
  scrollRegionCellsUp(top, bottom, 1'u64, blankCell(currentBg))
  if consoleModeValue == cmFramebuffer:
    discard scrollUpRectPixels(0'u64, top * uint64(FontHeight),
      framebufferInfo().width, (bottom - top + 1'u64) * uint64(FontHeight),
      uint64(FontHeight), activeBgRgb())

proc clampCols(cols: uint64): uint64 =
  if cols > uint64(MaxConsoleCols): uint64(MaxConsoleCols) else: cols

proc clampRows(rows: uint64): uint64 =
  if rows > uint64(MaxConsoleRows): uint64(MaxConsoleRows) else: rows

proc resetTerminalState(): bool =
  ## Reset parser, SGR/attributes, cursor visibility, saved cursor, grid, and
  ## layout to the default black/white terminal state.
  ansiReset(ansiParser)
  utf8Reset(byteDecoder)
  currentFg = ConsoleDefaultFg
  currentBg = ConsoleDefaultBg
  currentAttrs = 0'u8
  cursorVisibleValue = true
  savedCursor = SavedCursor()
  usingAltScreenValue = false
  altReturn = AltReturnState()
  inputModes = TerminalInputModes()
  if consoleModeValue == cmFramebuffer:
    let info = framebufferInfo()
    consoleLayoutValue = consoleLayoutInit(
      clampCols(info.width div uint64(FontWidth)),
      clampRows(info.height div uint64(FontHeight)))
    clearCellGrid(defaultCell())
    let ok = fillScreen(ConsoleBackground)
    drawCursorAtCurrent()
    return ok
  true

proc consoleInitSerialFallback*(): ConsoleMode =
  ## Explicit serial-only console selection, also used to verify fallback.
  consoleModeValue = cmSerial
  discard resetTerminalState()
  cmSerial

proc consoleInit*(): ConsoleMode =
  if not framebufferInitialized():
    if framebufferInit() != fbOk:
      consoleModeValue = cmSerial
      discard resetTerminalState()
      return cmSerial
  consoleModeValue = cmFramebuffer
  discard resetTerminalState()
  cmFramebuffer

proc consoleMode*(): ConsoleMode {.inline.} =
  consoleModeValue

proc consoleLayout*(): ConsoleLayout {.inline.} =
  consoleLayoutValue

proc consoleClearScreen*(): bool =
  case consoleModeValue
  of cmUninitialized:
    return false
  of cmSerial:
    discard resetTerminalState()
    return serial.writeString("\r\n")
  of cmFramebuffer:
    return resetTerminalState()

proc consoleClear*(): bool =
  consoleClearScreen()

proc consoleClearLine*(): bool =
  case consoleModeValue
  of cmUninitialized:
    return false
  of cmSerial:
    return serial.writeString("\r")
  of cmFramebuffer:
    eraseCursorAtCurrent()
    let row = consoleLayoutValue.row
    var col = 0'u64
    while col < consoleLayoutValue.cols:
      let blank = defaultCell()
      setCell(col, row, blank)
      drawCell(col, row, blank, false)
      inc col
    consoleLayoutValue.col = 0'u64
    drawCursorAtCurrent()
    return true

proc clampCursorCol(value: uint64): uint64 {.inline.} =
  if consoleLayoutValue.cols == 0'u64:
    return 0'u64
  if value >= consoleLayoutValue.cols: consoleLayoutValue.cols - 1'u64
  else: value

proc clampCursorRow(value: uint64): uint64 {.inline.} =
  if consoleLayoutValue.rows == 0'u64:
    return 0'u64
  if value >= consoleLayoutValue.rows: consoleLayoutValue.rows - 1'u64
  else: value

proc effectiveCursorCol(): uint64 {.inline.} =
  clampCursorCol(consoleLayoutValue.col)

proc effectiveCursorRow(): uint64 {.inline.} =
  clampCursorRow(consoleLayoutValue.row)

proc eraseCellRect(c0, r0, c1, r1: uint64) =
  ## Erase an exclusive cell rectangle with the current background and normal
  ## blank attributes; cursor position is untouched.
  let cols = consoleLayoutValue.cols
  let rows = consoleLayoutValue.rows
  let ac0 = if c0 > cols: cols else: c0
  let ac1 = if c1 > cols: cols else: c1
  let ar0 = if r0 > rows: rows else: r0
  let ar1 = if r1 > rows: rows else: r1
  if ac0 >= ac1 or ar0 >= ar1:
    return
  let blank = blankCell(currentBg)
  var row = ar0
  while row < ar1:
    var col = ac0
    while col < ac1:
      setCell(col, row, blank)
      inc col
    inc row
  discard fillRect(ac0 * uint64(FontWidth), ar0 * uint64(FontHeight),
    (ac1 - ac0) * uint64(FontWidth), (ar1 - ar0) * uint64(FontHeight),
    activeBgRgb())
  row = ar0
  while row < ar1:
    if normalizeRow(row):
      redrawRow(row)
    inc row

proc detachWideAt(col, row: uint64) =
  let cols = consoleLayoutValue.cols
  let rows = consoleLayoutValue.rows
  if col >= cols or row >= rows:
    return
  let cell = cellAt(col, row)
  if cell.width == 0'u8:
    if col > 0'u64 and cellAt(col - 1'u64, row).width == 2'u8:
      setCell(col - 1'u64, row, blankCell(currentBg))
  elif cell.width == 2'u8:
    if col + 1'u64 < cols and cellAt(col + 1'u64, row).width == 0'u8:
      setCell(col + 1'u64, row, blankCell(currentBg))

proc writeScalarCell(col, row: uint64, cp: uint32, cellWidth: uint8) =
  let cols = consoleLayoutValue.cols
  let width =
    if cellWidth == 2'u8 and col + 1'u64 < cols: 2'u8
    else: 1'u8
  let oldFirst = cellAt(col, row)
  var oldSecond = defaultCell()
  if width == 2'u8:
    oldSecond = cellAt(col + 1'u64, row)
  let special = width != 1'u8 or oldFirst.width != 1'u8 or
    (width == 2'u8 and oldSecond.width != 1'u8) or
    cp < uint32(FontFirst) or cp > uint32(FontLast)
  detachWideAt(col, row)
  if width == 2'u8:
    detachWideAt(col + 1'u64, row)
  let lead = ConsoleCell(cp: cp, width: width, fg: currentFg, bg: currentBg,
    attrs: currentAttrs)
  setCell(col, row, lead)
  if width == 2'u8:
    let continuation = ConsoleCell(cp: cp, width: 0'u8, fg: currentFg,
      bg: currentBg, attrs: currentAttrs)
    setCell(col + 1'u64, row, continuation)
  if special:
    redrawRow(row)
  else:
    drawCell(col, row, lead, false)

proc applyControlChar(ch: char) =
  var cellX = 0'u64
  var cellY = 0'u64
  let op = consolePutCharLayout(consoleLayoutValue, ch, cellX, cellY)
  if op == coScroll:
    consoleScrollScreen()

proc applyScalarPrint(cp: uint32) =
  let width = uint64(utf8CellWidth(cp))
  if width == 0'u64:
    return
  var cellX = 0'u64
  var cellY = 0'u64
  let op = consolePutScalarLayout(consoleLayoutValue, cp, cellX, cellY)
  let cellWidth = if width >= 2'u64: 2'u8 else: 1'u8
  case op
  of coNone:
    discard
  of coScroll:
    consoleScrollScreen()
  of coScrollThenDraw:
    consoleScrollScreen()
    writeScalarCell(cellX, cellY, cp, cellWidth)
  of coDraw:
    writeScalarCell(cellX, cellY, cp, cellWidth)

proc applySgr(input: AnsiAction) =
  template applyOneParam(value: uint32) =
    let p = int(value)
    if p == 0:
      currentFg = ConsoleDefaultFg
      currentBg = ConsoleDefaultBg
      currentAttrs = 0'u8
    elif p == 1:
      currentAttrs = currentAttrs or ConsoleAttrBold
    elif p == 22:
      currentAttrs = currentAttrs and (0xFF'u8 xor ConsoleAttrBold)
    elif p == 7:
      currentAttrs = currentAttrs or ConsoleAttrReverse
    elif p == 27:
      currentAttrs = currentAttrs and (0xFF'u8 xor ConsoleAttrReverse)
    elif p >= 30 and p <= 37:
      currentFg = uint8(p - 30)
    elif p >= 90 and p <= 97:
      currentFg = uint8(p - 90 + 8)
    elif p == 39:
      currentFg = ConsoleDefaultFg
    elif p >= 40 and p <= 47:
      currentBg = uint8(p - 40)
    elif p >= 100 and p <= 107:
      currentBg = uint8(p - 100 + 8)
    elif p == 49:
      currentBg = ConsoleDefaultBg
    # Other SGR parameters are accepted and ignored.

  if input.paramCount == 0:
    applyOneParam(0'u32)
  else:
    for i in 0 ..< input.paramCount:
      applyOneParam(input.params[i])

proc appendResponseByte(buf: var array[64, uint8], pos: var uint64,
    value: uint8) =
  if pos < uint64(buf.len):
    buf[int(pos)] = value
    pos = pos + 1'u64

proc appendResponseLiteral(buf: var array[64, uint8], pos: var uint64,
    s: static string) =
  for i in 0 ..< s.len:
    appendResponseByte(buf, pos, uint8(ord(s[i])))

proc appendResponseDec(buf: var array[64, uint8], pos: var uint64,
    value: uint64) =
  var digits: array[20, uint8]
  var count = 0
  var x = value
  if x == 0'u64:
    appendResponseByte(buf, pos, uint8(ord('0')))
    return
  while x > 0'u64:
    digits[count] = uint8(ord('0') + int(x mod 10'u64))
    inc count
    x = x div 10'u64
  while count > 0:
    dec count
    appendResponseByte(buf, pos, digits[count])

proc sendResponse(kind: AnsiActionKind) =
  if responseHook.isNil:
    return
  var buf: array[64, uint8]
  var pos = 0'u64
  case kind
  of aaQueryStatus:
    appendResponseLiteral(buf, pos, "\x1b[0n")
  of aaQueryCursor:
    appendResponseLiteral(buf, pos, "\x1b[")
    appendResponseDec(buf, pos, effectiveCursorRow() + 1'u64)
    appendResponseByte(buf, pos, uint8(ord(';')))
    appendResponseDec(buf, pos, effectiveCursorCol() + 1'u64)
    appendResponseByte(buf, pos, uint8(ord('R')))
  of aaQueryPrimaryDa:
    appendResponseLiteral(buf, pos, "\x1b[?1;2c")
  of aaQuerySecondaryDa:
    appendResponseLiteral(buf, pos, "\x1b[>1;10;0c")
  else:
    discard
  if pos > 0'u64:
    responseHook(addr buf[0], pos)

proc applyAnsiAction(input: AnsiAction) =
  ## Apply one non-print/control parser action. Cursor erase/redraw is handled
  ## by the caller around this operation.
  case input.kind
  of aaNone, aaPrint, aaControl:
    discard
  of aaCursorUp:
    let n = uint64(ansiCountParam(input, 0))
    let row = effectiveCursorRow()
    consoleLayoutValue.row = if n >= row: 0'u64 else: row - n
    consoleLayoutValue.col = effectiveCursorCol()
  of aaCursorDown:
    let n = uint64(ansiCountParam(input, 0))
    consoleLayoutValue.row = clampCursorRow(effectiveCursorRow() + n)
    consoleLayoutValue.col = effectiveCursorCol()
  of aaCursorForward:
    let n = uint64(ansiCountParam(input, 0))
    consoleLayoutValue.col = clampCursorCol(effectiveCursorCol() + n)
  of aaCursorBack:
    let n = uint64(ansiCountParam(input, 0))
    let col = effectiveCursorCol()
    consoleLayoutValue.col = if n >= col: 0'u64 else: col - n
  of aaCursorNextLine:
    let n = uint64(ansiCountParam(input, 0))
    consoleLayoutValue.row = clampCursorRow(effectiveCursorRow() + n)
    consoleLayoutValue.col = 0'u64
  of aaCursorPrevLine:
    let n = uint64(ansiCountParam(input, 0))
    let row = effectiveCursorRow()
    consoleLayoutValue.row = if n >= row: 0'u64 else: row - n
    consoleLayoutValue.col = 0'u64
  of aaCursorColumn:
    let n = uint64(ansiCoordParam(input, 0))
    consoleLayoutValue.col = clampCursorCol(n - 1'u64)
  of aaCursorRow:
    let n = uint64(ansiCoordParam(input, 0))
    consoleLayoutValue.row = clampCursorRow(n - 1'u64)
  of aaCursorPosition:
    let row = uint64(ansiCoordParam(input, 0))
    let col = uint64(ansiCoordParam(input, 1))
    consoleLayoutValue.row = clampCursorRow(row - 1'u64)
    consoleLayoutValue.col = clampCursorCol(col - 1'u64)
  of aaEraseDisplay:
    let mode = ansiParam(input, 0, 0'u32)
    let col = effectiveCursorCol()
    let row = effectiveCursorRow()
    let cols = consoleLayoutValue.cols
    let rows = consoleLayoutValue.rows
    if mode == 0'u32:
      eraseCellRect(col, row, cols, row + 1'u64)
      if row + 1'u64 < rows:
        eraseCellRect(0'u64, row + 1'u64, cols, rows)
    elif mode == 1'u32:
      if row > 0'u64:
        eraseCellRect(0'u64, 0'u64, cols, row)
      eraseCellRect(0'u64, row, col + 1'u64, row + 1'u64)
    elif mode == 2'u32:
      eraseCellRect(0'u64, 0'u64, cols, rows)
  of aaEraseLine:
    let mode = ansiParam(input, 0, 0'u32)
    let col = effectiveCursorCol()
    let row = effectiveCursorRow()
    let cols = consoleLayoutValue.cols
    if mode == 0'u32:
      eraseCellRect(col, row, cols, row + 1'u64)
    elif mode == 1'u32:
      eraseCellRect(0'u64, row, col + 1'u64, row + 1'u64)
    elif mode == 2'u32:
      eraseCellRect(0'u64, row, cols, row + 1'u64)
  of aaSgr:
    applySgr(input)
  of aaEnterAltScreen:
    if not usingAltScreenValue:
      altReturn.valid = true
      altReturn.saved = SavedCursor(
        valid: true,
        col: effectiveCursorCol(),
        row: effectiveCursorRow(),
        fg: currentFg,
        bg: currentBg,
        attrs: currentAttrs,
        visible: cursorVisibleValue)
      altReturn.marginTop = consoleLayoutValue.marginTop
      altReturn.marginBottom = consoleLayoutValue.marginBottom
      usingAltScreenValue = true
      clearCellGrid(defaultCell())
      consoleLayoutValue.marginTop = 0'u64
      consoleLayoutValue.marginBottom = consoleLayoutValue.rows - 1'u64
      consoleLayoutValue.col = 0'u64
      consoleLayoutValue.row = 0'u64
      if consoleModeValue == cmFramebuffer:
        discard fillScreen(ConsoleBackground)
  of aaLeaveAltScreen:
    if usingAltScreenValue:
      usingAltScreenValue = false
      if altReturn.valid:
        consoleLayoutValue.col = clampCursorCol(altReturn.saved.col)
        consoleLayoutValue.row = clampCursorRow(altReturn.saved.row)
        currentFg = altReturn.saved.fg
        currentBg = altReturn.saved.bg
        currentAttrs = altReturn.saved.attrs
        cursorVisibleValue = altReturn.saved.visible
        consoleLayoutValue.marginTop = altReturn.marginTop
        consoleLayoutValue.marginBottom = altReturn.marginBottom
        altReturn.valid = false
      redrawAllCells()
  of aaSetScrollRegion:
    let rows = consoleLayoutValue.rows
    let top = uint64(ansiCoordParam(input, 0))
    var bottom = uint64(ansiParam(input, 1, uint32(rows)))
    if bottom == 0'u64 or bottom > rows:
      bottom = rows
    if top >= 1'u64 and top <= rows and top < bottom:
      consoleLayoutValue.marginTop = top - 1'u64
      consoleLayoutValue.marginBottom = bottom - 1'u64
      consoleLayoutValue.col = 0'u64
      consoleLayoutValue.row = 0'u64
  of aaInsertChars:
    let n = uint64(ansiCountParam(input, 0))
    let row = effectiveCursorRow()
    let col = effectiveCursorCol()
    let cols = consoleLayoutValue.cols
    let blank = blankCell(currentBg)
    if col < cols and n > 0'u64:
      var c = cols
      while c > col:
        dec c
        if c >= col + n:
          setCell(c, row, cellAt(c - n, row))
        else:
          setCell(c, row, blank)
      discard normalizeRow(row)
      redrawRow(row)
  of aaDeleteChars:
    let n = uint64(ansiCountParam(input, 0))
    let row = effectiveCursorRow()
    let col = effectiveCursorCol()
    let cols = consoleLayoutValue.cols
    let blank = blankCell(currentBg)
    if col < cols and n > 0'u64:
      var c = col
      while c < cols:
        if c + n < cols:
          setCell(c, row, cellAt(c + n, row))
        else:
          setCell(c, row, blank)
        inc c
      discard normalizeRow(row)
      redrawRow(row)
  of aaEraseChars:
    let n = uint64(ansiCountParam(input, 0))
    let row = effectiveCursorRow()
    let col = effectiveCursorCol()
    let cols = consoleLayoutValue.cols
    let blank = blankCell(currentBg)
    if col < cols and n > 0'u64:
      var c = col
      let limit = if n >= cols - col: cols else: col + n
      while c < limit:
        setCell(c, row, blank)
        inc c
      discard normalizeRow(row)
      redrawRow(row)
  of aaInsertLines:
    let n = uint64(ansiCountParam(input, 0))
    let row = effectiveCursorRow()
    let top = consoleLayoutValue.marginTop
    let bottom = consoleLayoutValue.marginBottom
    if row >= top and row <= bottom and n > 0'u64:
      scrollRegionCellsDown(row, bottom, n, blankCell(currentBg))
      redrawRegion(row, bottom)
  of aaDeleteLines:
    let n = uint64(ansiCountParam(input, 0))
    let row = effectiveCursorRow()
    let top = consoleLayoutValue.marginTop
    let bottom = consoleLayoutValue.marginBottom
    if row >= top and row <= bottom and n > 0'u64:
      scrollRegionCellsUp(row, bottom, n, blankCell(currentBg))
      redrawRegion(row, bottom)
  of aaScrollUp:
    let n = uint64(ansiCountParam(input, 0))
    let top = consoleLayoutValue.marginTop
    let bottom = consoleLayoutValue.marginBottom
    if n > 0'u64:
      scrollRegionCellsUp(top, bottom, n, blankCell(currentBg))
      redrawRegion(top, bottom)
  of aaScrollDown:
    let n = uint64(ansiCountParam(input, 0))
    let top = consoleLayoutValue.marginTop
    let bottom = consoleLayoutValue.marginBottom
    if n > 0'u64:
      scrollRegionCellsDown(top, bottom, n, blankCell(currentBg))
      redrawRegion(top, bottom)
  of aaSaveCursor:
    savedCursor = SavedCursor(
      valid: true,
      col: effectiveCursorCol(),
      row: effectiveCursorRow(),
      fg: currentFg,
      bg: currentBg,
      attrs: currentAttrs,
      visible: cursorVisibleValue)
  of aaRestoreCursor:
    if savedCursor.valid:
      consoleLayoutValue.col = clampCursorCol(savedCursor.col)
      consoleLayoutValue.row = clampCursorRow(savedCursor.row)
      currentFg = savedCursor.fg
      currentBg = savedCursor.bg
      currentAttrs = savedCursor.attrs
      cursorVisibleValue = savedCursor.visible
  of aaShowCursor:
    cursorVisibleValue = true
  of aaHideCursor:
    cursorVisibleValue = false
  of aaQueryStatus, aaQueryCursor, aaQueryPrimaryDa, aaQuerySecondaryDa:
    sendResponse(input.kind)
  of aaEnableBracketedPaste:
    inputModes.bracketedPaste = true
  of aaDisableBracketedPaste:
    inputModes.bracketedPaste = false
  of aaEnableMouseNormal:
    inputModes.mouseMode = mmNormal
  of aaDisableMouseNormal:
    if inputModes.mouseMode == mmNormal:
      inputModes.mouseMode = mmOff
  of aaEnableMouseButton:
    inputModes.mouseMode = mmButton
  of aaDisableMouseButton:
    if inputModes.mouseMode == mmButton:
      inputModes.mouseMode = mmOff
  of aaEnableMouseAny:
    inputModes.mouseMode = mmAny
  of aaDisableMouseAny:
    if inputModes.mouseMode == mmAny:
      inputModes.mouseMode = mmOff
  of aaEnableMouseSgr:
    inputModes.mouseSgr = true
  of aaDisableMouseSgr:
    inputModes.mouseSgr = false
  of aaReset:
    discard resetTerminalState()

proc applyAnsiByte(b: uint8): bool =
  let action = ansiFeed(ansiParser, b)
  if action.kind == aaNone:
    return true
  eraseCursorAtCurrent()
  if action.kind == aaPrint:
    applyScalarPrint(uint32(ord(action.ch)))
  elif action.kind == aaControl:
    applyControlChar(action.ch)
  else:
    applyAnsiAction(action)
  drawCursorAtCurrent()
  true

proc consoleWriteChar*(ch: char): bool =
  case consoleModeValue
  of cmUninitialized:
    return false
  of cmSerial:
    return serial.writeByte(uint8(ch))
  of cmFramebuffer:
    let current = uint8(ch)
    while true:
      if byteDecoder.remaining > 0'u8 or
          (ansiParser.state == astGround and current >= 0x80'u8):
        let step = utf8Feed(byteDecoder, current)
        if step.status == usNeedMore:
          return true
        if step.status == usScalar:
          if utf8CellWidth(step.codepoint) != 0'u8:
            eraseCursorAtCurrent()
            applyScalarPrint(step.codepoint)
            drawCursorAtCurrent()
          return true
        # Invalid or truncated sequence: draw replacement, then replay a
        # non-continuation byte in ground state when requested.
        eraseCursorAtCurrent()
        applyScalarPrint(Utf8Replacement)
        drawCursorAtCurrent()
        if not step.reprocess:
          return true
      else:
        return applyAnsiByte(current)

proc consoleWriteString*(s: string): bool =
  case consoleModeValue
  of cmUninitialized:
    return false
  of cmSerial:
    return serial.writeString(s)
  of cmFramebuffer:
    for i in 0 ..< s.len:
      if not consoleWriteChar(s[i]):
        return false
    return true

proc consoleWriteTerminalChar*(ch: char): bool =
  ## User-facing terminal sink: render/parse on the framebuffer when present
  ## and mirror the original byte stream to COM1 exactly once. Escape bytes
  ## are passed to COM1 verbatim for a real serial terminal to interpret.
  case consoleModeValue
  of cmUninitialized, cmSerial:
    return serial.writeByte(uint8(ch))
  of cmFramebuffer:
    let fbOk = consoleWriteChar(ch)
    let serOk = serial.writeByte(uint8(ch))
    return fbOk and serOk

proc consoleWriteTerminalString*(s: string): bool =
  for i in 0 ..< s.len:
    if not consoleWriteTerminalChar(s[i]):
      return false
  true
