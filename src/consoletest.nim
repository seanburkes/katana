## Self-tests for the bounded VA allocator, PAT/WC page flags, framebuffer
## write-combining mapping, and bitmap-font console.

import ./serial
import ./address
import ./va
import ./paging
import ./framebuffer
import ./console
import ./font8x16
import ./ansi
import ./terminput
import ./utf8

const
  KatanaConsoleTest {.intdefine.} = -1

var
  responseBuf: array[128, uint8]
  responseLen = 0

proc captureResponse(src: ptr uint8, len: uint64) {.nimcall.} =
  responseLen = 0
  if src.isNil:
    return
  let s = cast[ptr UncheckedArray[uint8]](src)
  var n = len
  if n > uint64(responseBuf.len):
    n = uint64(responseBuf.len)
  var i = 0'u64
  while i < n:
    responseBuf[int(i)] = s[int(i)]
    i = i + 1'u64
  responseLen = int(n)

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

  var marg = consoleLayoutInit(4'u64, 4'u64)
  require(consoleSetScrollMargins(marg, 1'u64, 2'u64),
    "scroll margins setup failed")
  require(not consoleSetScrollMargins(marg, 2'u64, 1'u64),
    "inverted scroll margins accepted")
  require(not consoleSetScrollMargins(marg, 0'u64, 4'u64),
    "out-of-range scroll margins accepted")
  marg.row = 1'u64
  marg.col = 0'u64
  require(consolePutCharLayout(marg, '\n', x, y) == coNone and
    marg.row == 2'u64 and marg.scrolls == 0'u64,
    "newline inside margin scrolled early")
  require(consolePutCharLayout(marg, '\n', x, y) == coScroll and
    marg.row == 2'u64 and marg.scrolls == 1'u64,
    "newline at bottom margin did not scroll region")
  marg.row = 2'u64
  marg.col = 4'u64
  require(consolePutCharLayout(marg, 'Z', x, y) == coScrollThenDraw and
    x == 0'u64 and y == 2'u64 and marg.scrolls == 2'u64,
    "wrap at bottom margin did not scroll region")
  marg.row = 0'u64
  marg.col = 1'u64
  require(consolePutCharLayout(marg, '\n', x, y) == coNone and
    marg.row == 1'u64 and marg.scrolls == 2'u64,
    "newline above region misbehaved")
  marg.row = 3'u64
  marg.col = 1'u64
  require(consolePutCharLayout(marg, '\n', x, y) == coNone and
    marg.row == 3'u64 and marg.scrolls == 2'u64,
    "newline below region scrolled unexpectedly")

  discard serial.writeString("CONSOLE: model ok\n")

proc feedAnsi(p: var AnsiParser, ch: char): AnsiAction =
  ansiFeed(p, uint8(ord(ch)))

proc checkAnsiModel() =
  var p: AnsiParser
  ansiReset(p)
  require(p.state == astGround, "ANSI reset not ground")

  # Ground printable/C0 behavior.
  var a = feedAnsi(p, 'A')
  require(a.kind == aaPrint and a.ch == 'A', "ANSI plain print failed")
  a = feedAnsi(p, '\n')
  require(a.kind == aaControl and a.ch == '\n', "ANSI newline action failed")
  a = feedAnsi(p, char(7))
  require(a.kind == aaNone, "ANSI BEL was not ignored")
  a = feedAnsi(p, char(1))
  require(a.kind == aaNone, "ANSI unknown C0 accepted")

  # Cursor movement and split-write CSI.
  a = feedAnsi(p, char(27))
  require(a.kind == aaNone and p.state == astEscape, "ANSI ESC state failed")
  a = feedAnsi(p, '[')
  require(a.kind == aaNone and p.state == astCsi, "ANSI CSI enter failed")
  a = feedAnsi(p, '2')
  require(a.kind == aaNone, "ANSI partial CSI emitted action")
  a = feedAnsi(p, ';')
  a = feedAnsi(p, '3')
  a = feedAnsi(p, 'H')
  require(a.kind == aaCursorPosition and a.paramCount == 2 and
      a.params[0] == 2'u32 and a.params[1] == 3'u32,
    "ANSI CUP action/params failed")

  template expectCsi(seq: static string, want: AnsiActionKind) =
    var q: AnsiParser
    ansiReset(q)
    var action = AnsiAction(kind: aaNone)
    for ch in seq:
      action = feedAnsi(q, ch)
    require(action.kind == want, "ANSI CSI kind mismatch")

  expectCsi("\x1b[A", aaCursorUp)
  expectCsi("\x1b[0B", aaCursorDown)
  expectCsi("\x1b[3C", aaCursorForward)
  expectCsi("\x1b[2D", aaCursorBack)
  expectCsi("\x1b[2E", aaCursorNextLine)
  expectCsi("\x1b[3F", aaCursorPrevLine)
  expectCsi("\x1b[4G", aaCursorColumn)
  expectCsi("\x1b[6d", aaCursorRow)
  expectCsi("\x1b[H", aaCursorPosition)
  expectCsi("\x1b[f", aaCursorPosition)
  expectCsi("\x1b[2J", aaEraseDisplay)
  expectCsi("\x1b[1K", aaEraseLine)
  expectCsi("\x1b[0m", aaSgr)
  expectCsi("\x1b[s", aaSaveCursor)
  expectCsi("\x1b[u", aaRestoreCursor)
  expectCsi("\x1b[?25l", aaHideCursor)
  expectCsi("\x1b[?25h", aaShowCursor)
  expectCsi("\x1b[?1049h", aaEnterAltScreen)
  expectCsi("\x1b[?1049l", aaLeaveAltScreen)
  expectCsi("\x1b[3;5r", aaSetScrollRegion)
  expectCsi("\x1b[r", aaSetScrollRegion)
  expectCsi("\x1b[2@", aaInsertChars)
  expectCsi("\x1b[2P", aaDeleteChars)
  expectCsi("\x1b[3X", aaEraseChars)
  expectCsi("\x1b[2L", aaInsertLines)
  expectCsi("\x1b[2M", aaDeleteLines)
  expectCsi("\x1b[2S", aaScrollUp)
  expectCsi("\x1b[2T", aaScrollDown)
  expectCsi("\x1b[?1048h", aaNone)
  expectCsi("\x1b[5n", aaQueryStatus)
  expectCsi("\x1b[6n", aaQueryCursor)
  expectCsi("\x1b[n", aaQueryCursor)
  expectCsi("\x1b[0n", aaQueryCursor)
  expectCsi("\x1b[7n", aaNone)
  expectCsi("\x1b[c", aaQueryPrimaryDa)
  expectCsi("\x1b[0c", aaQueryPrimaryDa)
  expectCsi("\x1b[>c", aaQuerySecondaryDa)
  expectCsi("\x1b[>0c", aaQuerySecondaryDa)
  expectCsi("\x1b[1c", aaNone)
  expectCsi("\x1b[?2004h", aaEnableBracketedPaste)
  expectCsi("\x1b[?2004l", aaDisableBracketedPaste)
  expectCsi("\x1b[?1000h", aaEnableMouseNormal)
  expectCsi("\x1b[?1000l", aaDisableMouseNormal)
  expectCsi("\x1b[?1002h", aaEnableMouseButton)
  expectCsi("\x1b[?1002l", aaDisableMouseButton)
  expectCsi("\x1b[?1003h", aaEnableMouseAny)
  expectCsi("\x1b[?1003l", aaDisableMouseAny)
  expectCsi("\x1b[?1006h", aaEnableMouseSgr)
  expectCsi("\x1b[?1006l", aaDisableMouseSgr)
  expectCsi("\x1b[?1005h", aaNone)
  expectCsi("\x1b[?2004;1000h", aaNone)
  expectCsi("\x1b7", aaSaveCursor)
  expectCsi("\x1b8", aaRestoreCursor)
  expectCsi("\x1b[?3h", aaNone)
  expectCsi("\x1b[?25;1h", aaNone)
  expectCsi("\x1b[5z", aaNone)
  expectCsi("\x1b[1 q", aaNone)

  # Defaults/zero counts and SGR multiple params.
  var q: AnsiParser
  ansiReset(q)
  var act = AnsiAction(kind: aaNone)
  for ch in "\x1b[0A": act = feedAnsi(q, ch)
  require(act.kind == aaCursorUp and ansiCountParam(act, 0) == 1'u32,
    "ANSI zero count default failed")
  for ch in "\x1b[7;31;44m": act = feedAnsi(q, ch)
  require(act.kind == aaSgr and act.paramCount == 3 and
      act.params[0] == 7'u32 and act.params[1] == 31'u32 and
      act.params[2] == 44'u32, "ANSI multi-param SGR failed")
  for ch in "\x1b[99999999999999999999C": act = feedAnsi(q, ch)
  require(act.kind == aaCursorForward and
      act.params[0] == MaxAnsiParamValue, "ANSI param saturation failed")

  # ESC reset and ESC/CSI sequence restart/cancel behavior.
  expectCsi("\x1bc", aaReset)
  ansiReset(q)
  require(feedAnsi(q, char(27)).kind == aaNone, "ANSI ESC start")
  require(feedAnsi(q, char(27)).kind == aaNone, "ANSI ESC ESC")
  require(feedAnsi(q, '[').kind == aaNone, "ANSI restarted CSI")
  require(feedAnsi(q, '2').kind == aaNone, "ANSI restarted digit")
  require(feedAnsi(q, char(24)).kind == aaNone, "ANSI CAN abort")
  a = feedAnsi(q, 'X')
  require(a.kind == aaPrint and a.ch == 'X', "ANSI CAN did not recover")
  for ch in "\x1b[31": discard feedAnsi(q, ch)
  for ch in "\x1b[2J": discard feedAnsi(q, ch)
  a = feedAnsi(q, 'Z')
  require(a.kind == aaPrint and a.ch == 'Z', "ANSI ESC restart failed")

  # OSC/DCS ignored payload with BEL/ST terminators.
  ansiReset(q)
  for ch in "\x1b]0;title": require(feedAnsi(q, ch).kind == aaNone,
    "ANSI OSC payload emitted action")
  require(feedAnsi(q, char(7)).kind == aaNone, "ANSI OSC BEL")
  a = feedAnsi(q, 'T')
  require(a.kind == aaPrint and a.ch == 'T', "ANSI OSC did not recover")
  for ch in "\x1bP1;2qpayload": require(feedAnsi(q, ch).kind == aaNone,
    "ANSI DCS payload emitted action")
  discard feedAnsi(q, char(27))
  require(feedAnsi(q, '\\').kind == aaNone, "ANSI DCS ST")
  a = feedAnsi(q, 'U')
  require(a.kind == aaPrint and a.ch == 'U', "ANSI DCS did not recover")

  # Oversized and parameter-overflow sequences are discarded without leak.
  ansiReset(q)
  discard feedAnsi(q, char(27))
  discard feedAnsi(q, '[')
  for i in 0 ..< 40:
    require(feedAnsi(q, '9').kind == aaNone, "ANSI oversize emitted action")
  require(q.state == astCsiDiscard, "ANSI oversize did not enter discard")
  require(feedAnsi(q, 'm').kind == aaNone, "ANSI oversize final emitted")
  a = feedAnsi(q, 'Y')
  require(a.kind == aaPrint and a.ch == 'Y', "ANSI oversize did not recover")
  ansiReset(q)
  discard feedAnsi(q, char(27))
  discard feedAnsi(q, '[')
  for i in 0 ..< 9:
    discard feedAnsi(q, '1')
    discard feedAnsi(q, ';')
  require(feedAnsi(q, 'm').kind == aaNone, "ANSI too many params leaked")
  a = feedAnsi(q, 'W')
  require(a.kind == aaPrint and a.ch == 'W',
    "ANSI param overflow did not recover")

proc checkUtf8Model() =
  require(utf8CellWidth(uint32(ord('A'))) == 1'u8, "ASCII width wrong")
  require(utf8CellWidth(0x0301'u32) == 0'u8, "combining acute not zero width")
  require(utf8CellWidth(0x200B'u32) == 0'u8, "zero-width space not zero")
  require(utf8CellWidth(0x200D'u32) == 0'u8, "ZWJ not zero width")
  require(utf8CellWidth(0xFE0F'u32) == 0'u8, "variation selector not zero")
  require(utf8CellWidth(0x1160'u32) == 0'u8, "Hangul medial not zero")
  require(utf8CellWidth(0x4E2D'u32) == 2'u8, "CJK ideograph not wide")
  require(utf8CellWidth(0xAC00'u32) == 2'u8, "Hangul syllable not wide")
  require(utf8CellWidth(0xFF21'u32) == 2'u8, "fullwidth A not wide")
  require(utf8CellWidth(0x1F600'u32) == 2'u8, "emoji not wide")
  require(utf8CellWidth(0x00E9'u32) == 1'u8, "Latin-1 not narrow")
  require(utf8CellWidth(0x03B1'u32) == 1'u8, "Greek not narrow")
  require(utf8CellWidth(0x0416'u32) == 1'u8, "Cyrillic not narrow")
  require(utf8CellWidth(0x2500'u32) == 1'u8, "box drawing not narrow")

  var d: Utf8Decoder
  utf8Reset(d)
  var step = utf8Feed(d, 0x41'u8)
  require(step.status == usScalar and step.codepoint == 0x41'u32,
    "UTF-8 ASCII decode failed")
  require(not step.reprocess, "UTF-8 ASCII reprocessed")

  step = utf8Feed(d, 0xC3'u8)
  require(step.status == usNeedMore and d.remaining == 1'u8,
    "UTF-8 2-byte lead failed")
  step = utf8Feed(d, 0xA9'u8)
  require(step.status == usScalar and step.codepoint == 0xE9'u32,
    "UTF-8 2-byte scalar failed")

  discard utf8Feed(d, 0xE4'u8)
  discard utf8Feed(d, 0xB8'u8)
  step = utf8Feed(d, 0xAD'u8)
  require(step.status == usScalar and step.codepoint == 0x4E2D'u32,
    "UTF-8 3-byte scalar failed")

  discard utf8Feed(d, 0xF0'u8)
  discard utf8Feed(d, 0x9F'u8)
  discard utf8Feed(d, 0x98'u8)
  step = utf8Feed(d, 0x80'u8)
  require(step.status == usScalar and step.codepoint == 0x1F600'u32,
    "UTF-8 4-byte scalar failed")

  # Boundary scalars: U+0080, U+0800, U+10000, U+10FFFF.
  step = utf8Feed(d, 0xC2'u8)
  require(step.status == usNeedMore, "U+0080 lead failed")
  step = utf8Feed(d, 0x80'u8)
  require(step.status == usScalar and step.codepoint == 0x80'u32,
    "U+0080 decode failed")
  discard utf8Feed(d, 0xE0'u8)
  discard utf8Feed(d, 0xA0'u8)
  step = utf8Feed(d, 0x80'u8)
  require(step.status == usScalar and step.codepoint == 0x800'u32,
    "U+0800 decode failed")
  discard utf8Feed(d, 0xF0'u8)
  discard utf8Feed(d, 0x90'u8)
  discard utf8Feed(d, 0x80'u8)
  step = utf8Feed(d, 0x80'u8)
  require(step.status == usScalar and step.codepoint == 0x10000'u32,
    "U+10000 decode failed")
  discard utf8Feed(d, 0xF4'u8)
  discard utf8Feed(d, 0x8F'u8)
  discard utf8Feed(d, 0xBF'u8)
  step = utf8Feed(d, 0xBF'u8)
  require(step.status == usScalar and step.codepoint == 0x10FFFF'u32,
    "U+10FFFF decode failed")

  # Invalid leads and lone continuation bytes.
  for b in [0x80'u8, 0xBF'u8, 0xC0'u8, 0xC1'u8, 0xF5'u8, 0xFF'u8]:
    utf8Reset(d)
    step = utf8Feed(d, b)
    require(step.status == usInvalid and not step.reprocess,
      "invalid UTF-8 lead accepted")

  # Overlong, surrogate, and out-of-range completions.
  discard utf8Feed(d, 0xE0'u8)
  discard utf8Feed(d, 0x80'u8)
  step = utf8Feed(d, 0x80'u8)
  require(step.status == usInvalid, "overlong 3-byte accepted")
  discard utf8Feed(d, 0xED'u8)
  discard utf8Feed(d, 0xA0'u8)
  step = utf8Feed(d, 0x80'u8)
  require(step.status == usInvalid, "UTF-16 surrogate accepted")
  discard utf8Feed(d, 0xF4'u8)
  discard utf8Feed(d, 0x90'u8)
  discard utf8Feed(d, 0x80'u8)
  step = utf8Feed(d, 0x80'u8)
  require(step.status == usInvalid, "codepoint above U+10FFFF accepted")

  # Truncated sequence interrupted by ASCII must replay the ASCII byte.
  discard utf8Feed(d, 0xE2'u8)
  discard utf8Feed(d, 0x82'u8)
  step = utf8Feed(d, 0x41'u8)
  require(step.status == usInvalid and step.reprocess and
    d.remaining == 0'u8, "truncated UTF-8 did not replay ASCII")
  step = utf8Feed(d, 0x41'u8)
  require(step.status == usScalar and step.codepoint == 0x41'u32,
    "replayed ASCII byte did not decode")

  # Truncated sequence interrupted by a fresh lead replays the lead.
  discard utf8Feed(d, 0xC3'u8)
  step = utf8Feed(d, 0xE4'u8)
  require(step.status == usInvalid and step.reprocess,
    "truncated UTF-8 did not replay lead")
  step = utf8Feed(d, 0xE4'u8)
  require(step.status == usNeedMore and d.remaining == 2'u8,
    "replayed lead did not start sequence")
  utf8Reset(d)
  require(d.remaining == 0'u8 and d.codepoint == 0'u32,
    "UTF-8 reset left partial state")

  # Encoding is the inverse of decoding for every accepted scalar length.
  var enc: array[4, uint8]
  require(utf8Encode(0x41'u32, enc) == 1'u8 and enc[0] == 0x41'u8,
    "UTF-8 encode ASCII failed")
  require(utf8Encode(0xE9'u32, enc) == 2'u8 and enc[0] == 0xC3'u8 and
    enc[1] == 0xA9'u8, "UTF-8 encode 2-byte failed")
  require(utf8Encode(0x4E2D'u32, enc) == 3'u8 and enc[0] == 0xE4'u8 and
    enc[1] == 0xB8'u8 and enc[2] == 0xAD'u8, "UTF-8 encode 3-byte failed")
  require(utf8Encode(0x1F600'u32, enc) == 4'u8 and enc[0] == 0xF0'u8 and
    enc[1] == 0x9F'u8 and enc[2] == 0x98'u8 and enc[3] == 0x80'u8,
    "UTF-8 encode 4-byte failed")
  require(utf8Encode(0xD800'u32, enc) == 0'u8, "UTF-8 encoded surrogate")
  require(utf8Encode(0x110000'u32, enc) == 0'u8, "UTF-8 encoded out of range")
  for cp in [0x41'u32, 0xE9'u32, 0x4E2D'u32, 0x1F600'u32, 0x10FFFF'u32]:
    let n = utf8Encode(cp, enc)
    require(n >= 1'u8 and n <= 4'u8, "UTF-8 roundtrip length wrong")
    var rd: Utf8Decoder
    utf8Reset(rd)
    var last = Utf8Step()
    for i in 0 ..< int(n):
      last = utf8Feed(rd, enc[i])
      if i + 1 < int(n):
        require(last.status == usNeedMore, "UTF-8 roundtrip ended early")
    require(last.status == usScalar and last.codepoint == cp,
      "UTF-8 encode/decode roundtrip mismatch")

  # Pure scalar layout: narrow advances 1, combining 0, wide 2, and bad wide
  # positions wrap or scroll before drawing.
  var layout = consoleLayoutInit(5'u64, 2'u64)
  var x, y: uint64
  require(consolePutScalarLayout(layout, uint32(ord('A')), x, y) == coDraw and
    x == 0'u64 and y == 0'u64 and layout.col == 1'u64,
    "scalar narrow layout wrong")
  require(consolePutScalarLayout(layout, 0x0301'u32, x, y) == coNone and
    layout.col == 1'u64 and layout.row == 0'u64,
    "scalar combining layout advanced")
  require(consolePutScalarLayout(layout, 0x4E2D'u32, x, y) == coDraw and
    x == 1'u64 and y == 0'u64 and layout.col == 3'u64,
    "scalar wide layout wrong")
  require(consolePutScalarLayout(layout, 0x1F600'u32, x, y) == coDraw and
    x == 3'u64 and layout.col == 5'u64,
    "scalar wide layout end wrong")
  require(consolePutScalarLayout(layout, 0x4E2D'u32, x, y) == coDraw and
    x == 0'u64 and y == 1'u64 and layout.col == 2'u64,
    "scalar wide did not wrap at last column")
  layout.col = 4'u64
  require(consolePutScalarLayout(layout, 0x4E2D'u32, x, y) ==
      coScrollThenDraw and x == 0'u64 and y == 1'u64 and
      layout.col == 2'u64 and layout.scrolls == 1'u64,
    "scalar wide wrap at bottom did not scroll")
  var oneCol = consoleLayoutInit(1'u64, 2'u64)
  require(consolePutScalarLayout(oneCol, 0x4E2D'u32, x, y) == coDraw and
      x == 0'u64 and oneCol.col == 1'u64,
    "wide scalar did not collapse on one-column grid")
  var comb = consoleLayoutInit(4'u64, 2'u64)
  comb.col = 2'u64
  require(consolePutScalarLayout(comb, 0x0301'u32, x, y) == coNone and
      comb.col == 2'u64, "combining scalar moved cursor")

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
        discard serial.writeString("CONSOLE: glyph mismatch col=")
        writeDec(col)
        discard serial.writeString(" row=")
        writeDec(row)
        discard serial.writeString(" ch=")
        discard serial.writeByte(uint8(ord(ch)))
        discard serial.writeString("\n")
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

proc checkCellPixels(col, row: uint64, ch: char, fgRgb, bgRgb: uint32,
    invert: bool) =
  let fg = encodePixel(fgRgb)
  let bg = encodePixel(bgRgb)
  var gy = 0
  while gy < FontHeight:
    let bits = glyphRow(ch, gy)
    var gx = 0
    while gx < FontWidth:
      var raw = 0'u32
      let px = col * uint64(FontWidth) + uint64(gx)
      let py = row * uint64(FontHeight) + uint64(gy)
      require(readPixel(px, py, raw), "cell color pixel read failed")
      let isOn = (bits and (1'u8 shl (7 - gx))) != 0'u8
      let expected =
        if invert:
          if isOn: bg else: fg
        else:
          if isOn: fg else: bg
      if raw != expected:
        consoleTestFail("cell color pixel mismatch")
      inc gx
    inc gy

proc checkAnsiFramebuffer() =
  require(consoleClearScreen(), "ANSI clear setup failed")
  require(consoleWriteString("\x1b[0;31mR"),
    "ANSI red glyph write failed")
  checkCellPixels(0'u64, 0'u64, 'R', ConsolePalette[1], ConsolePalette[0],
    false)
  checkCellPixels(1'u64, 0'u64, ' ', ConsolePalette[15], ConsolePalette[0],
    true)

  require(consoleWriteString("\x1b[?25l"), "ANSI hide cursor failed")
  checkCellPixels(1'u64, 0'u64, ' ', ConsolePalette[15], ConsolePalette[0],
    false)
  require(consoleWriteString("\x1b[?25h"), "ANSI show cursor failed")
  checkCellPixels(1'u64, 0'u64, ' ', ConsolePalette[15], ConsolePalette[0],
    true)

  require(consoleWriteString("\x1b[2;5H"), "ANSI CUP failed")
  checkCellPixels(1'u64, 0'u64, ' ', ConsolePalette[15], ConsolePalette[0],
    false)
  checkCellPixels(4'u64, 1'u64, ' ', ConsolePalette[15], ConsolePalette[0],
    true)

  require(consoleWriteString("\x1b[0;1;31mB"), "ANSI bold red failed")
  checkCellPixels(4'u64, 1'u64, 'B', ConsolePalette[9], ConsolePalette[0],
    false)
  require(consoleWriteString("\x1b[0;7;32mG"), "ANSI reverse green failed")
  checkCellPixels(5'u64, 1'u64, 'G', ConsolePalette[0], ConsolePalette[2],
    false)

  require(consoleWriteString("\x1b[0m\x1b[1;5H\x1b[44m "),
    "ANSI colored background write failed")
  checkCellPixels(4'u64, 0'u64, ' ', ConsolePalette[15], ConsolePalette[4],
    false)
  require(consoleWriteString("\x1b[0m\x1b[2;1H"), "ANSI CUP home row failed")

  require(consoleWriteString("\x1b[44mABC"), "ANSI EL setup write failed")
  checkCellPixels(2'u64, 1'u64, 'C', ConsolePalette[15], ConsolePalette[4],
    false)
  require(consoleWriteString("\x1b[2;2H\x1b[0K"), "ANSI EL0 failed")
  checkCellPixels(2'u64, 1'u64, ' ', ConsolePalette[15], ConsolePalette[4],
    false)
  checkCellPixels(0'u64, 1'u64, 'A', ConsolePalette[15], ConsolePalette[4],
    false)

  require(consoleWriteString("\x1b[45m\x1b[2J"), "ANSI ED2 magenta failed")
  checkCellPixels(10'u64, 5'u64, ' ', ConsolePalette[15], ConsolePalette[5],
    false)
  require(consoleWriteString("\x1b[0m\x1b[2J"), "ANSI ED2 reset failed")
  checkCellPixels(10'u64, 5'u64, ' ', ConsolePalette[15], ConsolePalette[0],
    false)

  require(consoleWriteString("\x1b[HABCDEF\x1b[1;4H\x1b[1K"),
    "ANSI EL1 setup failed")
  checkCellPixels(0'u64, 0'u64, ' ', ConsolePalette[15], ConsolePalette[0],
    false)
  checkCellPixels(4'u64, 0'u64, 'E', ConsolePalette[15], ConsolePalette[0],
    false)

  require(consoleWriteString("\x1b[0m\x1bc"), "ANSI ESC c reset failed")
  require(consoleWriteString("\x1b[3;5H\x1b[31m\x1b7\x1b[H\x1b[0m\x1b8Q"),
    "ANSI save/restore write failed")
  checkCellPixels(4'u64, 2'u64, 'Q', ConsolePalette[1], ConsolePalette[0],
    false)
  require(consoleWriteString(
      "\x1b[0m\x1b[4;1H\x1b[32m\x1b[s\x1b[H\x1b[0m\x1b[uZ"),
    "ANSI CSI save/restore write failed")
  checkCellPixels(0'u64, 3'u64, 'Z', ConsolePalette[2], ConsolePalette[0],
    false)

  let geom = consoleLayout()
  require(consoleWriteString("\x1b[999;999H"), "ANSI CUP clamp failed")
  let clamped = consoleLayout()
  require(clamped.col == geom.cols - 1'u64 and
      clamped.row == geom.rows - 1'u64, "ANSI CUP clamp result wrong")
  require(consoleWriteString("\x1b[H"), "ANSI CUP home failed")
  let home = consoleLayout()
  require(home.col == 0'u64 and home.row == 0'u64, "ANSI CUP home wrong")

  require(consoleClearScreen(), "ANSI malformed setup clear failed")
  require(consoleWriteString(
      "\x1b[1;2H\x1b]0;title\x07\x1b[999999999999999999999999999999x" &
      "\x1b[5zM"), "ANSI malformed/OSC stream write failed")
  checkCellPixels(1'u64, 0'u64, 'M', ConsolePalette[15], ConsolePalette[0],
    false)
  let afterMalformed = consoleLayout()
  require(afterMalformed.col == 2'u64 and afterMalformed.row == 0'u64,
    "ANSI malformed/OSC leaked printable characters")
  checkCellPixels(2'u64, 0'u64, ' ', ConsolePalette[15], ConsolePalette[0],
    true)

  require(consoleWriteString("\x1b[?25l\x1b[31m\x1b[5;5HA\x1bc"),
    "ANSI RIS sequence failed")
  require(consoleWriteChar('A'), "ANSI post-RIS write failed")
  checkCellPixels(0'u64, 0'u64, 'A', ConsolePalette[15], ConsolePalette[0],
    false)
  checkCellPixels(1'u64, 0'u64, ' ', ConsolePalette[15], ConsolePalette[0],
    true)

proc checkFullscreenFramebuffer() =
  require(consoleClearScreen(), "fullscreen clear setup failed")
  require(consoleWriteString("\x1b[?25l"), "fullscreen hide cursor failed")
  require(consoleWriteString(
      "\x1b[1;1HAAAA\x1b[2;1HBBBB\x1b[3;1HCCCC\x1b[4;1HDDDD"),
    "fullscreen region rows write failed")
  require(consoleWriteString("\x1b[2;4r\x1b[4;1H\n"),
    "fullscreen region scroll write failed")
  checkGlyphCell(0'u64, 0'u64, 'A')
  checkGlyphCell(0'u64, 1'u64, 'C')
  checkGlyphCell(0'u64, 2'u64, 'D')
  checkGlyphCell(0'u64, 3'u64, ' ')
  let afterRegion = consoleLayout()
  require(afterRegion.marginTop == 1'u64 and afterRegion.marginBottom == 3'u64,
    "scroll margins not recorded")

  require(consoleWriteString("\x1b[r"), "scroll margin reset failed")
  require(consoleClearScreen(), "fullscreen chars clear failed")
  require(consoleWriteString("\x1b[?25l"), "chars hide cursor failed")
  require(consoleWriteString("\x1b[1;1HABCDE\x1b[1;2H\x1b[2P"),
    "DCH write failed")
  checkGlyphCell(0'u64, 0'u64, 'A')
  checkGlyphCell(1'u64, 0'u64, 'D')
  checkGlyphCell(2'u64, 0'u64, 'E')
  checkGlyphCell(3'u64, 0'u64, ' ')
  checkGlyphCell(4'u64, 0'u64, ' ')

  require(consoleWriteString("\x1b[1;1HABCDE\x1b[1;2H\x1b[2@"),
    "ICH write failed")
  checkGlyphCell(0'u64, 0'u64, 'A')
  checkGlyphCell(1'u64, 0'u64, ' ')
  checkGlyphCell(2'u64, 0'u64, ' ')
  checkGlyphCell(3'u64, 0'u64, 'B')
  checkGlyphCell(4'u64, 0'u64, 'C')
  checkGlyphCell(6'u64, 0'u64, 'E')

  require(consoleWriteString("\x1b[1;1HABCDE\x1b[1;2H\x1b[2X"),
    "ECH write failed")
  checkGlyphCell(0'u64, 0'u64, 'A')
  checkGlyphCell(1'u64, 0'u64, ' ')
  checkGlyphCell(2'u64, 0'u64, ' ')
  checkGlyphCell(3'u64, 0'u64, 'D')
  checkGlyphCell(4'u64, 0'u64, 'E')

  require(consoleClearScreen(), "fullscreen lines clear failed")
  require(consoleWriteString("\x1b[?25l"), "lines hide cursor failed")
  require(consoleWriteString(
      "\x1b[1;1HAAAA\x1b[2;1HBBBB\x1b[3;1HCCCC\x1b[4;1HDDDD" &
      "\x1b[2;4r\x1b[2;1H\x1b[L"),
    "IL write failed")
  checkGlyphCell(0'u64, 0'u64, 'A')
  checkGlyphCell(0'u64, 1'u64, ' ')
  checkGlyphCell(0'u64, 2'u64, 'B')
  checkGlyphCell(0'u64, 3'u64, 'C')
  checkGlyphCell(0'u64, 4'u64, ' ')
  require(consoleWriteString("\x1b[2;1H\x1b[M"), "DL write failed")
  checkGlyphCell(0'u64, 0'u64, 'A')
  checkGlyphCell(0'u64, 1'u64, 'B')
  checkGlyphCell(0'u64, 2'u64, 'C')
  checkGlyphCell(0'u64, 3'u64, ' ')

  require(consoleClearScreen(), "fullscreen scroll clear failed")
  require(consoleWriteString("\x1b[?25l"), "scroll hide cursor failed")
  require(consoleWriteString(
      "\x1b[1;1HU1\x1b[2;1HU2\x1b[3;1HU3\x1b[2;3r\x1b[S"),
    "SU write failed")
  checkGlyphCell(0'u64, 0'u64, 'U')
  checkGlyphCell(1'u64, 0'u64, '1')
  checkGlyphCell(0'u64, 1'u64, 'U')
  checkGlyphCell(1'u64, 1'u64, '3')
  checkGlyphCell(0'u64, 2'u64, ' ')
  require(consoleWriteString("\x1b[T"), "SD write failed")
  checkGlyphCell(0'u64, 0'u64, 'U')
  checkGlyphCell(1'u64, 0'u64, '1')
  checkGlyphCell(0'u64, 1'u64, ' ')
  checkGlyphCell(0'u64, 2'u64, 'U')
  checkGlyphCell(1'u64, 2'u64, '3')

  require(consoleWriteString("\x1b[r"), "final margin reset failed")
  require(consoleClearScreen(), "fullscreen alt clear failed")
  require(consoleWriteString("\x1b[?25l\x1b[1;1HMAIN\x1b[2;5H\x1b[31m"),
    "alt main setup failed")
  require(consoleWriteString("\x1b[?1049h"), "alt enter failed")
  let altHome = consoleLayout()
  require(altHome.col == 0'u64 and altHome.row == 0'u64,
    "alt screen did not home cursor")
  checkGlyphCell(0'u64, 0'u64, ' ')
  require(consoleWriteString("\x1b[0;32mALT"), "alt write failed")
  checkCellPixels(0'u64, 0'u64, 'A', ConsolePalette[2], ConsolePalette[0],
    false)
  require(consoleWriteString("\x1b[?1049l"), "alt leave failed")
  let restored = consoleLayout()
  require(restored.col == 4'u64 and restored.row == 1'u64,
    "alt leave did not restore cursor")
  checkGlyphCell(0'u64, 0'u64, 'M')
  checkGlyphCell(1'u64, 0'u64, 'A')
  checkGlyphCell(2'u64, 0'u64, 'I')
  checkGlyphCell(3'u64, 0'u64, 'N')
  require(consoleWriteString("R"), "alt post-restore write failed")
  checkCellPixels(4'u64, 1'u64, 'R', ConsolePalette[1], ConsolePalette[0],
    false)
  require(consoleWriteString("\x1b[0m\x1b[?25h"), "alt final show failed")

proc expectBytes(buf: array[128, uint8], got: uint64, want: static string,
    label: string) =
  if got != uint64(want.len):
    discard serial.writeString("CONSOLE: bytes len got=")
    writeDec(got)
    discard serial.writeString(" want=")
    writeDec(uint64(want.len))
    discard serial.writeString("\n")
    consoleTestFail(label)
  for i in 0 ..< want.len:
    if buf[i] != uint8(ord(want[i])):
      discard serial.writeString("CONSOLE: byte mismatch idx=")
      writeDec(uint64(i))
      discard serial.writeString("\n")
      consoleTestFail(label)

proc expectResponse(want: static string, label: string) =
  if responseLen != want.len:
    consoleTestFail(label)
  for i in 0 ..< want.len:
    if responseBuf[i] != uint8(ord(want[i])):
      consoleTestFail(label)

proc checkInputModeModel() =
  var modes: TerminalInputModes
  var ev = MouseEvent(button: 0'u8, col: 10'u32, row: 5'u32, press: true)
  var outBuf: array[128, uint8]
  require(encodeMouseEvent(modes, ev, addr outBuf[0],
      uint64(outBuf.len)) == 0'u64, "mouse encoded while mode off")

  modes.mouseMode = mmNormal
  var n = encodeMouseEvent(modes, ev, addr outBuf[0], uint64(outBuf.len))
  require(n == 6'u64 and outBuf[0] == 0x1b'u8 and outBuf[1] == uint8(ord('[')) and
    outBuf[2] == uint8(ord('M')) and outBuf[3] == 32'u8 and
    outBuf[4] == 42'u8 and outBuf[5] == 37'u8,
    "X10 press encoding mismatch")

  var rel = ev
  rel.press = false
  n = encodeMouseEvent(modes, rel, addr outBuf[0], uint64(outBuf.len))
  require(n == 6'u64 and outBuf[3] == 35'u8 and outBuf[4] == 42'u8,
    "X10 release encoding mismatch")

  var motion = ev
  motion.motion = true
  motion.press = false
  require(encodeMouseEvent(modes, motion, addr outBuf[0],
      uint64(outBuf.len)) == 0'u64, "normal mode reported motion")
  modes.mouseMode = mmButton
  require(encodeMouseEvent(modes, motion, addr outBuf[0],
      uint64(outBuf.len)) == 0'u64,
    "button mode reported release motion")
  motion.press = true
  n = encodeMouseEvent(modes, motion, addr outBuf[0], uint64(outBuf.len))
  require(n == 6'u64 and outBuf[3] == 64'u8,
    "button mode drag encoding mismatch")
  modes.mouseMode = mmAny
  var noneMotion = MouseEvent(button: 3'u8, col: 1'u32, row: 1'u32,
    press: true, motion: true)
  n = encodeMouseEvent(modes, noneMotion, addr outBuf[0], uint64(outBuf.len))
  require(n == 6'u64 and outBuf[3] == 67'u8 and outBuf[4] == 33'u8 and
    outBuf[5] == 33'u8, "any-event motion encoding mismatch")

  var mods = ev
  mods.shift = true
  mods.ctrl = true
  modes.mouseMode = mmNormal
  n = encodeMouseEvent(modes, mods, addr outBuf[0], uint64(outBuf.len))
  require(n == 6'u64 and outBuf[3] == 52'u8,
    "X10 modifier encoding mismatch")
  mods.col = 224'u32
  require(encodeMouseEvent(modes, mods, addr outBuf[0],
      uint64(outBuf.len)) == 0'u64, "X10 out-of-range coordinate accepted")

  modes.mouseMode = mmNormal
  modes.mouseSgr = true
  var sgr = MouseEvent(button: 0'u8, col: 300'u32, row: 1000'u32,
    press: true)
  n = encodeMouseEvent(modes, sgr, addr outBuf[0], uint64(outBuf.len))
  expectBytes(outBuf, n, "\x1b[<0;300;1000M", "SGR press encoding mismatch")
  sgr.press = false
  n = encodeMouseEvent(modes, sgr, addr outBuf[0], uint64(outBuf.len))
  expectBytes(outBuf, n, "\x1b[<0;300;1000m", "SGR release encoding mismatch")
  modes.mouseMode = mmAny
  var sgrMotion = MouseEvent(button: 2'u8, col: 12'u32, row: 7'u32,
    press: true, motion: true, ctrl: true)
  n = encodeMouseEvent(modes, sgrMotion, addr outBuf[0],
    uint64(outBuf.len))
  expectBytes(outBuf, n, "\x1b[<50;12;7M", "SGR motion/mods mismatch")
  var wheel = MouseEvent(button: 64'u8, col: 10'u32, row: 5'u32, press: true)
  n = encodeMouseEvent(modes, wheel, addr outBuf[0], uint64(outBuf.len))
  expectBytes(outBuf, n, "\x1b[<64;10;5M", "SGR wheel encoding mismatch")
  wheel.press = false
  require(encodeMouseEvent(modes, wheel, addr outBuf[0],
      uint64(outBuf.len)) == 0'u64, "wheel release encoded")
  var bad = ev
  bad.button = 7'u8
  require(encodeMouseEvent(modes, bad, addr outBuf[0],
      uint64(outBuf.len)) == 0'u64, "invalid mouse button encoded")

  var pasteSrc = [uint8(ord('h')), uint8(ord('i'))]
  modes.bracketedPaste = false
  require(encodeBracketedPaste(modes, addr pasteSrc[0], 2'u64,
      addr outBuf[0], uint64(outBuf.len)) == 0'u64,
    "paste framed while disabled")
  modes.bracketedPaste = true
  n = encodeBracketedPaste(modes, addr pasteSrc[0], 2'u64, addr outBuf[0],
    uint64(outBuf.len))
  expectBytes(outBuf, n, "\x1b[200~hi\x1b[201~", "bracketed paste framing")
  require(encodeBracketedPaste(modes, addr pasteSrc[0], 2'u64,
      addr outBuf[0], 13'u64) == 0'u64, "small paste buffer accepted")
  require(encodeBracketedPaste(modes, nil, 1'u64, addr outBuf[0],
      uint64(outBuf.len)) == 0'u64, "nil paste source accepted")

proc checkQueryAndModes() =
  require(consoleClearScreen(), "query setup clear failed")
  setConsoleResponseHook(captureResponse)
  require(consoleWriteString("\x1b[?25l\x1b[5;7H"),
    "query cursor setup failed")
  let before = consoleLayout()
  responseLen = 0
  require(consoleWriteString("\x1b[6n"), "CPR query write failed")
  expectResponse("\x1b[5;7R", "CPR response mismatch")
  let after = consoleLayout()
  require(after.col == before.col and after.row == before.row,
    "CPR query moved cursor")
  responseLen = 0
  require(consoleWriteString("\x1b[5n"), "DSR status query failed")
  expectResponse("\x1b[0n", "DSR status response mismatch")
  responseLen = 0
  require(consoleWriteString("\x1b[c"), "DA1 query failed")
  expectResponse("\x1b[?1;2c", "DA1 response mismatch")
  responseLen = 0
  require(consoleWriteString("\x1b[>0c"), "DA2 query failed")
  expectResponse("\x1b[>1;10;0c", "DA2 response mismatch")
  responseLen = 0
  require(consoleWriteString("\x1b[7n"), "unknown query write failed")
  require(responseLen == 0, "unknown query produced response")

  require(not consoleBracketedPasteEnabled(), "paste mode default on")
  require(consoleMouseMode() == mmOff and not consoleMouseSgrEnabled(),
    "mouse mode default on")
  require(consoleWriteString("\x1b[?2004h"), "paste enable failed")
  require(consoleBracketedPasteEnabled(), "paste mode did not enable")
  require(consoleWriteString("\x1b[?2004l"), "paste disable failed")
  require(not consoleBracketedPasteEnabled(), "paste mode did not disable")
  require(consoleWriteString("\x1b[?1000h"), "mouse normal enable failed")
  require(consoleMouseMode() == mmNormal, "mouse normal not stored")
  require(consoleWriteString("\x1b[?1000l"), "mouse normal disable failed")
  require(consoleMouseMode() == mmOff, "mouse normal not disabled")
  require(consoleWriteString("\x1b[?1002h"), "mouse button enable failed")
  require(consoleMouseMode() == mmButton, "mouse button not stored")
  require(consoleWriteString("\x1b[?1003h"), "mouse any enable failed")
  require(consoleMouseMode() == mmAny, "mouse any not stored")
  require(consoleWriteString("\x1b[?1006h"), "mouse sgr enable failed")
  require(consoleMouseSgrEnabled(), "mouse sgr not enabled")
  require(consoleWriteString("\x1b[?1006l"), "mouse sgr disable failed")
  require(not consoleMouseSgrEnabled(), "mouse sgr not disabled")
  require(consoleWriteString("\x1bc"), "mode reset failed")
  require(not consoleBracketedPasteEnabled() and
    consoleMouseMode() == mmOff and not consoleMouseSgrEnabled(),
    "ESC c did not reset input modes")
  require(consoleWriteString("\x1b[?25l"), "query hide cursor failed")
  setConsoleResponseHook(nil)

proc checkWideBoxCell(col, row: uint64, continuation: bool,
    fgRgb, bgRgb: uint32) =
  let fg = encodePixel(fgRgb)
  let bg = encodePixel(bgRgb)
  let firstGx = if continuation: 8 else: 0
  var gy = 0
  while gy < FontHeight:
    var gx = 0
    while gx < FontWidth:
      var raw = 0'u32
      let px = col * uint64(FontWidth) + uint64(gx)
      let py = row * uint64(FontHeight) + uint64(gy)
      require(readPixel(px, py, raw), "wide box pixel read failed")
      let boxX = firstGx + gx
      let border = gy == 0 or gy == FontHeight - 1 or
        boxX == 0 or boxX == FontWidth * 2 - 1
      let expected = if border: fg else: bg
      if raw != expected:
        consoleTestFail("wide box pixel mismatch")
      inc gx
    inc gy

proc checkUtf8Framebuffer() =
  let fg = ConsolePalette[15]
  let bg = ConsolePalette[0]
  require(consoleClearScreen(), "UTF-8 clear setup failed")
  require(consoleWriteString("\x1b[?25l"), "UTF-8 hide cursor failed")

  require(consoleWriteString("A\xC3\xA9B"), "UTF-8 narrow write failed")
  var layout = consoleLayout()
  require(layout.col == 3'u64 and layout.row == 0'u64,
    "UTF-8 narrow cursor advance wrong")
  checkCellPixels(0'u64, 0'u64, 'A', fg, bg, false)
  checkCellPixels(1'u64, 0'u64, '?', fg, bg, false)
  checkCellPixels(2'u64, 0'u64, 'B', fg, bg, false)

  require(consoleClearScreen(), "UTF-8 combining clear failed")
  require(consoleWriteString("\x1b[?25l"), "UTF-8 combining hide failed")
  require(consoleWriteString("e\xCC\x81Z"), "UTF-8 combining write failed")
  layout = consoleLayout()
  require(layout.col == 2'u64, "combining mark advanced cursor")
  checkCellPixels(0'u64, 0'u64, 'e', fg, bg, false)
  checkCellPixels(1'u64, 0'u64, 'Z', fg, bg, false)

  require(consoleClearScreen(), "UTF-8 wide clear failed")
  require(consoleWriteString("\x1b[?25l"), "UTF-8 wide hide failed")
  require(consoleWriteString("\xE4\xB8\xAD" & "B"), "UTF-8 wide write failed")
  layout = consoleLayout()
  require(layout.col == 3'u64, "wide scalar did not advance two columns")
  checkWideBoxCell(0'u64, 0'u64, false, fg, bg)
  checkWideBoxCell(1'u64, 0'u64, true, fg, bg)
  checkCellPixels(2'u64, 0'u64, 'B', fg, bg, false)
  require(consoleWriteString("\xEF\xBC\xA1" & "C"),
    "UTF-8 fullwidth wide second write failed")
  checkWideBoxCell(3'u64, 0'u64, false, fg, bg)
  checkWideBoxCell(4'u64, 0'u64, true, fg, bg)
  checkCellPixels(5'u64, 0'u64, 'C', fg, bg, false)

  # Reverse video inverts the wide box colors.
  require(consoleClearScreen(), "UTF-8 reverse clear failed")
  require(consoleWriteString("\x1b[?25l\x1b[7m\xE4\xB8\xAD"),
    "UTF-8 reverse wide write failed")
  checkWideBoxCell(0'u64, 0'u64, false, bg, fg)
  checkWideBoxCell(1'u64, 0'u64, true, bg, fg)
  require(consoleWriteString("\x1b[0m"), "UTF-8 SGR reset failed")

  # Overwriting either half of a wide cell clears its partner.
  require(consoleClearScreen(), "UTF-8 overwrite cont clear failed")
  require(consoleWriteString("\x1b[?25l\xE4\xB8\xAD\x1b[1;2HX"),
    "wide continuation overwrite failed")
  checkCellPixels(0'u64, 0'u64, ' ', fg, bg, false)
  checkCellPixels(1'u64, 0'u64, 'X', fg, bg, false)
  checkCellPixels(2'u64, 0'u64, ' ', fg, bg, false)

  require(consoleClearScreen(), "UTF-8 overwrite lead clear failed")
  require(consoleWriteString("\x1b[?25l\xE4\xB8\xAD\x1b[1;1HY"),
    "wide lead overwrite failed")
  checkCellPixels(0'u64, 0'u64, 'Y', fg, bg, false)
  checkCellPixels(1'u64, 0'u64, ' ', fg, bg, false)

  # A wide scalar at the last column wraps before drawing.
  require(consoleClearScreen(), "UTF-8 wrap clear failed")
  require(consoleWriteString("\x1b[?25l\x1b[1;999H\xE4\xB8\xAD"),
    "wide wrap write failed")
  layout = consoleLayout()
  require(layout.col == 2'u64 and layout.row == 1'u64,
    "wide last-column wrap position wrong")
  let cols = layout.cols
  checkCellPixels(cols - 1'u64, 0'u64, ' ', fg, bg, false)
  checkWideBoxCell(0'u64, 1'u64, false, fg, bg)
  checkWideBoxCell(1'u64, 1'u64, true, fg, bg)

  # Editing operations never leave orphan wide halves.
  require(consoleClearScreen(), "UTF-8 edit clear failed")
  require(consoleWriteString("\x1b[?25lA\xE4\xB8\xADB\x1b[1;2H\x1b[P"),
    "wide DCH write failed")
  checkCellPixels(0'u64, 0'u64, 'A', fg, bg, false)
  checkCellPixels(1'u64, 0'u64, ' ', fg, bg, false)
  checkCellPixels(2'u64, 0'u64, 'B', fg, bg, false)
  require(consoleClearScreen(), "UTF-8 ECH clear failed")
  require(consoleWriteString("\x1b[?25l\xE4\xB8\xAD\x1b[1;1H\x1b[X"),
    "wide ECH write failed")
  checkCellPixels(0'u64, 0'u64, ' ', fg, bg, false)
  checkCellPixels(1'u64, 0'u64, ' ', fg, bg, false)

  # Malformed bytes emit replacement and recover; ESC terminates a partial
  # sequence and still processes as a control byte.
  require(consoleClearScreen(), "UTF-8 malformed clear failed")
  require(consoleWriteString("\x1b[?25l\x80X"), "malformed byte write failed")
  layout = consoleLayout()
  require(layout.col == 2'u64, "malformed byte did not advance twice")
  checkCellPixels(0'u64, 0'u64, '?', fg, bg, false)
  checkCellPixels(1'u64, 0'u64, 'X', fg, bg, false)

  require(consoleClearScreen(), "UTF-8 ESC interrupt clear failed")
  require(consoleWriteString("\x1b[?25l\xE2\x82\x1b[2;1HF"),
    "ESC during UTF-8 write failed")
  layout = consoleLayout()
  require(layout.row == 1'u64 and layout.col == 1'u64,
    "ESC recovery cursor wrong")
  checkCellPixels(0'u64, 0'u64, '?', fg, bg, false)
  checkCellPixels(0'u64, 1'u64, 'F', fg, bg, false)

  require(consoleClearScreen(), "UTF-8 reset clear failed")
  require(consoleWriteString("\x1b[?25l\xE2\x1bcA"),
    "reset during UTF-8 write failed")
  checkCellPixels(0'u64, 0'u64, 'A', fg, bg, false)

  # UTF-8 bytes inside a CSI sequence are ignored, not decoded as output.
  require(consoleClearScreen(), "UTF-8 in CSI clear failed")
  require(consoleWriteString("\x1b[?25l\x1b[31\xC3\xA9mR"),
    "UTF-8 inside CSI write failed")
  checkCellPixels(0'u64, 0'u64, 'R', ConsolePalette[1], bg, false)
  require(consoleWriteString("\x1b[0m\x1b[H"), "UTF-8 CSI reset failed")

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

  checkAnsiFramebuffer()
  checkFullscreenFramebuffer()
  checkQueryAndModes()
  checkUtf8Framebuffer()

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
    checkAnsiModel()
    checkInputModeModel()
    checkUtf8Model()
  of 1:
    checkFramebufferConsole()
  of 2:
    checkSerialFallback()
  else:
    consoleTestFail("bad console test variant")
  discard serial.writeString("KATANA: CONSOLE OK\n")
  katanaHalt()
