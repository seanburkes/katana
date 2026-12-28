## Bounded PS/2 i8042 keyboard driver and scan-code set 1 translation.
##
## Hardware access is limited to bounded status polls on ports 0x60/0x64 and
## never prints or allocates. The scan-code state machine is pure so model
## tests can drive make/break, modifiers, prefixes, and layout mapping without
## the controller.

const
  KbdDataPort = 0x60'u16
  KbdStatusPort = 0x64'u16

  StatusOutputFull = 0x01'u8
  StatusInputFull = 0x02'u8

  CmdReadConfig = 0x20'u8
  CmdWriteConfig = 0x60'u8
  CmdDisableKbd = 0xAD'u8
  CmdEnableKbd = 0xAE'u8
  CmdEnableScanning = 0xF4'u8
  KbdAck = 0xFA'u8

  ConfigIrq1 = 0x01'u8
  ConfigKbdClockDisable = 0x10'u8
  ConfigTranslation = 0x40'u8

  PollLimit = 100_000'u32
  FlushLimit = 64

type
  KeyboardError* = enum
    keOk,
    keInputTimeout,
    keConfigReadFailed,
    keConfigWriteFailed,
    keEnableFailed,
    keAckTimeout,
    keBadAck

  KeyboardState* = object
    leftShift*: bool
    rightShift*: bool
    capsLock*: bool
    ctrl*: bool
    alt*: bool
    extended*: bool
    e1Remaining*: uint8

proc katanaOutb(port: uint16, value: uint8) {.importc: "katana_outb", cdecl.}
proc katanaInb(port: uint16): uint8 {.importc: "katana_inb", cdecl.}

var
  keyboardReadyValue = false

proc status(): uint8 {.inline.} =
  katanaInb(KbdStatusPort)

proc waitInputClear(): bool =
  var spins = PollLimit
  while (status() and StatusInputFull) != 0'u8:
    if spins == 0'u32:
      return false
    dec spins
  true

proc waitOutputFull(): bool =
  var spins = PollLimit
  while (status() and StatusOutputFull) == 0'u8:
    if spins == 0'u32:
      return false
    dec spins
  true

proc writeCommand(cmd: uint8): bool =
  if not waitInputClear():
    return false
  katanaOutb(KbdStatusPort, cmd)
  true

proc writeData(value: uint8): bool =
  if not waitInputClear():
    return false
  katanaOutb(KbdDataPort, value)
  true

proc readData(outValue: var uint8): bool =
  if not waitOutputFull():
    return false
  outValue = katanaInb(KbdDataPort)
  true

proc flushOutput() =
  var drained = 0
  while drained < FlushLimit and (status() and StatusOutputFull) != 0'u8:
    discard katanaInb(KbdDataPort)
    inc drained

proc keyboardInit*(): KeyboardError =
  ## Initialize the primary PS/2 keyboard port with IRQ1 and scan-code
  ## translation enabled. All waits are bounded; failure leaves the port
  ## disabled and returns a diagnostic status for serial-shell fallback.
  if keyboardReadyValue:
    return keOk
  discard writeCommand(CmdDisableKbd)
  flushOutput()
  if not writeCommand(CmdReadConfig):
    return keInputTimeout
  var cfg = 0'u8
  if not readData(cfg):
    return keConfigReadFailed
  cfg = (cfg or ConfigIrq1 or ConfigTranslation) and
    not ConfigKbdClockDisable
  if not writeCommand(CmdWriteConfig) or not writeData(cfg):
    return keConfigWriteFailed
  if not writeCommand(CmdEnableKbd):
    return keEnableFailed
  flushOutput()
  if not writeData(CmdEnableScanning):
    return keInputTimeout
  var ack = 0'u8
  if not readData(ack):
    return keAckTimeout
  if ack != KbdAck:
    discard writeCommand(CmdDisableKbd)
    return keBadAck
  keyboardReadyValue = true
  keOk

proc keyboardShutdown*() =
  if keyboardReadyValue:
    discard writeCommand(CmdDisableKbd)
    keyboardReadyValue = false

proc keyboardReady*(): bool {.inline.} =
  keyboardReadyValue

proc keyboardHasOutput*(): bool {.inline.} =
  (status() and StatusOutputFull) != 0'u8

proc keyboardReadScancode*(): uint8 {.inline.} =
  katanaInb(KbdDataPort)

proc keyboardResetState*(state: var KeyboardState) =
  state = KeyboardState()

proc baseKey(code: int): char =
  case code
  of 0x01: char(27)
  of 0x02: '1'
  of 0x03: '2'
  of 0x04: '3'
  of 0x05: '4'
  of 0x06: '5'
  of 0x07: '6'
  of 0x08: '7'
  of 0x09: '8'
  of 0x0A: '9'
  of 0x0B: '0'
  of 0x0C: '-'
  of 0x0D: '='
  of 0x0E: '\b'
  of 0x0F: '\t'
  of 0x10: 'q'
  of 0x11: 'w'
  of 0x12: 'e'
  of 0x13: 'r'
  of 0x14: 't'
  of 0x15: 'y'
  of 0x16: 'u'
  of 0x17: 'i'
  of 0x18: 'o'
  of 0x19: 'p'
  of 0x1A: '['
  of 0x1B: ']'
  of 0x1C: '\r'
  of 0x1E: 'a'
  of 0x1F: 's'
  of 0x20: 'd'
  of 0x21: 'f'
  of 0x22: 'g'
  of 0x23: 'h'
  of 0x24: 'j'
  of 0x25: 'k'
  of 0x26: 'l'
  of 0x27: ';'
  of 0x28: '\''
  of 0x29: '`'
  of 0x2B: '\\'
  of 0x2C: 'z'
  of 0x2D: 'x'
  of 0x2E: 'c'
  of 0x2F: 'v'
  of 0x30: 'b'
  of 0x31: 'n'
  of 0x32: 'm'
  of 0x33: ','
  of 0x34: '.'
  of 0x35: '/'
  of 0x39: ' '
  else: '\0'

proc shiftedKey(code: int): char =
  case code
  of 0x02: '!'
  of 0x03: '@'
  of 0x04: '#'
  of 0x05: '$'
  of 0x06: '%'
  of 0x07: '^'
  of 0x08: '&'
  of 0x09: '*'
  of 0x0A: '('
  of 0x0B: ')'
  of 0x0C: '_'
  of 0x0D: '+'
  of 0x0E: '\b'
  of 0x0F: '\t'
  of 0x1A: '{'
  of 0x1B: '}'
  of 0x1C: '\r'
  of 0x27: ':'
  of 0x28: '"'
  of 0x29: '~'
  of 0x2B: '|'
  of 0x33: '<'
  of 0x34: '>'
  of 0x35: '?'
  of 0x39: ' '
  else: '\0'

proc translateKey(state: KeyboardState, code: int): char =
  let base = baseKey(code)
  if base == '\0':
    return '\0'
  let shift = state.leftShift or state.rightShift
  if base >= 'a' and base <= 'z':
    let upper = shift xor state.capsLock
    if upper:
      return char(ord(base) - 32)
    return base
  if shift:
    let shifted = shiftedKey(code)
    if shifted != '\0':
      return shifted
  base

proc keyboardHandleScancode*(state: var KeyboardState,
    scancode: uint8): int =
  ## Feed one scan-code-set-1 byte. Returns an ASCII/control byte 0..127, or
  ## -1 when the byte only changed state/prefix/modifier or is ignored.
  if state.e1Remaining > 0'u8:
    state.e1Remaining = state.e1Remaining - 1'u8
    return -1
  if scancode == 0xE1'u8:
    state.e1Remaining = 5'u8
    state.extended = false
    return -1
  if scancode == 0xE0'u8:
    state.extended = true
    return -1
  let release = (scancode and 0x80'u8) != 0'u8
  let code = int(scancode and 0x7F'u8)
  if state.extended:
    state.extended = false
    # Extended keys are ignored for now, but keep right-Ctrl state coherent.
    if code == 0x1D:
      state.ctrl = not release
    return -1
  case code
  of 0x2A:
    state.leftShift = not release
    return -1
  of 0x36:
    state.rightShift = not release
    return -1
  of 0x1D:
    state.ctrl = not release
    return -1
  of 0x38:
    state.alt = not release
    return -1
  of 0x3A:
    if not release:
      state.capsLock = not state.capsLock
    return -1
  else:
    discard
  if release:
    return -1
  let ch = translateKey(state, code)
  if ch == '\0':
    return -1
  if state.ctrl:
    let c = ord(ch)
    if c >= ord('a') and c <= ord('z'):
      return c - ord('a') + 1
    if c >= ord('A') and c <= ord('Z'):
      return c - ord('A') + 1
  int(uint8(ord(ch)))
