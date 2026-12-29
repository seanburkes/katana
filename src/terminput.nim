## Pure bounded encoders for terminal input reporting modes.
##
## This milestone tracks bracketed-paste and mouse reporting modes and encodes
## synthetic input events into the protocol bytes a program reads from stdin.
## There is no mouse driver or paste source yet; the console self-test exercises
## these encoders directly.

const
  PasteStart = [0x1b'u8, uint8(ord('[')), uint8(ord('2')), uint8(ord('0')),
    uint8(ord('0')), uint8(ord('~'))]
  PasteEnd = [0x1b'u8, uint8(ord('[')), uint8(ord('2')), uint8(ord('0')),
    uint8(ord('1')), uint8(ord('~'))]
  MaxX10Coord* = 223'u32

type
  MouseMode* = enum
    mmOff,
    mmNormal,
    mmButton,
    mmAny

  TerminalInputModes* = object
    bracketedPaste*: bool
    mouseMode*: MouseMode
    mouseSgr*: bool

  MouseEvent* = object
    button*: uint8 # 0 left, 1 middle, 2 right, 3 none, 64 wheel up, 65 wheel down
    col*: uint32 # 1-based
    row*: uint32 # 1-based
    press*: bool
    motion*: bool
    shift*: bool
    meta*: bool
    ctrl*: bool

proc mouseButtonCode(button: uint8): bool =
  button <= 3'u8 or button == 64'u8 or button == 65'u8

proc appendByte(dst: ptr uint8, cap: uint64, pos: var uint64,
    value: uint8): bool =
  if pos >= cap:
    return false
  cast[ptr UncheckedArray[uint8]](dst)[int(pos)] = value
  pos = pos + 1'u64
  true

proc appendLiteral(dst: ptr uint8, cap: uint64, pos: var uint64,
    s: static string): bool =
  for i in 0 ..< s.len:
    if not appendByte(dst, cap, pos, uint8(ord(s[i]))):
      return false
  true

proc appendDec(dst: ptr uint8, cap: uint64, pos: var uint64,
    value: uint64): bool =
  var digits: array[20, uint8]
  var count = 0
  var x = value
  if x == 0'u64:
    return appendByte(dst, cap, pos, uint8(ord('0')))
  while x > 0'u64:
    digits[count] = uint8(ord('0') + int(x mod 10'u64))
    inc count
    x = x div 10'u64
  while count > 0:
    dec count
    if not appendByte(dst, cap, pos, digits[count]):
      return false
  true

proc encodeMouseEvent*(modes: TerminalInputModes, ev: MouseEvent,
    dst: ptr uint8, cap: uint64): uint64 =
  ## Encode one mouse event according to the active reporting mode. Returns 0
  ## when reporting is off, the event is filtered, the button is invalid, the
  ## destination is too small, or X10 coordinates exceed 223.
  if dst.isNil or cap == 0'u64 or modes.mouseMode == mmOff:
    return 0'u64
  if ev.col == 0'u32 or ev.row == 0'u32 or not mouseButtonCode(ev.button):
    return 0'u64
  if ev.motion:
    if modes.mouseMode == mmNormal:
      return 0'u64
    if modes.mouseMode == mmButton and not ev.press:
      return 0'u64
  if not ev.press and ev.motion:
    return 0'u64
  if ev.button >= 64'u8 and (ev.motion or not ev.press):
    return 0'u64

  var code = uint64(ev.button)
  if ev.motion:
    code = code or 32'u64
  if ev.shift:
    code = code or 4'u64
  if ev.meta:
    code = code or 8'u64
  if ev.ctrl:
    code = code or 16'u64

  var pos = 0'u64
  if modes.mouseSgr:
    if not appendLiteral(dst, cap, pos, "\x1b[<"):
      return 0'u64
    if not appendDec(dst, cap, pos, code):
      return 0'u64
    if not appendByte(dst, cap, pos, uint8(ord(';'))):
      return 0'u64
    if not appendDec(dst, cap, pos, uint64(ev.col)):
      return 0'u64
    if not appendByte(dst, cap, pos, uint8(ord(';'))):
      return 0'u64
    if not appendDec(dst, cap, pos, uint64(ev.row)):
      return 0'u64
    let finalByte = if ev.press: uint8(ord('M')) else: uint8(ord('m'))
    if not appendByte(dst, cap, pos, finalByte):
      return 0'u64
    return pos

  if ev.col > MaxX10Coord or ev.row > MaxX10Coord:
    return 0'u64
  var x10Code = code
  if not ev.press:
    x10Code = 3'u64
    if ev.shift:
      x10Code = x10Code or 4'u64
    if ev.meta:
      x10Code = x10Code or 8'u64
    if ev.ctrl:
      x10Code = x10Code or 16'u64
  if not appendLiteral(dst, cap, pos, "\x1b[M"):
    return 0'u64
  if not appendByte(dst, cap, pos, uint8(x10Code + 32'u64)):
    return 0'u64
  if not appendByte(dst, cap, pos, uint8(uint64(ev.col) + 32'u64)):
    return 0'u64
  if not appendByte(dst, cap, pos, uint8(uint64(ev.row) + 32'u64)):
    return 0'u64
  pos

proc encodeBracketedPaste*(modes: TerminalInputModes, src: ptr uint8,
    length: uint64, dst: ptr uint8, cap: uint64): uint64 =
  ## Wrap pasted bytes in `CSI 200~ ... CSI 201~` when bracketed paste is on.
  if not modes.bracketedPaste or dst.isNil or
      (length > 0'u64 and src.isNil):
    return 0'u64
  if cap < 12'u64 or length > cap - 12'u64:
    return 0'u64
  var pos = 0'u64
  for b in PasteStart:
    if not appendByte(dst, cap, pos, b):
      return 0'u64
  if length > 0'u64:
    let s = cast[ptr UncheckedArray[uint8]](src)
    var i = 0'u64
    while i < length:
      if not appendByte(dst, cap, pos, s[int(i)]):
        return 0'u64
      i = i + 1'u64
  for b in PasteEnd:
    if not appendByte(dst, cap, pos, b):
      return 0'u64
  pos
