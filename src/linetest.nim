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

proc testModel(): LineAudit =
  addAudit(result, testCanonicalBasics())
  addAudit(result, testEditingEofAndOverflow())
  addAudit(result, testInterruptAndFlags())
  addAudit(result, testUtf8Editing())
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
