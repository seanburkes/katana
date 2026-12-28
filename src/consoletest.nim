## Self-tests for the bounded VA allocator, PAT/WC page flags, framebuffer
## write-combining mapping, and bitmap-font console.

import ./serial
import ./address
import ./va
import ./paging
import ./framebuffer
import ./console
import ./font8x16

const
  KatanaConsoleTest {.intdefine.} = -1

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc consoleTestFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: CONSOLE FAIL: ")
  discard serial.writeString(reason)
  discard serial.writeString("\n")
  katanaHalt()

proc require(cond: bool, reason: string) =
  if not cond:
    consoleTestFail(reason)

proc writeDec(value: uint64) =
  var digits: array[20, uint8]
  var count = 0
  var x = value
  if x == 0'u64:
    discard serial.writeByte(uint8(ord('0')))
    return
  while x > 0'u64:
    digits[count] = uint8(ord('0') + int(x mod 10'u64))
    inc count
    x = x div 10'u64
  while count > 0:
    dec count
    discard serial.writeByte(digits[count])

proc writeHex(value: uint64, digits: int) =
  const HexDigits = "0123456789abcdef"
  discard serial.writeString("0x")
  var i = digits - 1
  while i >= 0:
    let nibble = int((value shr (i * 4)) and 0xF'u64)
    discard serial.writeByte(uint8(ord(HexDigits[nibble])))
    dec i

proc checkModel() =
  const ArenaBase = 0x0000004000000000'u64
  const LiminePat = 0x0000010500070406'u64

  require(patLayoutMatchesLimine(LiminePat), "expected PAT layout rejected")
  require(patEntry(LiminePat, 0) == 0x06'u8, "PAT0 is not WB")
  require(patEntry(LiminePat, 2) == 0x07'u8, "PAT2 is not UC-")
  require(patEntry(LiminePat, 5) == 0x01'u8, "PAT5 is not WC")
  require(not patLayoutMatchesLimine(LiminePat and not (0xFF'u64 shl 40)),
    "PAT layout with missing WC accepted")
  require(not patLayoutMatchesLimine(LiminePat and not (0xFF'u64 shl 16)),
    "PAT layout with non-UC- entry accepted")
  require(leafCacheFlags(cpWriteBack) == 0'u64, "WB leaf cache flags wrong")
  require(leafCacheFlags(cpUncacheable) == FlagPcd, "UC leaf cache flags wrong")
  require(leafCacheFlags(cpWriteCombining) == (FlagPat or FlagPwt),
    "WC leaf cache flags wrong")

  var a: VaAllocator
  vaAllocatorInit(a, ArenaBase, 0x20000'u64)
  var w1, w2, w3, w4: VaWindow
  require(vaAllocIn(a, 0'u64, PageSize, w1) == vaInvalidRequest,
    "zero-size VA allocation accepted")
  require(vaAllocIn(a, PageSize + 1'u64, PageSize, w1) == vaInvalidRequest,
    "unaligned VA size accepted")
  require(vaAllocIn(a, PageSize, PageSize div 2'u64, w1) == vaInvalidRequest,
    "undersized VA alignment accepted")
  require(vaAllocIn(a, PageSize, PageSize * 3'u64, w1) == vaInvalidRequest,
    "non-power-of-two VA alignment accepted")
  require(vaAllocIn(a, 0x40000'u64, PageSize, w1) == vaOutOfMemory,
    "oversized VA allocation accepted")

  require(vaAllocIn(a, PageSize, PageSize, w1) == vaOk, "first VA alloc failed")
  require(w1.base == ArenaBase, "first VA allocation not at arena base")
  require(vaAllocIn(a, 2'u64 * PageSize, PageSize, w2) == vaOk,
    "second VA alloc failed")
  require(w2.base == ArenaBase + PageSize, "second VA allocation not adjacent")
  require(vaAllocIn(a, PageSize, 4'u64 * PageSize, w3) == vaOk,
    "aligned VA alloc failed")
  require(w3.base == ArenaBase + 4'u64 * PageSize,
    "aligned VA allocation not aligned/placed correctly")
  require(vaReleaseIn(a, w2) == vaOk, "VA release failed")
  require(vaAllocIn(a, PageSize, PageSize, w4) == vaOk,
    "VA gap reuse allocation failed")
  require(w4.base == ArenaBase + PageSize, "VA gap was not reused")
  require(vaReleaseIn(a, w2) == vaStaleHandle, "double VA release accepted")
  require(vaReleaseIn(a, w1) == vaOk, "VA release w1 failed")
  require(vaReleaseIn(a, w1) == vaStaleHandle, "stale VA release accepted")
  require(vaReleaseIn(a, w4) == vaOk, "VA release w4 failed")
  require(vaReleaseIn(a, w3) == vaOk, "VA release w3 failed")

  var full: VaAllocator
  vaAllocatorInit(full, ArenaBase, uint64(MaxVaWindows) * PageSize)
  var windows: array[MaxVaWindows, VaWindow]
  for i in 0 ..< MaxVaWindows:
    require(vaAllocIn(full, PageSize, PageSize, windows[i]) == vaOk,
      "VA slot exhaustion happened too early")
  var extra: VaWindow
  require(vaAllocIn(full, PageSize, PageSize, extra) == vaOutOfMemory,
    "VA allocation beyond slot table accepted")
  require(vaReleaseIn(full, windows[5]) == vaOk, "VA slot release failed")
  require(vaAllocIn(full, PageSize, PageSize, extra) == vaOk,
    "released VA slot not reused")
  require(extra.base == windows[5].base and
    extra.generation != windows[5].generation,
    "reused VA window generation did not advance")
  require(vaReleaseIn(full, windows[5]) == vaStaleHandle,
    "stale handle released a reused VA window")
  require(vaWindowActiveIn(full, extra), "reused VA window not active")
  require(vaReleaseIn(full, extra) == vaOk, "reused VA window release failed")

  var layout = consoleLayoutInit(4'u64, 2'u64)
  var x, y: uint64
  const ModelText = "ABCDEFGHI"
  for i in 0 ..< 8:
    let op = consolePutCharLayout(layout, ModelText[i], x, y)
    require(op == coDraw, "model expected draw op")
    require(x == uint64(i mod 4) and y == uint64(i div 4),
      "model draw cell position wrong")
  require(consolePutCharLayout(layout, 'I', x, y) == coScrollThenDraw and
    x == 0'u64 and y == 1'u64 and layout.scrolls == 1'u64,
    "model wrap/scroll transition wrong")
  require(consolePutCharLayout(layout, '\n', x, y) == coScroll and
    layout.col == 0'u64 and layout.row == 1'u64 and layout.scrolls == 2'u64,
    "model newline scroll transition wrong")
  require(consolePutCharLayout(layout, '\t', x, y) == coScroll and
    layout.col == 0'u64 and layout.scrolls == 3'u64,
    "model tab wrap scroll transition wrong")
  require(consolePutCharLayout(layout, '\r', x, y) == coNone and
    layout.col == 0'u64, "model carriage return wrong")
  require(consolePutCharLayout(layout, char(1), x, y) == coNone,
    "model control character accepted")

  var wide = consoleLayoutInit(16'u64, 2'u64)
  require(consolePutCharLayout(wide, 'A', x, y) == coDraw and x == 0'u64,
    "model wide draw failed")
  require(consolePutCharLayout(wide, '\t', x, y) == coNone and
    wide.col == 8'u64, "model tab advance wrong")

  var bs = consoleLayoutInit(4'u64, 2'u64)
  require(consolePutCharLayout(bs, 'A', x, y) == coDraw and bs.col == 1'u64,
    "backspace model setup failed")
  require(consolePutCharLayout(bs, 'B', x, y) == coDraw and bs.col == 2'u64,
    "backspace model second char failed")
  require(consolePutCharLayout(bs, '\b', x, y) == coNone and bs.col == 1'u64,
    "backspace model did not move left")
  require(consolePutCharLayout(bs, char(127), x, y) == coNone and
      bs.col == 0'u64 and bs.row == 0'u64,
    "DEL/backspace model did not clamp at line start")
  require(consolePutCharLayout(bs, '\b', x, y) == coNone and bs.col == 0'u64,
    "backspace at column zero wrapped or failed")

  discard serial.writeString("CONSOLE: model ok\n")

proc checkGlyphCell(col, row: uint64, ch: char) =
  let fg = encodePixel(ConsoleForeground)
  let bg = encodePixel(ConsoleBackground)
  var gy = 0
  while gy < FontHeight:
    let bits = glyphRow(ch, gy)
    var gx = 0
    while gx < FontWidth:
      var raw = 0'u32
      let px = col * uint64(FontWidth) + uint64(gx)
      let py = row * uint64(FontHeight) + uint64(gy)
      require(readPixel(px, py, raw), "console glyph pixel read failed")
      let expected =
        if (bits and (1'u8 shl (7 - gx))) != 0'u8: fg
        else: bg
      if raw != expected:
        consoleTestFail("console glyph pixel mismatch")
      inc gx
    inc gy

proc checkCursorCell(col, row: uint64, ch: char) =
  let fg = encodePixel(ConsoleForeground)
  let bg = encodePixel(ConsoleBackground)
  var gy = 0
  while gy < FontHeight:
    let bits = glyphRow(ch, gy)
    var gx = 0
    while gx < FontWidth:
      var raw = 0'u32
      let px = col * uint64(FontWidth) + uint64(gx)
      let py = row * uint64(FontHeight) + uint64(gy)
      require(readPixel(px, py, raw), "cursor pixel read failed")
      let expected =
        if (bits and (1'u8 shl (7 - gx))) != 0'u8: bg
        else: fg
      if raw != expected:
        consoleTestFail("cursor pixel mismatch")
      inc gx
    inc gy

proc checkFramebufferConsole() =
  require(framebufferInit() == fbOk, "framebuffer init failed")
  let info = framebufferInfo()
  var mappedPa, mappedFlags: uint64
  require(lookupPage(info.baseVa, mappedPa, mappedFlags),
    "framebuffer VA is not mapped")
  require(mappedPa == info.physicalBase, "framebuffer map physical mismatch")
  let expectedCache = leafCacheFlags(cpWriteCombining)
  require((mappedFlags and (FlagPat or FlagPcd or FlagPwt)) == expectedCache,
    "framebuffer PTE does not decode as write-combining")
  let pat = currentPatValue()
  require(patLayoutMatchesLimine(pat), "live PAT layout mismatch")

  discard serial.writeString("CONSOLE: pat=")
  writeHex(pat, 16)
  discard serial.writeString(" wc=")
  writeHex(expectedCache, 4)
  discard serial.writeString(" va=")
  writeHex(info.baseVa, 16)
  discard serial.writeString("\n")

  require(consoleInit() == cmFramebuffer, "console did not select framebuffer")
  require(consoleWriteString("KATANA"), "console write failed")
  for i in 0 ..< 6:
    checkGlyphCell(uint64(i), 0'u64, "KATANA"[i])

  let initial = consoleLayout()
  let cols = initial.cols
  let rows = initial.rows
  require(cols >= 8'u64 and rows >= 4'u64, "framebuffer too small for console")
  discard serial.writeString("CONSOLE: cols=")
  writeDec(cols)
  discard serial.writeString(" rows=")
  writeDec(rows)
  discard serial.writeString("\n")

  require(consoleClear(), "console clear failed")
  for i in 0 ..< cols:
    require(consoleWriteChar('#'), "console row fill failed")
  checkGlyphCell(cols - 1'u64, 0'u64, '#')
  require(consoleWriteChar('W'), "console wrap write failed")
  checkGlyphCell(0'u64, 1'u64, 'W')

  require(consoleClear(), "console clear before scroll failed")
  require(consoleWriteString("A\nB"), "console scroll setup write failed")
  checkGlyphCell(0'u64, 1'u64, 'B')
  var i = 0'u64
  while i < rows - 1'u64:
    require(consoleWriteChar('\n'), "console scroll newline failed")
    inc i
  checkGlyphCell(0'u64, 0'u64, 'B')
  let afterScroll = consoleLayout()
  require(afterScroll.scrolls == 1'u64, "console scroll count wrong")

  require(consoleClearScreen(), "console clear screen failed")
  checkCursorCell(0'u64, 0'u64, ' ')
  require(consoleWriteString("AB"), "console cursor setup write failed")
  checkGlyphCell(0'u64, 0'u64, 'A')
  checkGlyphCell(1'u64, 0'u64, 'B')
  checkCursorCell(2'u64, 0'u64, ' ')
  require(consoleWriteChar('\b'), "console backspace failed")
  checkGlyphCell(2'u64, 0'u64, ' ')
  checkCursorCell(1'u64, 0'u64, 'B')
  require(consoleWriteChar(' '), "console backspace erase failed")
  checkGlyphCell(1'u64, 0'u64, ' ')
  checkCursorCell(2'u64, 0'u64, ' ')
  require(consoleWriteChar('\b'), "console second backspace failed")
  require(consoleWriteChar('X'), "console overwrite failed")
  checkGlyphCell(1'u64, 0'u64, 'X')
  checkCursorCell(2'u64, 0'u64, ' ')
  require(consoleWriteChar('\r'), "console carriage return cursor failed")
  checkGlyphCell(2'u64, 0'u64, ' ')
  checkCursorCell(0'u64, 0'u64, 'A')
  require(consoleClearLine(), "console clear line failed")
  checkCursorCell(0'u64, 0'u64, ' ')
  checkGlyphCell(1'u64, 0'u64, ' ')
  checkGlyphCell(2'u64, 0'u64, ' ')

  discard serial.writeString("CONSOLE: fb ok\n")

proc checkSerialFallback() =
  require(consoleInitSerialFallback() == cmSerial, "serial fallback not selected")
  require(consoleMode() == cmSerial, "serial fallback mode mismatch")
  require(consoleWriteString("CONSOLE: serial fallback ok!"),
    "serial fallback write failed")
  require(consoleWriteChar('\n'), "serial fallback newline failed")

proc consoleTestVariant*(): int =
  when KatanaConsoleTest >= 0:
    KatanaConsoleTest
  else:
    -1

proc runConsoleTest*(which: int) =
  case which
  of 0:
    checkModel()
  of 1:
    checkFramebufferConsole()
  of 2:
    checkSerialFallback()
  else:
    consoleTestFail("bad console test variant")
  discard serial.writeString("KATANA: CONSOLE OK\n")
  katanaHalt()
