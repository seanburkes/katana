## Line-discipline and terminal-signal self-test: pure canonical/raw editing
## model plus ring-3 /bin/ttyprobe attrs and signal checks.

import ./memory
import ./fs
import ./elf
import ./usermode
import ./tasks
import ./line
import ./serial

const
  KatanaLineTest {.intdefine.} = -1
  MaxWaitYields = 2_000_000

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: TTY FAIL: ")
  discard serial.writeString(reason)
  discard serial.writeString("\n")
  katanaHalt()

proc writeU64(value: uint64) =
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

proc require(cond: bool, reason: string) =
  if not cond:
    fail(reason)

proc feed(ld: var LineDiscipline, value: uint8): LineFeedResult =
  lineFeed(ld, value, result)

proc expectEchoChar(res: LineFeedResult, want: char, label: string) =
  if res.echoLen != 1'u32 or res.echo[0] != uint8(ord(want)):
    fail(label)

proc expectEchoBytes(res: LineFeedResult, want: static string,
    label: string) =
  if res.echoLen != uint32(want.len):
    fail(label)
  for i in 0 ..< want.len:
    if res.echo[int(i)] != uint8(ord(want[i])):
      fail(label)

proc expectRedrawEchoSuffix(res: LineFeedResult, initialBs: uint32,
    text: static string, blanks, trailingBs: uint32,
    suffix: static string, label: string) =
  let total = int(initialBs) + text.len + int(blanks) + int(trailingBs) +
    suffix.len
  if res.echoLen != uint32(total):
    fail(label)
  var pos = 0
  for i in 0 ..< int(initialBs):
    if res.echo[pos] != 8'u8:
      fail(label)
    inc pos
  for i in 0 ..< text.len:
    if res.echo[pos] != uint8(ord(text[i])):
      fail(label)
    inc pos
  for i in 0 ..< int(blanks):
    if res.echo[pos] != 32'u8:
      fail(label)
    inc pos
  for i in 0 ..< int(trailingBs):
    if res.echo[pos] != 8'u8:
      fail(label)
    inc pos
  for i in 0 ..< suffix.len:
    if res.echo[pos] != uint8(ord(suffix[i])):
      fail(label)
    inc pos

proc expectRedrawEcho(res: LineFeedResult, initialBs: uint32,
    text: static string, blanks, trailingBs: uint32, label: string) =
  expectRedrawEchoSuffix(res, initialBs, text, blanks, trailingBs, "", label)

proc expectPeekString(ld: var LineDiscipline, want: static string,
    label: string) =
  var buf: array[LineCookedSize, uint8]
  var got = 0'u64
  var event = 0'u64
  if not linePeek(ld, addr buf[0], uint64(sizeof(buf)), got, event):
    fail(label)
  if event != 0'u64 or got != uint64(want.len):
    fail(label)
  for i in 0 ..< want.len:
    if buf[i] != uint8(ord(want[i])):
      fail(label)
  lineConsume(ld, got)
  if lineHasInput(ld):
    fail(label)

proc testCanonicalBasics(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  require(ld.flags == TtyDefaultFlags, "default flags not canonical/echo/isig")
  for ch in "abc":
    let res = feed(ld, uint8(ord(ch)))
    expectEchoChar(res, ch, "print echo")
    require(res.eraseBackspaces == 0'u32 and res.event == leNone,
      "print unexpected erase/event")
  let nl = feed(ld, uint8(ord('\n')))
  expectEchoBytes(nl, "\n", "newline echo")
  expectPeekString(ld, "abc\n", "canonical line")
  require(ld.audit.lines == 1'u64 and ld.audit.bytesIn == 4'u64 and
      ld.audit.bytesOut == 4'u64, "canonical audit mismatch")

  # CR normalizes to NL and echoes NL.
  discard feed(ld, uint8(ord('x')))
  let cr = feed(ld, uint8(ord('\r')))
  expectEchoBytes(cr, "\n", "CR echo")
  expectPeekString(ld, "x\n", "CR normalized line")

  # Multiple completed lines stay ordered and each read stops at newline.
  for ch in "one\ntwo\n":
    discard feed(ld, uint8(ord(ch)))
  var buf: array[16, uint8]
  var got = 0'u64
  var event = 0'u64
  require(linePeek(ld, addr buf[0], 16'u64, got, event) and
    got == 4'u64 and buf[0] == uint8(ord('o')) and
    buf[3] == uint8(ord('\n')), "first multi-line read mismatch")
  lineConsume(ld, got)
  require(linePeek(ld, addr buf[0], 16'u64, got, event) and
    got == 4'u64 and buf[0] == uint8(ord('t')) and
    buf[3] == uint8(ord('\n')), "second multi-line read mismatch")
  lineConsume(ld, got)
  require(not lineHasInput(ld), "multi-line drain left data")

  # Partial read of one line keeps the remainder available.
  for ch in "hello\n":
    discard feed(ld, uint8(ord(ch)))
  require(linePeek(ld, addr buf[0], 2'u64, got, event) and
    got == 2'u64 and buf[0] == uint8(ord('h')) and
    buf[1] == uint8(ord('e')), "partial read prefix mismatch")
  lineConsume(ld, got)
  expectPeekString(ld, "llo\n", "partial read remainder")
  result = ld.audit

proc testEditingEofAndOverflow(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  for ch in "abx":
    discard feed(ld, uint8(ord(ch)))
  let bs = feed(ld, 127'u8)
  require(bs.eraseBackspaces == 1'u32 and bs.echoLen == 0'u32 and
    bs.event == leNone, "DEL erase mismatch")
  discard feed(ld, uint8(ord('c')))
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "abc\n", "backspace edit result")
  require(ld.audit.erases == 1'u64, "erase audit mismatch")

  for ch in "junk":
    discard feed(ld, uint8(ord(ch)))
  let ku = feed(ld, 21'u8)
  require(ku.eraseBackspaces == 4'u32 and ku.echoLen == 0'u32,
    "Ctrl-U erase count mismatch")
  discard feed(ld, uint8(ord('o')))
  discard feed(ld, uint8(ord('k')))
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "ok\n", "Ctrl-U line kill result")
  require(ld.audit.lineKills == 1'u64, "line kill audit mismatch")

  # Overflow is bounded and can be cleared by Ctrl-U.
  for i in 0 ..< LineEditSize + 8:
    discard feed(ld, uint8(ord('a')))
  require(ld.audit.overflows >= 8'u64, "line overflow not counted")
  discard feed(ld, 21'u8)
  discard feed(ld, uint8(ord('z')))
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "z\n", "overflow recovery result")

  # Ctrl-D on an empty line yields a zero-length event.
  let eofEmpty = feed(ld, 4'u8)
  require(eofEmpty.echoLen == 0'u32 and eofEmpty.event == leNone,
    "Ctrl-D echoed or raised event")
  var buf: array[8, uint8]
  var got = 0'u64
  var event = 0'u64
  require(linePeek(ld, addr buf[0], 8'u64, got, event) and
    got == 0'u64 and event == 1'u64, "empty Ctrl-D event mismatch")
  lineConsumeEvent(ld)
  require(not lineHasInput(ld), "Ctrl-D event not consumed")

  # Ctrl-D after partial input flushes that line without a newline.
  for ch in "part":
    discard feed(ld, uint8(ord(ch)))
  discard feed(ld, 4'u8)
  expectPeekString(ld, "part", "partial line Ctrl-D flush")
  require(ld.audit.eofs == 2'u64, "EOF audit mismatch")
  result = ld.audit

proc testInterruptAndFlags(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  discard feed(ld, uint8(ord('a')))
  let intr = feed(ld, 3'u8)
  require(intr.event == leSigInt, "Ctrl-C did not raise SIGINT event")
  expectEchoBytes(intr, "^C\n", "Ctrl-C echo")
  require(intr.eraseBackspaces == 0'u32, "Ctrl-C unexpected erase")
  var buf: array[8, uint8]
  var got = 0'u64
  var event = 0'u64
  require(linePeek(ld, addr buf[0], 8'u64, got, event) and
    got == 0'u64 and event == 1'u64, "Ctrl-C interrupt event mismatch")
  lineConsumeEvent(ld)
  require(not lineHasInput(ld), "Ctrl-C left buffered line")
  require(ld.audit.interrupts == 1'u64, "interrupt audit mismatch")

  let susp = feed(ld, 26'u8)
  require(susp.event == leSigTstp, "Ctrl-Z did not raise SIGTSTP event")
  expectEchoBytes(susp, "^Z\n", "Ctrl-Z echo")
  require(linePeek(ld, addr buf[0], 8'u64, got, event) and
    got == 0'u64 and event == 1'u64, "Ctrl-Z suspend event mismatch")
  lineConsumeEvent(ld)
  require(not lineHasInput(ld), "Ctrl-Z left buffered line")
  require(ld.audit.suspends == 1'u64, "suspend audit mismatch")

  require(not lineSetFlags(ld, TtyFlagMask or 8'u64),
    "unknown tty flag accepted")
  require(ld.flags == TtyDefaultFlags, "invalid flag set changed flags")
  require(lineSetFlags(ld, TtyIcanon or TtyEcho), "valid flag set failed")
  let noSig = feed(ld, 3'u8)
  require(noSig.event == leNone, "Ctrl-C signalled with ISIG off")
  require(ld.audit.interrupts == 1'u64, "ISIG-off Ctrl-C changed audit")
  require(lineSetFlags(ld, 0'u64), "raw flag set failed")
  require(ld.flags == 0'u64, "raw flags not stored")
  require(not lineIsCanonical(ld), "raw mode still canonical")
  result = ld.audit

proc feedSeq(ld: var LineDiscipline, s: static string): LineFeedResult =
  for i in 0 ..< s.len:
    result = feed(ld, uint8(ord(s[i])))

proc testCursorEditing(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)

  # Left moves into the line; mid-line insertion redraws with the cursor
  # returned to the insertion column; End returns to the tail.
  discard feedSeq(ld, "ac")
  var res = feedSeq(ld, "\x1b[D")
  expectEchoBytes(res, "\x08\x08ac\x08", "cursor Left redraw echo")
  require(res.eraseBackspaces == 0'u32, "cursor Left used compact erase")
  res = feed(ld, uint8(ord('b')))
  expectEchoBytes(res, "\x08abc\x08", "mid-line insert redraw echo")
  res = feedSeq(ld, "\x1b[F")
  expectEchoBytes(res, "\x08\x08abc", "cursor End redraw echo")
  res = feed(ld, uint8(ord('d')))
  expectEchoChar(res, 'd', "end insert after End not compact")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "abcd\n", "cursor insert line result")
  require(ld.audit.cursorMoves == 2'u64, "cursor move audit mismatch")
  require(ld.audit.erases == 0'u64, "cursor insert counted erases")

  # Home, Right, Delete remove the scalar at the cursor and redraw the shorter
  # line with blank tail cells.
  discard feedSeq(ld, "abc")
  res = feedSeq(ld, "\x1b[H")
  expectEchoBytes(res, "\x08\x08\x08abc\x08\x08\x08", "Home redraw echo")
  res = feedSeq(ld, "\x1b[C")
  expectEchoBytes(res, "abc\x08\x08", "Right redraw echo")
  res = feedSeq(ld, "\x1b[3~")
  expectEchoBytes(res, "\x08ac \x08\x08", "Delete redraw echo")
  require(ld.audit.erases == 1'u64, "Delete did not count an erase")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "ac\n", "Delete line result")

  # Mid-line Backspace removes the scalar before the cursor and blanks the
  # trailing cell.
  discard feedSeq(ld, "abc")
  res = feedSeq(ld, "\x1b[D")
  expectEchoBytes(res, "\x08\x08\x08abc\x08", "Left from end redraw echo")
  res = feed(ld, 127'u8)
  expectEchoBytes(res, "\x08\x08ac \x08\x08", "mid-line Backspace redraw echo")
  require(ld.audit.erases == 2'u64, "mid-line Backspace erase audit")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "ac\n", "mid-line Backspace line result")

  # Cursor movement and Delete cross a wide scalar using column widths, not
  # byte or scalar counts.
  discard feedSeq(ld, "A\xe4\xb8\xadB")
  res = feedSeq(ld, "\x1b[H")
  expectEchoBytes(res, "\x08\x08\x08\x08A\xe4\xb8\xadB\x08\x08\x08\x08",
    "wide Home redraw echo")
  res = feedSeq(ld, "\x1b[C")
  expectEchoBytes(res, "A\xe4\xb8\xadB\x08\x08\x08", "wide Right redraw echo")
  res = feedSeq(ld, "\x1b[3~")
  expectEchoBytes(res, "\x08AB  \x08\x08\x08", "wide Delete redraw echo")
  require(ld.audit.erases == 3'u64, "wide Delete erase audit")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "AB\n", "wide Delete line result")

  # Ctrl-U from the middle kills only the prefix before the cursor, leaves the
  # suffix, and moves the cursor to column zero; end-of-line Ctrl-U keeps
  # compact eraseBackspaces and clears the line.
  discard feedSeq(ld, "abc")
  discard feedSeq(ld, "\x1b[H")
  discard feedSeq(ld, "\x1b[C")
  res = feed(ld, 21'u8)
  expectEchoBytes(res, "\x08bc \x08\x08\x08",
    "mid-line Ctrl-U prefix redraw echo")
  require(ld.audit.lineKills == 1'u64, "mid-line Ctrl-U kill audit")
  res = feedSeq(ld, "\x1b[F")
  expectEchoBytes(res, "bc", "End after Ctrl-U redraw echo")
  discard feed(ld, uint8(ord('z')))
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "bcz\n", "mid-line Ctrl-U line result")

  # Tilde forms and Home/End aliases move the cursor.
  discard feedSeq(ld, "xy")
  res = feedSeq(ld, "\x1b[1~")
  expectEchoBytes(res, "\x08\x08xy\x08\x08", "1~ Home redraw echo")
  res = feedSeq(ld, "\x1b[4~")
  expectEchoBytes(res, "xy", "4~ End redraw echo")
  res = feedSeq(ld, "\x1b[7~")
  expectEchoBytes(res, "\x08\x08xy\x08\x08", "7~ Home redraw echo")
  res = feedSeq(ld, "\x1b[8~")
  expectEchoBytes(res, "xy", "8~ End redraw echo")
  discard feed(ld, uint8(ord('z')))
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "xyz\n", "Home/End alias line result")

  # Unsupported/lone/truncated escape sequences are ignored without inserting
  # their payload; the following key/control still works.
  discard feed(ld, uint8(ord('a')))
  discard feed(ld, 27'u8)
  res = feed(ld, uint8(ord('q')))
  expectEchoChar(res, 'q', "lone ESC did not replay printable")
  require(ld.audit.escapesIgnored == 1'u64, "lone ESC ignored audit mismatch")
  res = feedSeq(ld, "\x1b[2J")
  require(res.echoLen == 0'u32 and ld.audit.escapesIgnored == 2'u64,
    "unsupported CSI inserted or not audited")
  res = feedSeq(ld, "\x1b[?25h")
  require(res.echoLen == 0'u32 and ld.audit.escapesIgnored == 3'u64,
    "parameterized CSI inserted or not audited")
  discard feed(ld, 27'u8)
  discard feed(ld, uint8(ord('[')))
  res = feed(ld, uint8(ord('\n')))
  expectEchoBytes(res, "\n", "truncated CSI newline echo")
  require(ld.audit.escapesIgnored == 4'u64,
    "truncated CSI newline ignored audit mismatch")
  expectPeekString(ld, "aq\n", "escape recovery line result")

  discard feed(ld, uint8(ord('x')))
  discard feed(ld, 27'u8)
  discard feed(ld, uint8(ord('[')))
  res = feed(ld, 3'u8)
  require(res.event == leSigInt and ld.audit.escapesIgnored == 5'u64,
    "truncated CSI Ctrl-C did not replay signal")
  expectEchoBytes(res, "^C\n", "truncated CSI Ctrl-C echo")
  var tmp: array[8, uint8]
  var got = 0'u64
  var event = 0'u64
  require(linePeek(ld, addr tmp[0], 8'u64, got, event) and
    got == 0'u64 and event == 1'u64, "truncated CSI Ctrl-C event mismatch")
  lineConsumeEvent(ld)
  # Overflowed/unknown numeric CSI is ignored silently.
  res = feedSeq(ld, "\x1b[999999999~")
  require(res.echoLen == 0'u32 and ld.audit.escapesIgnored == 6'u64,
    "overflowed CSI parameter not ignored/audited")

  # Leaving canonical mode discards a pending escape sequence so the next
  # ASCII byte is edited normally.
  discard feed(ld, 27'u8)
  discard feed(ld, uint8(ord('[')))
  require(lineSetFlags(ld, 0'u64), "escape test raw flag set failed")
  require(lineSetFlags(ld, TtyDefaultFlags), "escape test canonical set failed")
  res = feed(ld, uint8(ord('Z')))
  expectEchoChar(res, 'Z', "raw roundtrip did not clear pending CSI")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "Z\n", "raw roundtrip escape line result")
  result = ld.audit

proc testHistory(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  for ch in "one\n":
    discard feed(ld, uint8(ord(ch)))
  expectPeekString(ld, "one\n", "history first submit")
  for ch in "two\n":
    discard feed(ld, uint8(ord(ch)))
  expectPeekString(ld, "two\n", "history second submit")

  # A draft is saved on the first Up and restored after walking back down.
  discard feedSeq(ld, "dr")
  var res = feedSeq(ld, "\x1b[A")
  expectEchoBytes(res, "\x08\x08two", "history Up newest redraw echo")
  require(ld.audit.historyRecalls == 1'u64, "history Up recall audit")
  res = feedSeq(ld, "\x1b[A")
  expectEchoBytes(res, "\x08\x08\x08one", "history Up older redraw echo")
  require(ld.audit.historyRecalls == 2'u64, "history second Up recall audit")
  res = feedSeq(ld, "\x1b[A")
  require(res.echoLen == 0'u32 and ld.audit.historyRecalls == 2'u64,
    "history Up past oldest was not a no-op")
  res = feedSeq(ld, "\x1b[B")
  expectEchoBytes(res, "\x08\x08\x08two", "history Down newer redraw echo")
  require(ld.audit.historyRecalls == 3'u64, "history Down recall audit")
  res = feedSeq(ld, "\x1b[B")
  expectEchoBytes(res, "\x08\x08\x08dr \x08", "history Down draft redraw echo")
  require(ld.audit.historyRecalls == 4'u64, "history draft restore audit")
  res = feedSeq(ld, "\x1b[B")
  require(res.echoLen == 0'u32 and ld.audit.historyRecalls == 4'u64,
    "history Down past draft was not a no-op")

  # Editing a recalled line leaves browsing; a following Down is silent and a
  # new Up saves the edited line as the next draft.
  res = feedSeq(ld, "\x1b[A")
  expectEchoBytes(res, "\x08\x08two", "history re-enter redraw echo")
  res = feed(ld, 127'u8)
  require(res.eraseBackspaces == 1'u32 and res.echoLen == 0'u32,
    "history recalled Backspace not compact")
  res = feedSeq(ld, "\x1b[B")
  require(res.echoLen == 0'u32, "Down after editing recalled line was not silent")
  res = feedSeq(ld, "\x1b[A")
  expectEchoBytes(res, "\x08\x08two", "history re-browse newest echo")
  res = feedSeq(ld, "\x1b[B")
  expectEchoBytes(res, "\x08\x08\x08tw \x08", "history edited draft restore echo")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "tw\n", "history edited draft line result")

  result = ld.audit

proc testHistoryUtf8(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  discard feedSeq(ld, "A\xc3\xa9\n")
  expectPeekString(ld, "A\xc3\xa9\n", "history UTF-8 submit")
  var res = feedSeq(ld, "\x1b[A")
  expectEchoBytes(res, "A\xc3\xa9", "history UTF-8 Recall echo")
  res = feedSeq(ld, "\x1b[D")
  expectEchoBytes(res, "\x08\x08A\xc3\xa9\x08", "history UTF-8 Left echo")
  res = feed(ld, uint8(ord('x')))
  expectEchoBytes(res, "\x08Ax\xc3\xa9\x08", "history UTF-8 insert echo")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "Ax\xc3\xa9\n", "history UTF-8 edit line result")
  result = ld.audit

proc testHistoryRing(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  for i in 0 ..< 10:
    discard feed(ld, uint8(ord('0') + uint8(i)))
    discard feed(ld, uint8(ord('\n')))
  var res = feedSeq(ld, "\x1b[A")
  expectEchoChar(res, '9', "history ring newest mismatch")
  for d in countdown(8, 2):
    res = feedSeq(ld, "\x1b[A")
    require(res.echoLen == 2'u32 and res.echo[0] == 8'u8 and
        res.echo[1] == uint8(ord('0') + uint8(d)),
      "history ring older mismatch")
  res = feedSeq(ld, "\x1b[A")
  require(res.echoLen == 0'u32, "history ring retained more than 8 entries")
  result = ld.audit

proc testKillAndYank(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)

  # Ctrl-W at end erases the trailing word compactly; a second Ctrl-W removes
  # the word plus the connecting space before it.
  discard feedSeq(ld, "echo hello world")
  var res = feed(ld, 23'u8)
  require(res.eraseBackspaces == 5'u32 and res.echoLen == 0'u32,
    "Ctrl-W end erase count mismatch")
  require(ld.audit.wordErases == 1'u64, "first Ctrl-W audit mismatch")
  res = feed(ld, 23'u8)
  require(res.eraseBackspaces == 6'u32 and res.echoLen == 0'u32,
    "second Ctrl-W erase count mismatch")
  require(ld.audit.wordErases == 2'u64, "second Ctrl-W audit mismatch")
  discard feed(ld, uint8(ord('x')))
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "echo x\n", "Ctrl-W line result")

  # Ctrl-W mid-line removes the word and trailing whitespace before the
  # cursor, redraws the shorter line, and blanks the old tail.
  discard feedSeq(ld, "ab cd")
  discard feedSeq(ld, "\x1b[H")
  for i in 0 ..< 3:
    discard feedSeq(ld, "\x1b[C")
  res = feed(ld, 23'u8)
  expectEchoBytes(res, "\x08\x08\x08cd   \x08\x08\x08\x08\x08",
    "mid-line Ctrl-W redraw echo")
  require(ld.audit.wordErases == 3'u64, "mid-line Ctrl-W audit mismatch")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "cd\n", "mid-line Ctrl-W line result")

  # A wide scalar word erases its full display width.
  discard feedSeq(ld, "A\xe4\xb8\xadB")
  res = feed(ld, 23'u8)
  require(res.eraseBackspaces == 4'u32 and res.echoLen == 0'u32,
    "wide Ctrl-W erase count mismatch")
  require(ld.audit.wordErases == 4'u64, "wide Ctrl-W audit mismatch")
  discard feedSeq(ld, "ok\n")
  expectPeekString(ld, "ok\n", "wide Ctrl-W line result")

  # Ctrl-K kills the suffix at the cursor and Ctrl-Y yanks it back at the end.
  discard feedSeq(ld, "abcdef")
  discard feedSeq(ld, "\x1b[D")
  discard feedSeq(ld, "\x1b[D")
  res = feed(ld, 11'u8)
  expectEchoBytes(res, "\x08\x08\x08\x08abcd  \x08\x08",
    "Ctrl-K suffix redraw echo")
  require(ld.audit.tailKills == 1'u64, "Ctrl-K audit mismatch")
  res = feed(ld, 25'u8)
  expectEchoBytes(res, "\x08\x08\x08\x08abcdef", "Ctrl-Y end redraw echo")
  require(ld.audit.yanks == 1'u64, "first Ctrl-Y audit mismatch")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "abcdef\n", "Ctrl-K/Ctrl-Y end line result")

  # Ctrl-U kills only the prefix at the cursor; the kill buffer survives
  # submission and Ctrl-Y inserts it at the start and in the middle.
  discard feedSeq(ld, "abcdef")
  discard feedSeq(ld, "\x1b[H")
  for i in 0 ..< 2:
    discard feedSeq(ld, "\x1b[C")
  res = feed(ld, 21'u8)
  expectEchoBytes(res, "\x08\x08cdef  \x08\x08\x08\x08\x08\x08",
    "Ctrl-U prefix redraw echo")
  require(ld.audit.lineKills == 1'u64, "Ctrl-U prefix kill audit mismatch")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "cdef\n", "Ctrl-U prefix line result")
  discard feedSeq(ld, "zz")
  discard feedSeq(ld, "\x1b[H")
  res = feed(ld, 25'u8)
  expectEchoBytes(res, "abzz\x08\x08", "Ctrl-Y at start redraw echo")
  require(ld.audit.yanks == 2'u64, "second Ctrl-Y audit mismatch")
  res = feed(ld, 25'u8)
  expectEchoBytes(res, "\x08\x08ababzz\x08\x08", "Ctrl-Y mid redraw echo")
  require(ld.audit.yanks == 3'u64, "third Ctrl-Y audit mismatch")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "ababzz\n", "Ctrl-Y insert line result")

  # Ctrl-A/E/B/F move the cursor like Home/End/Left/Right.
  discard feedSeq(ld, "ab")
  res = feed(ld, 1'u8)
  expectEchoBytes(res, "\x08\x08ab\x08\x08", "Ctrl-A redraw echo")
  res = feed(ld, 6'u8)
  expectEchoBytes(res, "ab\x08", "Ctrl-F redraw echo")
  res = feed(ld, 2'u8)
  expectEchoBytes(res, "\x08ab\x08\x08", "Ctrl-B redraw echo")
  res = feed(ld, 5'u8)
  expectEchoBytes(res, "ab", "Ctrl-E redraw echo")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "ab\n", "control motion line result")

  # A kill during history browsing leaves browse mode.
  discard feedSeq(ld, "xyz")
  discard feedSeq(ld, "\x1b[A")
  res = feed(ld, 23'u8)
  require(res.eraseBackspaces == 2'u32, "history browse Ctrl-W erase mismatch")
  require(ld.audit.wordErases == 5'u64, "history browse Ctrl-W audit mismatch")
  res = feedSeq(ld, "\x1b[B")
  require(res.echoLen == 0'u32, "Down after browse kill was not silent")
  discard feed(ld, uint8(ord('\n')))

  result = ld.audit

proc testKillYankEdges(): LineAudit =
  # Empty kill ring is a no-op; an overflowed yank inserts nothing and does
  # not count as a yank.
  var ld: LineDiscipline
  lineInit(ld)
  var res = feedSeq(ld, "\x1by")
  require(res.echoLen == 0'u32 and ld.audit.yankPops == 0'u64,
    "Alt-Y without yank changed state")
  discard feed(ld, uint8(ord('x')))
  res = feed(ld, 25'u8)
  require(res.echoLen == 0'u32 and ld.audit.yanks == 0'u64 and
      ld.audit.overflows == 0'u64, "empty kill ring yank changed state")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "x\n", "empty yank line result")
  discard feedSeq(ld, "hello")
  res = feed(ld, 21'u8)
  require(res.eraseBackspaces == 5'u32, "kill ring setup Ctrl-U mismatch")
  for i in 0 ..< 252:
    discard feed(ld, uint8(ord('a')))
  let overBefore = ld.audit.overflows
  res = feed(ld, 25'u8)
  require(res.echoLen == 0'u32 and res.eraseBackspaces == 0'u32 and
      ld.audit.overflows == overBefore + 1'u64 and ld.audit.yanks == 0'u64,
    "overflowed yank not rejected whole")
  discard feed(ld, uint8(ord('\n')))
  var bigBuf: array[LineCookedSize, uint8]
  var got = 0'u64
  var event = 0'u64
  require(linePeek(ld, addr bigBuf[0], uint64(sizeof(bigBuf)), got, event) and
      got == 253'u64, "overflowed yank line was not preserved")
  for i in 0 ..< 252:
    require(bigBuf[i] == uint8(ord('a')), "overflowed yank corrupted line")
  require(bigBuf[252] == uint8(ord('\n')), "overflowed yank newline missing")
  lineConsume(ld, got)
  result = ld.audit

proc testWordMotion(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  discard feedSeq(ld, "one two three")

  var res = feedSeq(ld, "\x1bb")
  expectRedrawEcho(res, 13'u32, "one two three", 0'u32, 5'u32,
    "Alt-B three redraw echo")
  require(ld.audit.cursorMoves == 1'u64 and ld.audit.wordMoves == 1'u64,
    "Alt-B first move audit mismatch")
  res = feedSeq(ld, "\x1bb")
  expectRedrawEcho(res, 8'u32, "one two three", 0'u32, 9'u32,
    "Alt-B two redraw echo")
  require(ld.audit.cursorMoves == 2'u64 and ld.audit.wordMoves == 2'u64,
    "Alt-B second move audit mismatch")
  res = feedSeq(ld, "\x1bf")
  expectRedrawEcho(res, 4'u32, "one two three", 0'u32, 6'u32,
    "Alt-F two redraw echo")
  res = feedSeq(ld, "\x1bf")
  expectRedrawEcho(res, 7'u32, "one two three", 0'u32, 0'u32,
    "Alt-F three redraw echo")
  res = feedSeq(ld, "\x1bf")
  require(res.echoLen == 0'u32 and ld.audit.cursorMoves == 4'u64 and
      ld.audit.wordMoves == 4'u64, "Alt-F at end was not a no-op")
  res = feedSeq(ld, "\x1b[1;5D")
  expectRedrawEcho(res, 13'u32, "one two three", 0'u32, 5'u32,
    "Ctrl-Left redraw echo")
  res = feedSeq(ld, "\x1b[1;5C")
  expectRedrawEcho(res, 8'u32, "one two three", 0'u32, 0'u32,
    "Ctrl-Right redraw echo")
  require(ld.audit.cursorMoves == 6'u64 and ld.audit.wordMoves == 6'u64,
    "Ctrl-Left/Right move audit mismatch")

  discard feedSeq(ld, "\x1b[H")
  res = feedSeq(ld, "\x1b[1;5D")
  require(res.echoLen == 0'u32 and ld.audit.wordMoves == 6'u64,
    "Ctrl-Left at start was not a no-op")
  res = feedSeq(ld, "\x1b[1;5C")
  expectRedrawEcho(res, 0'u32, "one two three", 0'u32, 10'u32,
    "Ctrl-Right from start redraw echo")
  require(ld.audit.wordMoves == 7'u64, "Ctrl-Right word move audit mismatch")
  res = feedSeq(ld, "\x1bb")
  expectRedrawEcho(res, 3'u32, "one two three", 0'u32, 13'u32,
    "Alt-B to start redraw echo")
  require(ld.audit.wordMoves == 8'u64, "Alt-B to start audit mismatch")
  discard feedSeq(ld, "\n")
  expectPeekString(ld, "one two three\n", "word motion line result")

  # Wide scalars use display cells for redraw while word boundaries stay scalar
  # runs.
  discard feedSeq(ld, "A\xe4\xb8\xadB")
  res = feedSeq(ld, "\x1bb")
  expectRedrawEcho(res, 4'u32, "A\xe4\xb8\xadB", 0'u32, 4'u32,
    "wide Alt-B redraw echo")
  require(ld.audit.wordMoves == 9'u64, "wide Alt-B audit mismatch")
  res = feedSeq(ld, "\x1bf")
  expectRedrawEcho(res, 0'u32, "A\xe4\xb8\xadB", 0'u32, 0'u32,
    "wide Alt-F redraw echo")
  require(ld.audit.wordMoves == 10'u64, "wide Alt-F audit mismatch")
  res = feed(ld, 21'u8)
  require(res.eraseBackspaces == 4'u32, "wide word line cleanup Ctrl-U mismatch")
  result = ld.audit

proc testWordKillAndCoalescing(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  discard feedSeq(ld, "one two three")
  discard feedSeq(ld, "\x1b[H")

  var res = feedSeq(ld, "\x1bd")
  expectRedrawEcho(res, 0'u32, " two three", 3'u32, 13'u32,
    "Alt-D one redraw echo")
  require(ld.audit.wordKills == 1'u64, "first Alt-D audit mismatch")
  res = feedSeq(ld, "\x1bd")
  expectRedrawEcho(res, 0'u32, " three", 4'u32, 10'u32,
    "Alt-D two redraw echo")
  require(ld.audit.wordKills == 2'u64 and ld.audit.killCoalesces == 1'u64,
    "second Alt-D coalesce audit mismatch")
  res = feed(ld, 25'u8)
  expectRedrawEcho(res, 0'u32, "one two three", 0'u32, 6'u32,
    "coalesced forward Ctrl-Y redraw echo")
  require(ld.audit.yanks == 1'u64, "coalesced forward Ctrl-Y audit mismatch")
  res = feedSeq(ld, "\x1by")
  require(res.echoLen == 0'u32 and ld.audit.yankPops == 0'u64,
    "one-entry Alt-Y was not a no-op")
  discard feedSeq(ld, "\n")
  expectPeekString(ld, "one two three\n", "forward coalesce line result")

  # Backward kills prepend into the newest entry; yanking at the cursor
  # restores the phrase in order.
  discard feedSeq(ld, "one two three")
  res = feed(ld, 23'u8)
  require(res.eraseBackspaces == 5'u32 and res.echoLen == 0'u32,
    "backward coalesce first Ctrl-W echo mismatch")
  res = feed(ld, 23'u8)
  require(res.eraseBackspaces == 4'u32 and res.echoLen == 0'u32,
    "backward coalesce second Ctrl-W echo mismatch")
  require(ld.audit.wordErases == 2'u64 and ld.audit.killCoalesces == 2'u64,
    "backward coalesce audit mismatch")
  res = feed(ld, 25'u8)
  expectRedrawEcho(res, 4'u32, "one two three", 0'u32, 0'u32,
    "coalesced backward Ctrl-Y redraw echo")
  require(ld.audit.yanks == 2'u64, "coalesced backward Ctrl-Y audit mismatch")
  discard feedSeq(ld, "\n")
  expectPeekString(ld, "one two three\n", "backward coalesce line result")
  result = ld.audit

proc testKillRingAndYankPop(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  discard feedSeq(ld, "gamma")
  discard feed(ld, 21'u8)
  discard feedSeq(ld, "beta")
  discard feed(ld, 21'u8)
  discard feedSeq(ld, "alpha")
  discard feed(ld, 21'u8)

  # The ring holds gamma, beta (older), alpha (newest). Ctrl-Y inserts the
  # newest and Alt-Y replaces only that inserted range with older entries,
  # wrapping back to newest.
  discard feedSeq(ld, "x")
  var res = feed(ld, 25'u8)
  expectRedrawEcho(res, 1'u32, "xalpha", 0'u32, 0'u32,
    "kill ring Ctrl-Y redraw echo")
  require(ld.audit.yanks == 1'u64, "kill ring Ctrl-Y audit mismatch")
  res = feedSeq(ld, "\x1by")
  expectRedrawEcho(res, 6'u32, "xbeta", 1'u32, 1'u32,
    "Alt-Y beta redraw echo")
  res = feedSeq(ld, "\x1by")
  expectRedrawEcho(res, 5'u32, "xgamma", 0'u32, 0'u32,
    "Alt-Y gamma redraw echo")
  res = feedSeq(ld, "\x1by")
  expectRedrawEcho(res, 6'u32, "xalpha", 0'u32, 0'u32,
    "Alt-Y wrap alpha redraw echo")
  require(ld.audit.yankPops == 3'u64, "Alt-Y pop audit mismatch")

  # Typing breaks the yank sequence, so Alt-Y no longer replaces anything.
  discard feedSeq(ld, "z")
  res = feedSeq(ld, "\x1by")
  require(res.echoLen == 0'u32 and ld.audit.yankPops == 3'u64,
    "Alt-Y after typing was not a no-op")
  discard feedSeq(ld, "\n")
  expectPeekString(ld, "xalphaz\n", "kill ring active line result")

  # Yanking mid-line leaves the suffix intact while Alt-Y replaces only the
  # yanked prefix.
  discard feedSeq(ld, "cd")
  discard feedSeq(ld, "\x1b[H")
  res = feed(ld, 25'u8)
  expectRedrawEcho(res, 0'u32, "alphacd", 0'u32, 2'u32,
    "mid-line Ctrl-Y redraw echo")
  res = feedSeq(ld, "\x1by")
  expectRedrawEcho(res, 5'u32, "betacd", 1'u32, 3'u32,
    "mid-line Alt-Y redraw echo")
  discard feedSeq(ld, "\n")
  expectPeekString(ld, "betacd\n", "mid-line yank-pop line result")

  # A cursor move breaks kill coalescing, so each kill becomes its own entry.
  discard feedSeq(ld, "a b")
  discard feed(ld, 23'u8)
  discard feed(ld, 2'u8)
  discard feed(ld, 23'u8)
  res = feed(ld, 25'u8)
  require(res.echoLen > 0'u32, "motion-separated Ctrl-Y did not echo")
  discard feedSeq(ld, "\n")
  expectPeekString(ld, "a \n", "motion break coalescing line result")
  result = ld.audit

proc testKillRingBound(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  for i in 0 ..< 9:
    let ch = uint8(ord('1') + uint8(i))
    discard feed(ld, ch)
    discard feed(ld, 21'u8)

  # Entry '1' is the oldest and was dropped; the ring keeps '9'..'2'.
  discard feedSeq(ld, "x")
  var res = feed(ld, 25'u8)
  expectRedrawEcho(res, 1'u32, "x9", 0'u32, 0'u32,
    "bounded ring newest Ctrl-Y echo")
  for d in countdown(8, 2):
    res = feedSeq(ld, "\x1by")
    var want: array[2, uint8]
    want[0] = uint8(ord('x'))
    want[1] = uint8(ord('0') + uint8(d))
    if res.echoLen != 4'u32 or res.echo[0] != 8'u8 or
        res.echo[1] != 8'u8 or res.echo[2] != want[0] or
        res.echo[3] != want[1]:
      fail("bounded ring Alt-Y echo")
  res = feedSeq(ld, "\x1by")
  expectRedrawEcho(res, 2'u32, "x9", 0'u32, 0'u32,
    "bounded ring wrap Ctrl-Y echo")
  require(ld.audit.yankPops == 8'u64, "bounded ring yank-pop audit mismatch")
  result = ld.audit

proc testYankPopOverflow(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  for i in 0 ..< 250:
    discard feed(ld, uint8(ord('a')))
  discard feed(ld, 21'u8)
  discard feedSeq(ld, "hi")
  discard feed(ld, 21'u8)
  for i in 0 ..< 252:
    discard feed(ld, uint8(ord('x')))
  var res = feed(ld, 25'u8)
  require(res.echoLen > 0'u32 and ld.audit.yanks == 1'u64,
    "yank-pop overflow setup Ctrl-Y mismatch")
  let overBefore = ld.audit.overflows
  res = feedSeq(ld, "\x1by")
  require(res.echoLen == 0'u32 and res.eraseBackspaces == 0'u32 and
      ld.audit.overflows == overBefore + 1'u64 and ld.audit.yankPops == 0'u64,
    "overflowed yank-pop not rejected whole")
  discard feed(ld, uint8(ord('\n')))
  var bigBuf: array[LineCookedSize, uint8]
  var got = 0'u64
  var event = 0'u64
  require(linePeek(ld, addr bigBuf[0], uint64(sizeof(bigBuf)), got, event) and
      got == 255'u64, "overflowed yank-pop line length mismatch")
  for i in 0 ..< 252:
    require(bigBuf[i] == uint8(ord('x')), "overflowed yank-pop corrupted line")
  require(bigBuf[252] == uint8(ord('h')) and bigBuf[253] == uint8(ord('i')) and
      bigBuf[254] == uint8(ord('\n')),
    "overflowed yank-pop did not preserve old yank")
  lineConsume(ld, got)
  result = ld.audit

proc testReverseSearchDisplayAndCancel(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  discard feedSeq(ld, "alpha one\n")
  expectPeekString(ld, "alpha one\n", "reverse search history one")
  discard feedSeq(ld, "beta two\n")
  expectPeekString(ld, "beta two\n", "reverse search history two")
  discard feedSeq(ld, "gamma three\n")
  expectPeekString(ld, "gamma three\n", "reverse search history three")
  discard feedSeq(ld, "draft")

  var res = feedSeq(ld, "\x12")
  expectRedrawEcho(res, 5'u32, "(reverse-i-search) '': gamma three",
    0'u32, 0'u32, "reverse search empty newest")
  require(ld.audit.reverseSearches == 1'u64 and
      ld.audit.searchCancels == 0'u64, "reverse search enter audit")
  res = feedSeq(ld, "\x12")
  expectRedrawEcho(res, 34'u32, "(reverse-i-search) '': beta two",
    3'u32, 3'u32, "reverse search repeat older")
  require(ld.audit.reverseSearches == 2'u64, "reverse search repeat audit")
  res = feedSeq(ld, "\x12")
  expectRedrawEcho(res, 31'u32, "(reverse-i-search) '': alpha one",
    0'u32, 0'u32, "reverse search repeat oldest")
  require(ld.audit.reverseSearches == 3'u64, "reverse search oldest audit")
  res = feedSeq(ld, "\x12")
  require(res.echoLen == 0'u32 and ld.audit.reverseSearches == 3'u64,
    "reverse search past oldest was not a no-op")
  res = feed(ld, 7'u8)
  expectRedrawEcho(res, 32'u32, "draft", 27'u32, 27'u32,
    "reverse search cancel restores draft")
  require(ld.audit.searchCancels == 1'u64, "reverse search cancel audit")
  discard feedSeq(ld, "\n")
  expectPeekString(ld, "draft\n", "reverse search draft intact after cancel")
  result = ld.audit

proc testReverseSearchQueryAndFailure(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  discard feedSeq(ld, "echo one\n")
  expectPeekString(ld, "echo one\n", "reverse query history one")
  discard feedSeq(ld, "echo two\n")
  expectPeekString(ld, "echo two\n", "reverse query history two")
  discard feedSeq(ld, "alpha beta\n")
  expectPeekString(ld, "alpha beta\n", "reverse query history three")
  discard feedSeq(ld, "hi")

  var res = feedSeq(ld, "\x12")
  expectRedrawEcho(res, 2'u32, "(reverse-i-search) '': alpha beta",
    0'u32, 0'u32, "reverse query enter newest")
  res = feedSeq(ld, "ec")
  expectRedrawEcho(res, 34'u32, "(reverse-i-search) 'ec': echo two",
    1'u32, 1'u32, "reverse query narrows to older match")
  res = feedSeq(ld, "ho")
  expectRedrawEcho(res, 34'u32, "(reverse-i-search) 'echo': echo two",
    0'u32, 0'u32, "reverse query echo two")
  res = feedSeq(ld, "\x12")
  expectRedrawEcho(res, 35'u32, "(reverse-i-search) 'echo': echo one",
    0'u32, 0'u32, "reverse query repeat older echo")
  require(ld.audit.reverseSearches == 2'u64, "reverse query repeat audit")
  res = feedSeq(ld, "\x12")
  require(res.echoLen == 0'u32 and ld.audit.reverseSearches == 2'u64,
    "reverse query exhausted repeat was not a no-op")
  res = feed(ld, uint8(ord('z')))
  expectRedrawEcho(res, 35'u32, "(failed reverse-i-search) 'echoz': ",
    0'u32, 0'u32, "reverse query failed display")
  res = feedSeq(ld, "\n")
  expectRedrawEchoSuffix(res, 35'u32, "hi", 33'u32, 33'u32, "\n",
    "reverse query failed enter submits draft")
  expectPeekString(ld, "hi\n", "reverse query failed line result")
  result = ld.audit

proc testReverseSearchUtf8Accept(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  discard feedSeq(ld, "alpha\n")
  expectPeekString(ld, "alpha\n", "reverse UTF-8 history one")
  discard feedSeq(ld, "caf\xc3\xa9\n")
  expectPeekString(ld, "caf\xc3\xa9\n", "reverse UTF-8 history two")
  discard feedSeq(ld, "x")

  var res = feedSeq(ld, "\x12")
  expectRedrawEcho(res, 1'u32, "(reverse-i-search) '': caf\xc3\xa9",
    0'u32, 0'u32, "reverse UTF-8 empty match")
  res = feed(ld, 0xC3'u8)
  require(res.echoLen == 0'u32, "reverse UTF-8 lead echoed early")
  res = feed(ld, 0xA9'u8)
  expectRedrawEcho(res, 27'u32,
    "(reverse-i-search) '\xc3\xa9': caf\xc3\xa9", 0'u32, 0'u32,
    "reverse UTF-8 scalar query")
  res = feed(ld, 127'u8)
  expectRedrawEcho(res, 28'u32, "(reverse-i-search) '': caf\xc3\xa9",
    1'u32, 1'u32, "reverse UTF-8 backspace whole scalar")
  res = feedSeq(ld, "\n")
  expectRedrawEchoSuffix(res, 27'u32, "caf\xc3\xa9", 23'u32, 23'u32, "\n",
    "reverse UTF-8 accept redraw")
  expectPeekString(ld, "caf\xc3\xa9\n", "reverse UTF-8 accepted line")
  result = ld.audit

proc testReverseSearchBoundsAndSignals(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  var res = feedSeq(ld, "\x12")
  expectRedrawEcho(res, 0'u32, "(failed reverse-i-search) '': ",
    0'u32, 0'u32, "reverse search empty history display")
  require(ld.audit.reverseSearches == 1'u64,
    "reverse search empty history audit")
  res = feed(ld, 7'u8)
  expectRedrawEcho(res, 30'u32, "", 30'u32, 30'u32,
    "reverse search empty history cancel")
  require(ld.audit.searchCancels == 1'u64,
    "reverse search empty history cancel audit")

  discard feedSeq(ld, "one\n")
  expectPeekString(ld, "one\n", "reverse bound history")
  discard feedSeq(ld, "x")
  discard feedSeq(ld, "\x12")
  for i in 0 ..< LineHistorySize:
    discard feed(ld, uint8(ord('a')))
  let overBefore = ld.audit.overflows
  res = feed(ld, uint8(ord('a')))
  require(res.echoLen == 0'u32 and ld.audit.overflows == overBefore + 1'u64,
    "reverse query overflow not rejected/counted")
  res = feed(ld, 3'u8)
  expectRedrawEchoSuffix(res, 286'u32, "x", 285'u32, 285'u32, "^C\n",
    "reverse search Ctrl-C cancel and signal")
  require(res.event == leSigInt, "reverse search Ctrl-C did not signal")
  var buf: array[8, uint8]
  var got = 0'u64
  var event = 0'u64
  require(linePeek(ld, addr buf[0], 8'u64, got, event) and
      got == 0'u64 and event == 1'u64, "reverse search Ctrl-C event mismatch")
  lineConsumeEvent(ld)

  discard feed(ld, uint8(ord('y')))
  discard feedSeq(ld, "\x12")
  require(lineSetFlags(ld, 0'u64), "reverse search raw flag set failed")
  require(lineSetFlags(ld, TtyDefaultFlags),
    "reverse search canonical flag set failed")
  res = feed(ld, uint8(ord('z')))
  expectEchoChar(res, 'z', "reverse search raw roundtrip did not clear mode")
  discard feedSeq(ld, "\n")
  expectPeekString(ld, "yz\n", "reverse search raw roundtrip line")
  result = ld.audit

proc testForwardSearchDisplayAndAdvance(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  discard feedSeq(ld, "alpha one\n")
  expectPeekString(ld, "alpha one\n", "forward search history one")
  discard feedSeq(ld, "beta two\n")
  expectPeekString(ld, "beta two\n", "forward search history two")
  discard feedSeq(ld, "gamma three\n")
  expectPeekString(ld, "gamma three\n", "forward search history three")
  discard feedSeq(ld, "draft")

  var res = feedSeq(ld, "\x13")
  expectRedrawEcho(res, 5'u32, "(i-search) '': alpha one",
    0'u32, 0'u32, "forward search empty oldest")
  require(ld.audit.forwardSearches == 1'u64 and
      ld.audit.reverseSearches == 0'u64 and
      ld.audit.searchCancels == 0'u64, "forward search enter audit")
  res = feedSeq(ld, "\x13")
  expectRedrawEcho(res, 24'u32, "(i-search) '': beta two",
    1'u32, 1'u32, "forward search repeat newer")
  require(ld.audit.forwardSearches == 2'u64, "forward search repeat audit")
  res = feedSeq(ld, "\x13")
  expectRedrawEcho(res, 23'u32, "(i-search) '': gamma three",
    0'u32, 0'u32, "forward search repeat newest")
  require(ld.audit.forwardSearches == 3'u64, "forward search newest audit")
  res = feedSeq(ld, "\x13")
  require(res.echoLen == 0'u32 and ld.audit.forwardSearches == 3'u64,
    "forward search past newest was not a no-op")
  res = feedSeq(ld, "\x12")
  expectRedrawEcho(res, 26'u32, "(reverse-i-search) '': beta two",
    0'u32, 0'u32, "forward search switch to reverse")
  require(ld.audit.reverseSearches == 1'u64, "direction switch reverse audit")
  res = feedSeq(ld, "\x13")
  expectRedrawEcho(res, 31'u32, "(i-search) '': gamma three",
    5'u32, 5'u32, "reverse search switch to forward")
  require(ld.audit.forwardSearches == 4'u64, "direction switch forward audit")
  res = feed(ld, 7'u8)
  expectRedrawEcho(res, 26'u32, "draft", 21'u32, 21'u32,
    "forward search cancel restores draft")
  require(ld.audit.searchCancels == 1'u64, "forward search cancel audit")
  discard feedSeq(ld, "\n")
  expectPeekString(ld, "draft\n", "forward search draft intact after cancel")
  result = ld.audit

proc testForwardSearchQueryAndFailure(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  discard feedSeq(ld, "echo old one\n")
  expectPeekString(ld, "echo old one\n", "forward query history one")
  discard feedSeq(ld, "middle\n")
  expectPeekString(ld, "middle\n", "forward query history two")
  discard feedSeq(ld, "echo new one\n")
  expectPeekString(ld, "echo new one\n", "forward query history three")
  discard feedSeq(ld, "x")

  var res = feedSeq(ld, "\x13")
  expectRedrawEcho(res, 1'u32, "(i-search) '': echo old one",
    0'u32, 0'u32, "forward query enter oldest")
  res = feedSeq(ld, "echo n")
  expectRedrawEcho(res, 32'u32, "(i-search) 'echo n': echo new one",
    0'u32, 0'u32, "forward query narrows to newest match")
  require(ld.audit.forwardSearches == 1'u64,
    "forward query narrowing changed search count")
  res = feed(ld, uint8(ord('z')))
  expectRedrawEcho(res, 33'u32, "(failed i-search) 'echo nz': ",
    4'u32, 4'u32, "forward query failed display")
  res = feedSeq(ld, "\n")
  expectRedrawEchoSuffix(res, 29'u32, "x", 28'u32, 28'u32, "\n",
    "forward query failed enter submits draft")
  expectPeekString(ld, "x\n", "forward query failed line result")
  result = ld.audit

proc testForwardSearchUtf8Accept(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  discard feedSeq(ld, "caf\xc3\xa9\n")
  expectPeekString(ld, "caf\xc3\xa9\n", "forward UTF-8 history one")
  discard feedSeq(ld, "zzz\n")
  expectPeekString(ld, "zzz\n", "forward UTF-8 history two")
  discard feedSeq(ld, "x")

  var res = feedSeq(ld, "\x13")
  expectRedrawEcho(res, 1'u32, "(i-search) '': caf\xc3\xa9",
    0'u32, 0'u32, "forward UTF-8 empty oldest match")
  res = feed(ld, 0xC3'u8)
  require(res.echoLen == 0'u32, "forward UTF-8 lead echoed early")
  res = feed(ld, 0xA9'u8)
  expectRedrawEcho(res, 19'u32,
    "(i-search) '\xc3\xa9': caf\xc3\xa9", 0'u32, 0'u32,
    "forward UTF-8 scalar query")
  res = feed(ld, 127'u8)
  expectRedrawEcho(res, 20'u32, "(i-search) '': caf\xc3\xa9",
    1'u32, 1'u32, "forward UTF-8 backspace whole scalar")
  res = feedSeq(ld, "\n")
  expectRedrawEchoSuffix(res, 19'u32, "caf\xc3\xa9", 15'u32, 15'u32, "\n",
    "forward UTF-8 accept redraw")
  expectPeekString(ld, "caf\xc3\xa9\n", "forward UTF-8 accepted line")
  result = ld.audit

proc testForwardSearchBoundsAndSignals(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  var res = feedSeq(ld, "\x13")
  expectRedrawEcho(res, 0'u32, "(failed i-search) '': ",
    0'u32, 0'u32, "forward search empty history display")
  require(ld.audit.forwardSearches == 1'u64,
    "forward search empty history audit")
  res = feed(ld, 7'u8)
  expectRedrawEcho(res, 22'u32, "", 22'u32, 22'u32,
    "forward search empty history cancel")
  require(ld.audit.searchCancels == 1'u64,
    "forward search empty history cancel audit")

  discard feedSeq(ld, "one\n")
  expectPeekString(ld, "one\n", "forward bound history")
  discard feedSeq(ld, "x")
  discard feedSeq(ld, "\x13")
  for i in 0 ..< LineHistorySize:
    discard feed(ld, uint8(ord('a')))
  let overBefore = ld.audit.overflows
  res = feed(ld, uint8(ord('a')))
  require(res.echoLen == 0'u32 and ld.audit.overflows == overBefore + 1'u64,
    "forward query overflow not rejected/counted")
  res = feed(ld, 3'u8)
  expectRedrawEchoSuffix(res, 278'u32, "x", 277'u32, 277'u32, "^C\n",
    "forward search Ctrl-C cancel and signal")
  require(res.event == leSigInt, "forward search Ctrl-C did not signal")
  var buf: array[8, uint8]
  var got = 0'u64
  var event = 0'u64
  require(linePeek(ld, addr buf[0], 8'u64, got, event) and
      got == 0'u64 and event == 1'u64, "forward search Ctrl-C event mismatch")
  lineConsumeEvent(ld)

  discard feed(ld, uint8(ord('y')))
  discard feedSeq(ld, "\x13")
  require(lineSetFlags(ld, 0'u64), "forward search raw flag set failed")
  require(lineSetFlags(ld, TtyDefaultFlags),
    "forward search canonical flag set failed")
  res = feed(ld, uint8(ord('z')))
  expectEchoChar(res, 'z', "forward search raw roundtrip did not clear mode")
  discard feedSeq(ld, "\n")
  expectPeekString(ld, "yz\n", "forward search raw roundtrip line")
  result = ld.audit

proc testBracketedPasteBasic(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  var res = feedSeq(ld, "\x1b[200~")
  require(res.echoLen == 0'u32 and res.eraseBackspaces == 0'u32 and
      res.event == leNone, "paste start marker echoed or raised event")
  res = feedSeq(ld, "echo first\nsecond\tthird\x03\x7f")
  require(res.echoLen == 0'u32 and res.eraseBackspaces == 0'u32 and
      res.event == leNone and ld.audit.pastes == 0'u64 and
      ld.audit.pasteBytes == 0'u64 and ld.audit.pasteDrops == 2'u64,
    "paste capture echoed or counted wrong")
  res = feedSeq(ld, "\x1b[201~")
  expectEchoBytes(res, "echo first second third", "paste commit echo")
  require(ld.audit.pastes == 1'u64 and ld.audit.pasteBytes == 23'u64 and
      ld.audit.pasteDrops == 2'u64, "paste commit audit mismatch")
  res = feed(ld, uint8(ord('\n')))
  expectEchoBytes(res, "\n", "paste line newline echo")
  expectPeekString(ld, "echo first second third\n", "paste line result")
  require(ld.audit.interrupts == 0'u64 and ld.audit.lines == 1'u64,
    "paste control byte signaled or submitted early")
  result = ld.audit

proc testBracketedPasteMidlineAndUtf8(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  discard feedSeq(ld, "pre")
  var res = feedSeq(ld, "\x1b[200~")
  require(res.echoLen == 0'u32, "paste end-of-line start marker echoed")
  res = feedSeq(ld, " X caf\xc3\xa9\xe4\xb8\xad")
  require(res.echoLen == 0'u32 and ld.audit.pastes == 0'u64,
    "paste UTF-8 echoed or finished early")
  res = feedSeq(ld, "\x1b[201~")
  expectRedrawEcho(res, 3'u32, "pre X caf\xc3\xa9\xe4\xb8\xad",
    0'u32, 0'u32, "paste UTF-8 commit redraw")
  require(ld.audit.pastes == 1'u64 and ld.audit.pasteBytes == 11'u64,
    "paste UTF-8 byte audit mismatch")
  res = feed(ld, 127'u8)
  require(res.eraseBackspaces == 2'u32 and res.echoLen == 0'u32,
    "paste wide scalar backspace mismatch")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "pre X caf\xc3\xa9\n", "paste UTF-8 line result")

  discard feedSeq(ld, "ab")
  discard feedSeq(ld, "\x1b[D")
  discard feedSeq(ld, "\x1b[200~")
  discard feedSeq(ld, "XY")
  res = feedSeq(ld, "\x1b[201~")
  expectRedrawEcho(res, 1'u32, "aXYb", 0'u32, 1'u32,
    "paste mid-line redraw echo")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "aXYb\n", "paste mid-line line result")
  result = ld.audit

proc testBracketedPasteBoundsAndReset(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)
  var res = feedSeq(ld, "\x1b[200~\x1b[201~")
  require(res.echoLen == 0'u32 and ld.audit.pastes == 1'u64 and
      ld.audit.pasteBytes == 0'u64 and ld.audit.pasteDrops == 0'u64,
    "empty paste mismatch")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "\n", "empty paste line result")

  discard feedSeq(ld, "\x1b[200~")
  discard feedSeq(ld, "a\x1b[20x")
  res = feedSeq(ld, "\x1b[201~")
  expectEchoBytes(res, "a[20x", "paste end-marker mismatch recovery echo")
  require(ld.audit.pasteDrops == 1'u64 and ld.audit.pasteBytes == 5'u64,
    "paste end-marker mismatch recovery audit")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "a[20x\n", "paste marker recovery line")

  discard feedSeq(ld, "\x1b[200~")
  res = feedSeq(ld, "ok\x03\x1a\x12\x13\x7f")
  require(res.echoLen == 0'u32 and res.event == leNone,
    "paste control byte echoed or raised event")
  res = feedSeq(ld, "\x1b[201~")
  expectEchoBytes(res, "ok", "paste control drop commit echo")
  require(ld.audit.interrupts == 0'u64 and ld.audit.suspends == 0'u64 and
      ld.audit.reverseSearches == 0'u64 and ld.audit.forwardSearches == 0'u64 and
      ld.audit.pasteDrops == 6'u64, "paste control bytes were dispatched")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "ok\n", "paste control drop line")

  let overBefore = ld.audit.overflows
  discard feedSeq(ld, "\x1b[200~")
  for i in 0 ..< LineEditSize + 4:
    res = feed(ld, uint8(ord('a')))
  require(res.echoLen == 0'u32, "oversized paste echoed before end marker")
  res = feedSeq(ld, "\x1b[201~")
  require(res.echoLen == 0'u32 and res.eraseBackspaces == 0'u32 and
      ld.audit.overflows == overBefore + 1'u64,
    "oversized paste was not rejected atomically")
  discard feed(ld, uint8(ord('z')))
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "z\n", "oversized paste changed edit line")

  discard feedSeq(ld, "keep")
  discard feedSeq(ld, "\x1b[200~abc")
  require(lineSetFlags(ld, 0'u64), "paste raw flag set failed")
  require(lineSetFlags(ld, TtyDefaultFlags), "paste canonical flag set failed")
  res = feed(ld, uint8(ord('z')))
  expectEchoChar(res, 'z', "raw roundtrip did not clear paste capture")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "keepz\n", "paste raw roundtrip line result")
  result = ld.audit

proc testUtf8Editing(): LineAudit =
  var ld: LineDiscipline
  lineInit(ld)

  # Split 2-byte scalar: no echo until completion, then exact UTF-8 echo and
  # cooked bytes.
  var res = feed(ld, uint8(ord('A')))
  expectEchoBytes(res, "A", "UTF-8 prefix ASCII echo")
  res = feed(ld, 0xC3'u8)
  require(res.echoLen == 0'u32, "UTF-8 lead echoed early")
  res = feed(ld, 0xA9'u8)
  expectEchoBytes(res, "\xC3\xA9", "UTF-8 2-byte echo")
  res = feed(ld, uint8(ord('\n')))
  expectEchoBytes(res, "\n", "UTF-8 newline echo")
  expectPeekString(ld, "A\xC3\xA9\n", "UTF-8 cooked line")
  require(ld.audit.bytesIn == 4'u64, "UTF-8 bytesIn audit mismatch")

  # Wide scalar occupies two cells; Backspace removes the whole scalar and
  # requests two cell erases.
  res = feed(ld, 0xE4'u8)
  require(res.echoLen == 0'u32, "wide lead echoed early")
  discard feed(ld, 0xB8'u8)
  res = feed(ld, 0xAD'u8)
  expectEchoBytes(res, "\xE4\xB8\xAD", "wide scalar echo")
  res = feed(ld, 127'u8)
  require(res.eraseBackspaces == 2'u32 and res.echoLen == 0'u32,
    "wide Backspace erase count wrong")
  discard feed(ld, uint8(ord('X')))
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "X\n", "wide backspace line result")

  # Combining scalar is stored/echoed but has zero cell width; deleting it
  # requests no visual erase and leaves the base scalar.
  discard feed(ld, uint8(ord('e')))
  discard feed(ld, 0xCC'u8)
  res = feed(ld, 0x81'u8)
  expectEchoBytes(res, "\xCC\x81", "combining scalar echo")
  res = feed(ld, 8'u8)
  require(res.eraseBackspaces == 0'u32, "combining Backspace erased cells")
  discard feed(ld, uint8(ord('Z')))
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "eZ\n", "combining backspace line result")

  # Ctrl-U reports total cell width across ASCII, wide, and combining scalars.
  discard feed(ld, uint8(ord('a')))
  discard feed(ld, uint8(ord('b')))
  discard feed(ld, 0xE4'u8)
  discard feed(ld, 0xB8'u8)
  discard feed(ld, 0xAD'u8)
  discard feed(ld, 0xCC'u8)
  discard feed(ld, 0x81'u8)
  res = feed(ld, 21'u8)
  require(res.eraseBackspaces == 4'u32 and res.echoLen == 0'u32,
    "UTF-8 Ctrl-U erase count wrong")
  discard feed(ld, uint8(ord('o')))
  discard feed(ld, uint8(ord('k')))
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "ok\n", "UTF-8 Ctrl-U line result")

  # 4-byte scalar completion echoes all four bytes at once.
  discard feed(ld, 0xF0'u8)
  discard feed(ld, 0x9F'u8)
  discard feed(ld, 0x98'u8)
  res = feed(ld, 0x80'u8)
  expectEchoBytes(res, "\xF0\x9F\x98\x80", "emoji scalar echo")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "\xF0\x9F\x98\x80\n", "emoji cooked line")

  # Invalid bytes are ignored/audited; following ASCII/control bytes replay.
  res = feed(ld, 0x80'u8)
  require(res.echoLen == 0'u32 and ld.audit.utf8Invalid == 1'u64,
    "lone continuation not ignored/audited")
  discard feed(ld, 0xE2'u8)
  discard feed(ld, 0x82'u8)
  res = feed(ld, uint8(ord('B')))
  expectEchoBytes(res, "B", "truncated sequence replay ASCII echo")
  require(ld.audit.utf8Invalid == 2'u64, "truncated invalid not audited")
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "B\n", "truncated replay line")

  discard feed(ld, 0xC0'u8)
  discard feed(ld, 0xAF'u8)
  require(ld.audit.utf8Invalid == 4'u64, "overlong bytes not audited")
  discard feed(ld, uint8(ord('C')))
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "C\n", "overlong byte line")

  # A valid UTF-8 C1 control (U+0080) is ignored, not stored or echoed, and
  # does not count as malformed UTF-8.
  discard feed(ld, 0xC2'u8)
  res = feed(ld, 0x80'u8)
  require(res.echoLen == 0'u32 and ld.audit.utf8Invalid == 4'u64,
    "C1 control not ignored/audited")
  discard feed(ld, uint8(ord('D')))
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "D\n", "C1 control line")

  # Truncated sequence before Ctrl-C drops the partial bytes, then signals.
  discard feed(ld, 0xE2'u8)
  discard feed(ld, 0x82'u8)
  res = feed(ld, 3'u8)
  require(res.event == leSigInt and ld.audit.utf8Invalid == 5'u64,
    "truncated Ctrl-C did not signal/replay")
  expectEchoBytes(res, "^C\n", "truncated Ctrl-C echo")
  var tmp: array[8, uint8]
  var got = 0'u64
  var event = 0'u64
  require(linePeek(ld, addr tmp[0], 8'u64, got, event) and
    got == 0'u64 and event == 1'u64, "truncated Ctrl-C event mismatch")
  lineConsumeEvent(ld)

  # Truncated sequence before newline drops the partial bytes and submits the
  # (empty) line.
  discard feed(ld, 0xE2'u8)
  res = feed(ld, uint8(ord('\n')))
  expectEchoBytes(res, "\n", "truncated newline echo")
  require(ld.audit.utf8Invalid == 6'u64, "truncated newline not audited")
  expectPeekString(ld, "\n", "truncated newline empty line")

  # A fresh lead byte interrupts a partial sequence and starts a new scalar.
  discard feed(ld, 0xC3'u8)
  res = feed(ld, 0xE4'u8)
  require(res.echoLen == 0'u32 and ld.audit.utf8Invalid == 7'u64,
    "lead after partial not replayed")
  discard feed(ld, 0xB8'u8)
  discard feed(ld, 0xAD'u8)
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "\xE4\xB8\xAD\n", "lead replay line")

  # Overflow rejects an entire scalar without splitting it.
  var count = 0
  while count < 253:
    discard feed(ld, uint8(ord('a')))
    inc count
  let overBefore = ld.audit.overflows
  discard feed(ld, 0xF0'u8)
  discard feed(ld, 0x9F'u8)
  discard feed(ld, 0x98'u8)
  res = feed(ld, 0x80'u8)
  require(res.echoLen == 0'u32 and ld.audit.overflows == overBefore + 1'u64,
    "overflowed scalar echoed or not counted")
  res = feed(ld, 21'u8)
  require(res.eraseBackspaces == 253'u32, "overflow Ctrl-U erase wrong")
  discard feed(ld, uint8(ord('z')))
  discard feed(ld, uint8(ord('\n')))
  expectPeekString(ld, "z\n", "overflow recovery line")

  # Leaving canonical mode discards pending partial decoder bytes.
  discard feed(ld, 0xE2'u8)
  let invalidBefore = ld.audit.utf8Invalid
  require(lineSetFlags(ld, 0'u64), "UTF-8 raw flag set failed")
  require(lineSetFlags(ld, TtyDefaultFlags), "UTF-8 canonical flag set failed")
  res = feed(ld, uint8(ord('Q')))
  expectEchoBytes(res, "Q", "raw roundtrip cleared partial UTF-8")
  require(ld.audit.utf8Invalid == invalidBefore,
    "raw roundtrip reused partial UTF-8")
  discard feed(ld, 21'u8)
  result = ld.audit

proc addAudit(sum: var LineAudit, part: LineAudit) =
  sum.lines = sum.lines + part.lines
  sum.bytesIn = sum.bytesIn + part.bytesIn
  sum.bytesOut = sum.bytesOut + part.bytesOut
  sum.erases = sum.erases + part.erases
  sum.lineKills = sum.lineKills + part.lineKills
  sum.interrupts = sum.interrupts + part.interrupts
  sum.suspends = sum.suspends + part.suspends
  sum.eofs = sum.eofs + part.eofs
  sum.overflows = sum.overflows + part.overflows
  sum.utf8Invalid = sum.utf8Invalid + part.utf8Invalid
  sum.cursorMoves = sum.cursorMoves + part.cursorMoves
  sum.historyRecalls = sum.historyRecalls + part.historyRecalls
  sum.escapesIgnored = sum.escapesIgnored + part.escapesIgnored
  sum.wordErases = sum.wordErases + part.wordErases
  sum.tailKills = sum.tailKills + part.tailKills
  sum.yanks = sum.yanks + part.yanks
  sum.wordMoves = sum.wordMoves + part.wordMoves
  sum.wordKills = sum.wordKills + part.wordKills
  sum.killCoalesces = sum.killCoalesces + part.killCoalesces
  sum.yankPops = sum.yankPops + part.yankPops
  sum.reverseSearches = sum.reverseSearches + part.reverseSearches
  sum.forwardSearches = sum.forwardSearches + part.forwardSearches
  sum.searchCancels = sum.searchCancels + part.searchCancels
  sum.pastes = sum.pastes + part.pastes
  sum.pasteBytes = sum.pasteBytes + part.pasteBytes
  sum.pasteDrops = sum.pasteDrops + part.pasteDrops

proc testModel(): LineAudit =
  addAudit(result, testCanonicalBasics())
  addAudit(result, testEditingEofAndOverflow())
  addAudit(result, testInterruptAndFlags())
  addAudit(result, testUtf8Editing())
  addAudit(result, testCursorEditing())
  addAudit(result, testHistory())
  addAudit(result, testHistoryUtf8())
  addAudit(result, testHistoryRing())
  addAudit(result, testKillAndYank())
  addAudit(result, testKillYankEdges())
  addAudit(result, testWordMotion())
  addAudit(result, testWordKillAndCoalescing())
  addAudit(result, testKillRingAndYankPop())
  addAudit(result, testKillRingBound())
  addAudit(result, testYankPopOverflow())
  addAudit(result, testReverseSearchDisplayAndCancel())
  addAudit(result, testReverseSearchQueryAndFailure())
  addAudit(result, testReverseSearchUtf8Accept())
  addAudit(result, testReverseSearchBoundsAndSignals())
  addAudit(result, testForwardSearchDisplayAndAdvance())
  addAudit(result, testForwardSearchQueryAndFailure())
  addAudit(result, testForwardSearchUtf8Accept())
  addAudit(result, testForwardSearchBoundsAndSignals())
  addAudit(result, testBracketedPasteBasic())
  addAudit(result, testBracketedPasteMidlineAndUtf8())
  addAudit(result, testBracketedPasteBoundsAndReset())
  discard serial.writeString("TTY: model ok\n")

proc waitAndReap(id: TaskId): uint64 =
  var spins = 0
  while taskState(id) != tsDone:
    taskYield()
    inc spins
    if spins > MaxWaitYields:
      fail("ttyprobe did not finish")
  if not taskReap(id, result):
    fail("could not reap ttyprobe")

proc runProbe(mode: static string) =
  var err = 0'u64
  var args: array[1, ElfArg]
  for i in 0 ..< mode.len:
    args[0].bytes[i] = uint8(ord(mode[i]))
  args[0].length = uint64(mode.len)
  var path: array[14, uint8]
  const pathText = "/bin/ttyprobe"
  for i in 0 ..< pathText.len:
    path[i] = uint8(ord(pathText[i]))
  var res = loadElfPathForTask(0'u32, addr path[0], uint64(pathText.len),
    cast[ptr UncheckedArray[ElfArg]](addr args[0]), 1, err)
  if err != 0'u64 or res.error != elfOk:
    fail("could not load /bin/ttyprobe")
  let id = spawnLoadedElf(res, 0'u32)
  if id == 0'u32:
    fail("could not spawn /bin/ttyprobe")
  let status = waitAndReap(id)
  if status != 0'u64:
    discard serial.writeString("TTY: probe status=")
    writeU64(status)
    discard serial.writeString("\n")
    fail("ttyprobe exited nonzero")

proc runPositive() =
  let framesBefore = freeFrameCount()
  let modelAudit = testModel()
  let before = userAuditSnapshot()
  runProbe("attrs")
  runProbe("sig")
  let after = userAuditSnapshot()
  require(after.termiosCalls > before.termiosCalls,
    "termios call audit did not advance")
  require(after.termiosFaults > before.termiosFaults,
    "termios fault audit did not advance")
  require(after.signalCalls > before.signalCalls,
    "signal syscall audit did not advance")
  require(after.killCalls > before.killCalls,
    "kill syscall audit did not advance")
  require(after.signalFaults > before.signalFaults,
    "signal fault audit did not advance")
  require(after.signalsIgnored > before.signalsIgnored,
    "ignored signal audit did not advance")
  require(after.signalsDelivered > before.signalsDelivered,
    "delivered signal audit did not advance")
  require(modelAudit.lines >= 8'u64, "model line audit did not advance")
  require(modelAudit.erases >= 1'u64, "model erase audit did not advance")
  require(modelAudit.interrupts >= 1'u64, "model interrupt audit did not advance")
  require(modelAudit.suspends >= 1'u64, "model suspend audit did not advance")
  require(modelAudit.eofs >= 2'u64, "model EOF audit did not advance")
  require(modelAudit.overflows >= 8'u64, "model overflow audit did not advance")
  require(modelAudit.utf8Invalid >= 7'u64,
    "model UTF-8 invalid audit did not advance")
  require(modelAudit.cursorMoves >= 12'u64,
    "model cursor move audit did not advance")
  require(modelAudit.historyRecalls >= 10'u64,
    "model history recall audit did not advance")
  require(modelAudit.escapesIgnored >= 6'u64,
    "model escape ignored audit did not advance")
  require(modelAudit.wordErases >= 5'u64,
    "model word erase audit did not advance")
  require(modelAudit.tailKills >= 1'u64,
    "model tail kill audit did not advance")
  require(modelAudit.yanks >= 5'u64,
    "model yank audit did not advance")
  require(modelAudit.wordMoves >= 10'u64,
    "model word move audit did not advance")
  require(modelAudit.wordKills >= 2'u64,
    "model word kill audit did not advance")
  require(modelAudit.killCoalesces >= 2'u64,
    "model kill coalesce audit did not advance")
  require(modelAudit.yankPops >= 8'u64,
    "model yank pop audit did not advance")
  require(modelAudit.reverseSearches >= 5'u64,
    "model reverse search audit did not advance")
  require(modelAudit.forwardSearches >= 5'u64,
    "model forward search audit did not advance")
  require(modelAudit.searchCancels >= 2'u64,
    "model search cancel audit did not advance")
  require(modelAudit.pastes >= 5'u64,
    "model paste audit did not advance")
  require(modelAudit.pasteBytes >= 40'u64,
    "model paste bytes audit did not advance")
  require(modelAudit.pasteDrops >= 10'u64,
    "model paste drops audit did not advance")
  require(taskCount() == 1, "tty test left tasks behind")
  require(fsOpenHandleCount() == 0 and fsOpenDescriptionCount() == 0,
    "tty test leaked descriptors")
  require(freeFrameCount() == framesBefore, "tty test leaked frames")
  require(taskAllStackCanariesIntact(), "stack canary corrupt after tty test")
  discard serial.writeString("TTY: summary lines=")
  writeU64(modelAudit.lines)
  discard serial.writeString(" erases=")
  writeU64(modelAudit.erases)
  discard serial.writeString(" interrupts=")
  writeU64(modelAudit.interrupts)
  discard serial.writeString(" eofs=")
  writeU64(modelAudit.eofs)
  discard serial.writeString(" termios=")
  writeU64(after.termiosCalls)
  discard serial.writeString(" signals=")
  writeU64(after.signalCalls)
  discard serial.writeString(" kills=")
  writeU64(after.killCalls)
  discard serial.writeString(" utf8Invalid=")
  writeU64(modelAudit.utf8Invalid)
  discard serial.writeString(" cursorMoves=")
  writeU64(modelAudit.cursorMoves)
  discard serial.writeString(" historyRecalls=")
  writeU64(modelAudit.historyRecalls)
  discard serial.writeString(" escapesIgnored=")
  writeU64(modelAudit.escapesIgnored)
  discard serial.writeString(" wordErases=")
  writeU64(modelAudit.wordErases)
  discard serial.writeString(" tailKills=")
  writeU64(modelAudit.tailKills)
  discard serial.writeString(" yanks=")
  writeU64(modelAudit.yanks)
  discard serial.writeString(" wordMoves=")
  writeU64(modelAudit.wordMoves)
  discard serial.writeString(" wordKills=")
  writeU64(modelAudit.wordKills)
  discard serial.writeString(" killCoalesces=")
  writeU64(modelAudit.killCoalesces)
  discard serial.writeString(" yankPops=")
  writeU64(modelAudit.yankPops)
  discard serial.writeString(" reverseSearches=")
  writeU64(modelAudit.reverseSearches)
  discard serial.writeString(" forwardSearches=")
  writeU64(modelAudit.forwardSearches)
  discard serial.writeString(" searchCancels=")
  writeU64(modelAudit.searchCancels)
  discard serial.writeString(" pastes=")
  writeU64(modelAudit.pastes)
  discard serial.writeString(" pasteBytes=")
  writeU64(modelAudit.pasteBytes)
  discard serial.writeString(" pasteDrops=")
  writeU64(modelAudit.pasteDrops)
  discard serial.writeString("\n")
  discard serial.writeString("KATANA: TTY OK\n")
  katanaHalt()

proc lineTestVariant*(): int =
  when KatanaLineTest >= 0:
    KatanaLineTest
  else:
    -1

proc runLineTest*(which: int) =
  if which != 1:
    fail("bad TTY test variant")
  runPositive()
