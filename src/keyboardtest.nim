## Keyboard and console-input self-tests: pure scan-code model and live PS/2
## i8042/IRQ delivery into the shared console ring.

import ./serial
import ./keyboard
import ./consoleinput
import ./exceptions
import ./timer

const
  KatanaKeyboardTest {.intdefine.} = -1
  LiveTimeoutNs = 5_000_000_000'u64
  MaxLineBytes = 48

var
  timeoutFired {.volatile.}: bool = false

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: KEYBOARD FAIL: ")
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

proc expectScancode(state: var KeyboardState, scan: uint8, want: int,
    label: string) =
  let got = keyboardHandleScancode(state, scan)
  if got != want:
    discard serial.writeString("KEYBOARD: ")
    discard serial.writeString(label)
    discard serial.writeString(" got=")
    if got < 0:
      discard serial.writeString("none")
    else:
      writeU64(uint64(got))
    discard serial.writeString(" want=")
    if want < 0:
      discard serial.writeString("none")
    else:
      writeU64(uint64(want))
    discard serial.writeString("\n")
    fail("scancode translation mismatch")

proc testModel() =
  var state: KeyboardState
  keyboardResetState(state)
  expectScancode(state, 0x1E'u8, int('a'), "make a")
  expectScancode(state, 0x9E'u8, -1, "break a")
  expectScancode(state, 0x2A'u8, -1, "left shift make")
  expectScancode(state, 0x02'u8, int('!'), "shifted 1")
  expectScancode(state, 0x0C'u8, int('_'), "shifted minus")
  expectScancode(state, 0xAA'u8, -1, "left shift break")
  expectScancode(state, 0x02'u8, int('1'), "unshifted 1")
  expectScancode(state, 0x0C'u8, int('-'), "unshifted minus")
  expectScancode(state, 0x36'u8, -1, "right shift make")
  expectScancode(state, 0x1E'u8, int('A'), "right-shifted a")
  expectScancode(state, 0xB6'u8, -1, "right shift break")
  expectScancode(state, 0x3A'u8, -1, "caps make")
  expectScancode(state, 0xBA'u8, -1, "caps break")
  expectScancode(state, 0x1E'u8, int('A'), "caps on a")
  expectScancode(state, 0x2A'u8, -1, "shift with caps")
  expectScancode(state, 0x1E'u8, int('a'), "shift cancels caps")
  expectScancode(state, 0xAA'u8, -1, "shift release")
  expectScancode(state, 0x3A'u8, -1, "caps off")
  expectScancode(state, 0xBA'u8, -1, "caps off break")
  expectScancode(state, 0x1E'u8, int('a'), "post-caps a")
  expectScancode(state, 0x1C'u8, int('\r'), "enter")
  expectScancode(state, 0x0E'u8, int('\b'), "backspace")
  expectScancode(state, 0x0F'u8, int('\t'), "tab")
  expectScancode(state, 0x01'u8, int(char(27)), "escape")
  expectScancode(state, 0x39'u8, int(' '), "space")
  expectScancode(state, 0x27'u8, int(';'), "semicolon")
  expectScancode(state, 0x34'u8, int('.'), "period")
  expectScancode(state, 0x2A'u8, -1, "shift for quote")
  expectScancode(state, 0x28'u8, int('"'), "quoted")
  expectScancode(state, 0xAA'u8, -1, "shift release quote")

  # Extended prefix bytes are consumed and ignored without leaking a key.
  expectScancode(state, 0xE0'u8, -1, "E0 prefix")
  expectScancode(state, 0x48'u8, -1, "E0 up make")
  expectScancode(state, 0xE0'u8, -1, "E0 release prefix")
  expectScancode(state, 0xC8'u8, -1, "E0 up break")
  expectScancode(state, 0x1C'u8, int('\r'), "key after E0")

  # E1 Pause prefix consumes its five remaining bytes.
  expectScancode(state, 0xE1'u8, -1, "E1 prefix")
  expectScancode(state, 0x1D'u8, -1, "E1 byte 1")
  expectScancode(state, 0x45'u8, -1, "E1 byte 2")
  expectScancode(state, 0xE1'u8, -1, "E1 byte 3")
  expectScancode(state, 0x9D'u8, -1, "E1 byte 4")
  expectScancode(state, 0xC5'u8, -1, "E1 byte 5")
  expectScancode(state, 0x1E'u8, int('a'), "key after E1")

  expectScancode(state, 0x55'u8, -1, "unknown key")
  expectScancode(state, 0x1D'u8, -1, "ctrl down")
  expectScancode(state, 0x1E'u8, 1, "ctrl-a")
  expectScancode(state, 0x9D'u8, -1, "ctrl up")
  expectScancode(state, 0x1E'u8, int('a'), "post-ctrl a")

  # Mixed serial and keyboard bytes share one FIFO ring with source audit.
  consoleInputResetForTest()
  require(consoleInputInjectForTest(uint8(ord('X'))), "serial inject failed")
  require(consoleInputInjectScancodeForTest(0x23'u8) == int('h'),
    "keyboard inject h failed")
  require(consoleInputInjectForTest(uint8(ord('Y'))), "second serial inject failed")
  require(consoleInputInjectScancodeForTest(0x17'u8) == int('i'),
    "keyboard inject i failed")
  var peeked: array[8, uint8]
  var n = 0'u64
  require(consoleInputPeek(addr peeked[0], 8'u64, n) and n == 4'u64,
    "mixed peek length mismatch")
  if peeked[0] != uint8(ord('X')) or peeked[1] != uint8(ord('h')) or
      peeked[2] != uint8(ord('Y')) or peeked[3] != uint8(ord('i')):
    fail("mixed serial/keyboard FIFO order mismatch")
  consoleInputConsume(4'u64)
  let audit = consoleInputAudit()
  require(audit.keyboardBytes == 2'u64, "keyboard byte audit mismatch")
  require(audit.keyboardScancodes == 2'u64, "keyboard scancode audit mismatch")
  require(audit.keyboardDrops == 0'u64, "keyboard drop audit mismatch")
  require(audit.consumedBytes == 4'u64, "consumed byte audit mismatch")
  require(consoleInputTakeForTest() == -1, "ring not empty after consume")
  consoleInputResetForTest()

proc timeoutCallback(ctx: pointer) {.nimcall.} =
  discard ctx
  timeoutFired = true

proc runLive() =
  timeoutFired = false
  require(consoleInputInit() == ciOk, "console input init failed")
  let before = consoleInputAudit()
  require(before.keyboardReady, "PS/2 keyboard not ready")
  require(before.keyboardError == 0'u32, "PS/2 keyboard init error")
  require(before.keyboardGsi == 1'u32, "keyboard GSI not 1")
  require(before.keyboardIrqVector >= 0x40'u8, "keyboard IRQ vector invalid")
  discard serial.writeString("KB: READY\n")
  let token = timerScheduleAfter(LiveTimeoutNs, timeoutCallback, nil)
  require(token != 0'u32, "keyboard timeout timer schedule failed")

  var line: array[MaxLineBytes, uint8]
  var count = 0
  var sawCr = false
  while not sawCr:
    var n = 0'u64
    if consoleInputPeek(addr line[count], 1'u64, n) and n == 1'u64:
      consoleInputConsume(1'u64)
      if line[count] == uint8(ord('\r')):
        sawCr = true
      else:
        inc count
        if count >= MaxLineBytes - 1:
          fail("keyboard input line too long")
    elif timeoutFired:
      discard timerCancel(token)
      fail("keyboard input timeout")
    else:
      waitForInterrupt()
  discard timerCancel(token)

  discard serial.writeString("KB: rx=")
  for i in 0 ..< count:
    discard serial.writeByte(line[i])
  discard serial.writeString("\n")

  let audit = consoleInputAudit()
  discard serial.writeString("KB: audit ready=")
  if audit.keyboardReady:
    discard serial.writeString("1")
  else:
    discard serial.writeString("0")
  discard serial.writeString(" irqs=")
  writeU64(audit.keyboardIrqs)
  discard serial.writeString(" bytes=")
  writeU64(audit.keyboardBytes)
  discard serial.writeString(" scancodes=")
  writeU64(audit.keyboardScancodes)
  discard serial.writeString(" drops=")
  writeU64(audit.keyboardDrops)
  discard serial.writeString(" gsi=")
  writeU64(uint64(audit.keyboardGsi))
  discard serial.writeString(" vector=")
  writeU64(uint64(audit.keyboardIrqVector))
  discard serial.writeString("\n")
  require(audit.keyboardReady, "keyboard not ready in audit")
  require(audit.keyboardIrqs > 0'u64, "no keyboard IRQs recorded")
  require(audit.keyboardBytes == uint64(count) + 1'u64,
    "keyboard byte count mismatch")
  require(audit.keyboardDrops == 0'u64, "keyboard bytes dropped")
  require(audit.consumedBytes == uint64(count) + 1'u64,
    "consumed byte count mismatch")
  require(audit.keyboardScancodes >= uint64(count), "scancode count too low")

proc keyboardTestVariant*(): int =
  when KatanaKeyboardTest >= 0:
    KatanaKeyboardTest
  else:
    -1

proc runKeyboardTest*(which: int) =
  case which
  of 0:
    testModel()
    discard serial.writeString("KEYBOARD: model ok\n")
  of 2:
    runLive()
  else:
    fail("bad KEYBOARD test variant")
  discard serial.writeString("KATANA: KEYBOARD OK\n")
  katanaHalt()
