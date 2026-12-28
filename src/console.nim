## Bounded bitmap-font text console over the framebuffer with serial fallback.
##
## Rendering is static, allocation-free, and meant to be called from task
## context only. The layout/cursor arithmetic is factored into a pure object so
## self-tests can drive wrap, tab, newline, backspace, and scroll transitions
## without touching the framebuffer. A bounded cell shadow lets the terminal
## draw an inverse-video cursor and erase/overwrite cells without stale pixels.

import ./framebuffer
import ./font8x16
import ./serial

const
  ConsoleForeground* = 0x00FFFFFF'u32
  ConsoleBackground* = 0x00000000'u32
  ConsoleTabWidth* = 8'u64
  MaxConsoleCols* = 320
  MaxConsoleRows* = 128
  MaxConsoleCells = MaxConsoleCols * MaxConsoleRows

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

proc consoleLayoutInit*(cols, rows: uint64): ConsoleLayout =
  result.cols = if cols == 0'u64: 1'u64 else: cols
  result.rows = if rows == 0'u64: 1'u64 else: rows
  result.col = 0'u64
  result.row = 0'u64
  result.scrolls = 0'u64

proc consolePutCharLayout*(layout: var ConsoleLayout, ch: char,
                           outX, outY: var uint64): ConsoleOp =
  ## Advance the pure cursor/layout state for one character. `outX`/`outY`
  ## identify the glyph cell when the result is `coDraw` or
  ## `coScrollThenDraw`; scrolling is required before drawing in the latter.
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
  consoleForegroundValue = ConsoleForeground
  consoleBackgroundValue = ConsoleBackground
  consoleCells: array[MaxConsoleCells, char]

proc cellIndex(col, row: uint64): int {.inline.} =
  int(row * consoleLayoutValue.cols + col)

proc cellCharAt(col, row: uint64): char {.inline.} =
  if col >= consoleLayoutValue.cols or row >= consoleLayoutValue.rows:
    return ' '
  consoleCells[cellIndex(col, row)]

proc setCellChar(col, row: uint64, ch: char) {.inline.} =
  if col < consoleLayoutValue.cols and row < consoleLayoutValue.rows:
    consoleCells[cellIndex(col, row)] = ch

proc clearCellGrid() =
  let count = int(consoleLayoutValue.cols * consoleLayoutValue.rows)
  for i in 0 ..< count:
    if i < MaxConsoleCells:
      consoleCells[i] = ' '

proc shiftCellGrid() =
  let cols = int(consoleLayoutValue.cols)
  let rows = int(consoleLayoutValue.rows)
  if cols <= 0 or rows <= 0:
    return
  for row in 0 ..< rows - 1:
    for col in 0 ..< cols:
      consoleCells[row * cols + col] = consoleCells[(row + 1) * cols + col]
  let last = (rows - 1) * cols
  for col in 0 ..< cols:
    consoleCells[last + col] = ' '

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

proc drawGlyphCell(col, row: uint64, ch: char) =
  drawGlyphCellStyled(col, row, ch, consoleForegroundValue,
    consoleBackgroundValue)

proc drawCursorAtCurrent() =
  if consoleModeValue != cmFramebuffer:
    return
  if consoleLayoutValue.col >= consoleLayoutValue.cols or
      consoleLayoutValue.row >= consoleLayoutValue.rows:
    return
  let ch = cellCharAt(consoleLayoutValue.col, consoleLayoutValue.row)
  drawGlyphCellStyled(consoleLayoutValue.col, consoleLayoutValue.row, ch,
    consoleBackgroundValue, consoleForegroundValue)

proc eraseCursorAtCurrent() =
  if consoleModeValue != cmFramebuffer:
    return
  if consoleLayoutValue.col >= consoleLayoutValue.cols or
      consoleLayoutValue.row >= consoleLayoutValue.rows:
    return
  let ch = cellCharAt(consoleLayoutValue.col, consoleLayoutValue.row)
  drawGlyphCell(consoleLayoutValue.col, consoleLayoutValue.row, ch)

proc consoleScrollScreen() =
  shiftCellGrid()
  discard scrollUpPixels(uint64(FontHeight), consoleBackgroundValue)

proc clampCols(cols: uint64): uint64 =
  if cols > uint64(MaxConsoleCols): uint64(MaxConsoleCols) else: cols

proc clampRows(rows: uint64): uint64 =
  if rows > uint64(MaxConsoleRows): uint64(MaxConsoleRows) else: rows

proc consoleInitSerialFallback*(): ConsoleMode =
  ## Explicit serial-only console selection, also used to verify fallback.
  consoleModeValue = cmSerial
  cmSerial

proc consoleInit*(): ConsoleMode =
  if not framebufferInitialized():
    if framebufferInit() != fbOk:
      consoleModeValue = cmSerial
      return cmSerial
  let info = framebufferInfo()
  consoleLayoutValue = consoleLayoutInit(
    clampCols(info.width div uint64(FontWidth)),
    clampRows(info.height div uint64(FontHeight)))
  consoleForegroundValue = ConsoleForeground
  consoleBackgroundValue = ConsoleBackground
  clearCellGrid()
  discard fillScreen(consoleBackgroundValue)
  consoleModeValue = cmFramebuffer
  drawCursorAtCurrent()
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
    return serial.writeString("\r\n")
  of cmFramebuffer:
    let info = framebufferInfo()
    consoleLayoutValue = consoleLayoutInit(
      clampCols(info.width div uint64(FontWidth)),
      clampRows(info.height div uint64(FontHeight)))
    clearCellGrid()
    let ok = fillScreen(consoleBackgroundValue)
    drawCursorAtCurrent()
    return ok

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
      setCellChar(col, row, ' ')
      drawGlyphCell(col, row, ' ')
      inc col
    consoleLayoutValue.col = 0'u64
    drawCursorAtCurrent()
    return true

proc consoleWriteChar*(ch: char): bool =
  case consoleModeValue
  of cmUninitialized:
    return false
  of cmSerial:
    return serial.writeByte(uint8(ch))
  of cmFramebuffer:
    eraseCursorAtCurrent()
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
      setCellChar(cellX, cellY, ch)
      drawGlyphCell(cellX, cellY, ch)
    of coDraw:
      setCellChar(cellX, cellY, ch)
      drawGlyphCell(cellX, cellY, ch)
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
  ## User-facing terminal sink: render to the framebuffer when present and
  ## mirror the byte stream to COM1 exactly once. Falls back to serial when the
  ## framebuffer was unavailable or the console has not been initialized.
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
