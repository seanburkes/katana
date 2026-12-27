## Bounded bitmap-font text console over the framebuffer with serial fallback.
##
## Rendering is static, allocation-free, and meant to be called from task
## context only. The layout/cursor arithmetic is factored into a pure object
## so self-tests can drive wrap, tab, newline, and scroll transitions without
## touching the framebuffer.

import ./framebuffer
import ./font8x16
import ./serial

const
  ConsoleForeground* = 0x00FFFFFF'u32
  ConsoleBackground* = 0x00000000'u32
  ConsoleTabWidth* = 8'u64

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

proc drawGlyphCell(col, row: uint64, ch: char) =
  let baseX = col * FontWidth
  let baseY = row * FontHeight
  var gy = 0
  while gy < FontHeight:
    let bits = glyphRow(ch, gy)
    var gx = 0
    while gx < FontWidth:
      let color =
        if (bits and (1'u8 shl (7 - gx))) != 0'u8:
          consoleForegroundValue
        else:
          consoleBackgroundValue
      discard putPixel(baseX + uint64(gx), baseY + uint64(gy), color)
      inc gx
    inc gy

proc consoleScrollScreen() =
  discard scrollUpPixels(uint64(FontHeight),
    consoleBackgroundValue)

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
    info.width div uint64(FontWidth),
    info.height div uint64(FontHeight))
  consoleForegroundValue = ConsoleForeground
  consoleBackgroundValue = ConsoleBackground
  discard fillScreen(consoleBackgroundValue)
  consoleModeValue = cmFramebuffer
  cmFramebuffer

proc consoleMode*(): ConsoleMode {.inline.} =
  consoleModeValue

proc consoleLayout*(): ConsoleLayout {.inline.} =
  consoleLayoutValue

proc consoleClear*(): bool =
  case consoleModeValue
  of cmUninitialized:
    return false
  of cmSerial:
    return serial.writeString("\r\n")
  of cmFramebuffer:
    let info = framebufferInfo()
    consoleLayoutValue = consoleLayoutInit(
      info.width div uint64(FontWidth),
      info.height div uint64(FontHeight))
    return fillScreen(consoleBackgroundValue)

proc consoleWriteChar*(ch: char): bool =
  case consoleModeValue
  of cmUninitialized:
    return false
  of cmSerial:
    return serial.writeByte(uint8(ch))
  of cmFramebuffer:
    var cellX = 0'u64
    var cellY = 0'u64
    let op = consolePutCharLayout(consoleLayoutValue, ch, cellX, cellY)
    case op
    of coNone:
      return true
    of coScroll:
      consoleScrollScreen()
      return true
    of coScrollThenDraw:
      consoleScrollScreen()
      drawGlyphCell(cellX, cellY, ch)
      return true
    of coDraw:
      drawGlyphCell(cellX, cellY, ch)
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
