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

  ConsoleOp* = enum
    coNone
    coDraw
    coScrollThenDraw
    coScroll

  ConsoleCell = object
    ch: char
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

proc consolePutCharLayout*(layout: var ConsoleLayout, ch: char,
                           outX, outY: var uint64): ConsoleOp =
  ## Advance the pure layout state for one printable/control character.
  outX = 0'u64
  outY = 0'u64
  if ch == '\n':
    layout.col = 0'u64
    inc layout.row
    if layout.row >= layout.rows:
      layout.row = layout.rows - 1'u64
      inc layout.scrolls
      return coScroll
    return coNone
  if ch == '\r':
    layout.col = 0'u64
    return coNone
  if ch == '\t':
    let nextCol = ((layout.col div ConsoleTabWidth) + 1'u64) * ConsoleTabWidth
    if nextCol >= layout.cols:
      layout.col = 0'u64
      inc layout.row
      if layout.row >= layout.rows:
        layout.row = layout.rows - 1'u64
        inc layout.scrolls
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

  var needScroll = false
  if layout.col >= layout.cols:
    layout.col = 0'u64
    inc layout.row
    if layout.row >= layout.rows:
      layout.row = layout.rows - 1'u64
      inc layout.scrolls
      needScroll = true
  outX = layout.col
  outY = layout.row
  inc layout.col
  if needScroll:
    coScrollThenDraw
  else:
    coDraw

var
  consoleModeValue = cmUninitialized
  consoleLayoutValue: ConsoleLayout
  consoleCells: array[MaxConsoleCells, ConsoleCell]
  ansiParser: AnsiParser
  currentFg: uint8 = ConsoleDefaultFg
  currentBg: uint8 = ConsoleDefaultBg
  currentAttrs: uint8 = 0'u8
  cursorVisibleValue = true
  savedCursor: SavedCursor

proc defaultCell(): ConsoleCell {.inline.} =
  ConsoleCell(ch: ' ', fg: ConsoleDefaultFg, bg: ConsoleDefaultBg, attrs: 0'u8)

proc blankCell(bg: uint8): ConsoleCell {.inline.} =
  ConsoleCell(ch: ' ', fg: ConsoleDefaultFg, bg: bg, attrs: 0'u8)

proc cellIndex(col, row: uint64): int {.inline.} =
  int(row * consoleLayoutValue.cols + col)

proc cellAt(col, row: uint64): ConsoleCell {.inline.} =
  if col >= consoleLayoutValue.cols or row >= consoleLayoutValue.rows:
    return defaultCell()
  consoleCells[cellIndex(col, row)]

proc setCell(col, row: uint64, cell: ConsoleCell) {.inline.} =
  if col < consoleLayoutValue.cols and row < consoleLayoutValue.rows:
    consoleCells[cellIndex(col, row)] = cell

proc clearCellGrid(cell: ConsoleCell) =
  let count = int(consoleLayoutValue.cols * consoleLayoutValue.rows)
  for i in 0 ..< count:
    if i < MaxConsoleCells:
      consoleCells[i] = cell

proc shiftCellGrid() =
  let cols = int(consoleLayoutValue.cols)
  let rows = int(consoleLayoutValue.rows)
  if cols <= 0 or rows <= 0:
    return
  for row in 0 ..< rows - 1:
    for col in 0 ..< cols:
      consoleCells[row * cols + col] = consoleCells[(row + 1) * cols + col]
  let last = (rows - 1) * cols
  let blank = blankCell(currentBg)
  for col in 0 ..< cols:
    consoleCells[last + col] = blank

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

proc drawCell(col, row: uint64, cell: ConsoleCell, invert: bool) =
  var fgRgb = 0'u32
  var bgRgb = 0'u32
  cellEffectiveColors(cell, invert, fgRgb, bgRgb)
  drawGlyphCellStyled(col, row, cell.ch, fgRgb, bgRgb)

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

proc consoleScrollScreen() =
  shiftCellGrid()
  discard scrollUpPixels(uint64(FontHeight), activeBgRgb())

proc clampCols(cols: uint64): uint64 =
  if cols > uint64(MaxConsoleCols): uint64(MaxConsoleCols) else: cols

proc clampRows(rows: uint64): uint64 =
  if rows > uint64(MaxConsoleRows): uint64(MaxConsoleRows) else: rows

proc resetTerminalState(): bool =
  ## Reset parser, SGR/attributes, cursor visibility, saved cursor, grid, and
  ## layout to the default black/white terminal state.
  ansiReset(ansiParser)
  currentFg = ConsoleDefaultFg
  currentBg = ConsoleDefaultBg
  currentAttrs = 0'u8
  cursorVisibleValue = true
  savedCursor = SavedCursor()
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

proc applyPrintOrControl(ch: char, isPrint: bool) =
  var cellX = 0'u64
  var cellY = 0'u64
  let op = consolePutCharLayout(consoleLayoutValue, ch, cellX, cellY)
  case op
  of coNone:
    discard
  of coScroll:
    consoleScrollScreen()
  of coScrollThenDraw:
    consoleScrollScreen()
    if isPrint:
      let cell = ConsoleCell(ch: ch, fg: currentFg, bg: currentBg,
        attrs: currentAttrs)
      setCell(cellX, cellY, cell)
      drawCell(cellX, cellY, cell, false)
  of coDraw:
    if isPrint:
      let cell = ConsoleCell(ch: ch, fg: currentFg, bg: currentBg,
        attrs: currentAttrs)
      setCell(cellX, cellY, cell)
      drawCell(cellX, cellY, cell, false)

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
  of aaReset:
    discard resetTerminalState()

proc consoleWriteChar*(ch: char): bool =
  case consoleModeValue
  of cmUninitialized:
    return false
  of cmSerial:
    return serial.writeByte(uint8(ch))
  of cmFramebuffer:
    let action = ansiFeed(ansiParser, uint8(ch))
    if action.kind == aaNone:
      return true
    eraseCursorAtCurrent()
    if action.kind == aaPrint:
      applyPrintOrControl(action.ch, true)
    elif action.kind == aaControl:
      applyPrintOrControl(action.ch, false)
    else:
      applyAnsiAction(action)
    drawCursorAtCurrent()
    return true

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
