## Bounded ANSI/VT control-sequence parser.
##
## Pure, allocation-free byte state machine. Feed one byte at a time; each call
## returns at most one console action. The parser never prints escape payload
## bytes itself and caps parameter count, digit values, and sequence length so
## malformed input cannot wedge the screen or capture later text forever.

const
  MaxAnsiParams* = 8
  MaxAnsiParamValue* = 9999'u32
  MaxAnsiSequenceLength* = 32

type
  AnsiState* = enum
    astGround,
    astEscape,
    astCsi,
    astCsiDiscard,
    asOsc,
    asOscEsc,
    asDcs,
    asDcsEsc

  AnsiParser* = object
    state*: AnsiState
    params*: array[MaxAnsiParams, uint32]
    paramCount*: int
    current*: uint32
    hasDigits*: bool
    paramOverflow*: bool
    sequenceLength*: int
    privateMark*: uint8
    invalid*: bool

  AnsiActionKind* = enum
    aaNone,
    aaPrint,
    aaControl,
    aaCursorUp,
    aaCursorDown,
    aaCursorForward,
    aaCursorBack,
    aaCursorNextLine,
    aaCursorPrevLine,
    aaCursorColumn,
    aaCursorRow,
    aaCursorPosition,
    aaEraseDisplay,
    aaEraseLine,
    aaSgr,
    aaSaveCursor,
    aaRestoreCursor,
    aaShowCursor,
    aaHideCursor,
    aaEnterAltScreen,
    aaLeaveAltScreen,
    aaSetScrollRegion,
    aaInsertChars,
    aaDeleteChars,
    aaEraseChars,
    aaInsertLines,
    aaDeleteLines,
    aaScrollUp,
    aaScrollDown,
    aaQueryStatus,
    aaQueryCursor,
    aaQueryPrimaryDa,
    aaQuerySecondaryDa,
    aaEnableBracketedPaste,
    aaDisableBracketedPaste,
    aaEnableMouseNormal,
    aaDisableMouseNormal,
    aaEnableMouseButton,
    aaDisableMouseButton,
    aaEnableMouseAny,
    aaDisableMouseAny,
    aaEnableMouseSgr,
    aaDisableMouseSgr,
    aaReset

  AnsiAction* = object
    kind*: AnsiActionKind
    ch*: char
    params*: array[MaxAnsiParams, uint32]
    paramCount*: int

proc ansiReset*(parser: var AnsiParser) =
  parser.state = astGround
  parser.paramCount = 0
  parser.current = 0'u32
  parser.hasDigits = false
  parser.paramOverflow = false
  parser.sequenceLength = 0
  parser.privateMark = 0'u8
  parser.invalid = false

proc ansiParam*(action: AnsiAction, index: int, default: uint32): uint32 =
  if index < 0 or index >= action.paramCount or
      index >= MaxAnsiParams:
    return default
  action.params[index]

proc ansiCountParam*(action: AnsiAction, index: int,
    default: uint32 = 1'u32): uint32 =
  ## Movement/count parameter: missing or zero means 1.
  let value = ansiParam(action, index, default)
  if value == 0'u32: 1'u32 else: value

proc ansiCoordParam*(action: AnsiAction, index: int,
    default: uint32 = 1'u32): uint32 =
  ## One-based coordinate parameter: missing or zero means 1.
  let value = ansiParam(action, index, default)
  if value == 0'u32: 1'u32 else: value

proc resetCsiFields(parser: var AnsiParser) =
  parser.paramCount = 0
  parser.current = 0'u32
  parser.hasDigits = false
  parser.paramOverflow = false
  parser.sequenceLength = 0
  parser.privateMark = 0'u8
  parser.invalid = false

proc appendParam(parser: var AnsiParser) =
  if parser.paramOverflow:
    return
  if parser.paramCount >= MaxAnsiParams:
    parser.paramOverflow = true
    return
  parser.params[parser.paramCount] = parser.current
  inc parser.paramCount
  parser.current = 0'u32
  parser.hasDigits = false

proc makeAction(parser: AnsiParser, kind: AnsiActionKind): AnsiAction =
  result.kind = kind
  result.params = parser.params
  result.paramCount = parser.paramCount

proc makeControl(ch: char): AnsiAction =
  result.kind = aaControl
  result.ch = ch

proc finishCsi(parser: var AnsiParser, finalByte: uint8): AnsiAction =
  if parser.invalid or parser.paramOverflow:
    return AnsiAction(kind: aaNone)
  if parser.hasDigits or parser.paramCount > 0:
    appendParam(parser)
    if parser.paramOverflow:
      return AnsiAction(kind: aaNone)

  if parser.privateMark != 0'u8:
    if parser.privateMark == uint8(ord('?')) and
        (finalByte == uint8(ord('h')) or finalByte == uint8(ord('l'))):
      if parser.paramCount != 1:
        return AnsiAction(kind: aaNone)
      let enable = finalByte == uint8(ord('h'))
      case parser.params[0]
      of 25'u32:
        return makeAction(parser, if enable: aaShowCursor else: aaHideCursor)
      of 1049'u32:
        return makeAction(parser, if enable: aaEnterAltScreen
          else: aaLeaveAltScreen)
      of 2004'u32:
        return makeAction(parser, if enable: aaEnableBracketedPaste
          else: aaDisableBracketedPaste)
      of 1000'u32:
        return makeAction(parser, if enable: aaEnableMouseNormal
          else: aaDisableMouseNormal)
      of 1002'u32:
        return makeAction(parser, if enable: aaEnableMouseButton
          else: aaDisableMouseButton)
      of 1003'u32:
        return makeAction(parser, if enable: aaEnableMouseAny
          else: aaDisableMouseAny)
      of 1006'u32:
        return makeAction(parser, if enable: aaEnableMouseSgr
          else: aaDisableMouseSgr)
      else:
        return AnsiAction(kind: aaNone)
    if parser.privateMark == uint8(ord('>')) and
        finalByte == uint8(ord('c')):
      if parser.paramCount == 0 or
          (parser.paramCount == 1 and parser.params[0] == 0'u32):
        return makeAction(parser, aaQuerySecondaryDa)
    return AnsiAction(kind: aaNone)

  case finalByte
  of uint8(ord('A')): return makeAction(parser, aaCursorUp)
  of uint8(ord('B')): return makeAction(parser, aaCursorDown)
  of uint8(ord('C')): return makeAction(parser, aaCursorForward)
  of uint8(ord('D')): return makeAction(parser, aaCursorBack)
  of uint8(ord('E')): return makeAction(parser, aaCursorNextLine)
  of uint8(ord('F')): return makeAction(parser, aaCursorPrevLine)
  of uint8(ord('G')): return makeAction(parser, aaCursorColumn)
  of uint8(ord('d')): return makeAction(parser, aaCursorRow)
  of uint8(ord('H')), uint8(ord('f')):
    return makeAction(parser, aaCursorPosition)
  of uint8(ord('J')): return makeAction(parser, aaEraseDisplay)
  of uint8(ord('K')): return makeAction(parser, aaEraseLine)
  of uint8(ord('m')): return makeAction(parser, aaSgr)
  of uint8(ord('s')): return makeAction(parser, aaSaveCursor)
  of uint8(ord('u')): return makeAction(parser, aaRestoreCursor)
  of uint8(ord('r')): return makeAction(parser, aaSetScrollRegion)
  of uint8(ord('@')): return makeAction(parser, aaInsertChars)
  of uint8(ord('P')): return makeAction(parser, aaDeleteChars)
  of uint8(ord('X')): return makeAction(parser, aaEraseChars)
  of uint8(ord('L')): return makeAction(parser, aaInsertLines)
  of uint8(ord('M')): return makeAction(parser, aaDeleteLines)
  of uint8(ord('S')): return makeAction(parser, aaScrollUp)
  of uint8(ord('T')): return makeAction(parser, aaScrollDown)
  of uint8(ord('n')):
    if parser.paramCount > 1:
      return AnsiAction(kind: aaNone)
    var code = 6'u32
    if parser.paramCount == 1 and parser.params[0] != 0'u32:
      code = parser.params[0]
    if code == 5'u32:
      return makeAction(parser, aaQueryStatus)
    elif code == 6'u32:
      return makeAction(parser, aaQueryCursor)
    return AnsiAction(kind: aaNone)
  of uint8(ord('c')):
    if parser.paramCount == 0 or
        (parser.paramCount == 1 and parser.params[0] == 0'u32):
      return makeAction(parser, aaQueryPrimaryDa)
    return AnsiAction(kind: aaNone)
  else:
    return AnsiAction(kind: aaNone)

proc ansiFeed*(parser: var AnsiParser, b: uint8): AnsiAction =
  ## Consume one byte and return the resulting action (or aaNone).
  case parser.state
  of astGround:
    if b == 0x1B'u8: # ESC
      parser.state = astEscape
      return AnsiAction(kind: aaNone)
    if b == 0x08'u8 or b == 0x09'u8 or b == 0x0A'u8 or b == 0x0D'u8 or
        b == 0x7F'u8:
      return makeControl(char(b))
    if b < 0x20'u8:
      return AnsiAction(kind: aaNone)
    if b == 0x7F'u8:
      return AnsiAction(kind: aaNone)
    result.kind = aaPrint
    result.ch = char(b)
  of astEscape:
    case b
    of uint8(ord('[')):
      parser.state = astCsi
      resetCsiFields(parser)
      return AnsiAction(kind: aaNone)
    of uint8(ord(']')):
      parser.state = asOsc
      return AnsiAction(kind: aaNone)
    of uint8(ord('P')):
      parser.state = asDcs
      return AnsiAction(kind: aaNone)
    of uint8(ord('7')):
      parser.state = astGround
      return AnsiAction(kind: aaSaveCursor)
    of uint8(ord('8')):
      parser.state = astGround
      return AnsiAction(kind: aaRestoreCursor)
    of uint8(ord('c')):
      parser.state = astGround
      return AnsiAction(kind: aaReset)
    of 0x1B'u8:
      parser.state = astEscape
      return AnsiAction(kind: aaNone)
    else:
      parser.state = astGround
      return AnsiAction(kind: aaNone)
  of astCsi:
    if parser.sequenceLength >= MaxAnsiSequenceLength:
      parser.state = astCsiDiscard
      return AnsiAction(kind: aaNone)
    inc parser.sequenceLength
    if b == 0x18'u8 or b == 0x1A'u8: # CAN/SUB abort
      parser.state = astGround
      return AnsiAction(kind: aaNone)
    if b == 0x1B'u8:
      parser.state = astEscape
      return AnsiAction(kind: aaNone)
    if b >= 0x30'u8 and b <= 0x39'u8: # digit
      let digit = uint32(b - 0x30'u8)
      if parser.current > (MaxAnsiParamValue - digit) div 10'u32:
        parser.current = MaxAnsiParamValue
      else:
        parser.current = parser.current * 10'u32 + digit
      parser.hasDigits = true
      return AnsiAction(kind: aaNone)
    if b == uint8(ord(';')):
      appendParam(parser)
      return AnsiAction(kind: aaNone)
    if b >= 0x3C'u8 and b <= 0x3F'u8: # private marker
      if parser.paramCount != 0 or parser.hasDigits or
          parser.privateMark != 0'u8 or parser.sequenceLength > 1:
        parser.invalid = true
      else:
        parser.privateMark = b
      return AnsiAction(kind: aaNone)
    if b >= 0x20'u8 and b <= 0x2F'u8: # intermediate
      parser.invalid = true
      return AnsiAction(kind: aaNone)
    if b >= 0x40'u8 and b <= 0x7E'u8:
      let action = finishCsi(parser, b)
      parser.state = astGround
      return action
    # Other C0/DEL bytes inside CSI are ignored while waiting for a final.
    return AnsiAction(kind: aaNone)
  of astCsiDiscard:
    if b == 0x18'u8 or b == 0x1A'u8:
      parser.state = astGround
    elif b == 0x1B'u8:
      parser.state = astEscape
    elif b >= 0x40'u8 and b <= 0x7E'u8:
      parser.state = astGround
    return AnsiAction(kind: aaNone)
  of asOsc:
    if b == 0x07'u8: # BEL terminates OSC
      parser.state = astGround
    elif b == 0x1B'u8:
      parser.state = asOscEsc
    elif b == 0x18'u8 or b == 0x1A'u8:
      parser.state = astGround
    return AnsiAction(kind: aaNone)
  of asOscEsc:
    if b == uint8(ord('\\')):
      parser.state = astGround
    elif b != 0x1B'u8:
      parser.state = asOsc
    return AnsiAction(kind: aaNone)
  of asDcs:
    if b == 0x1B'u8:
      parser.state = asDcsEsc
    elif b == 0x18'u8 or b == 0x1A'u8:
      parser.state = astGround
    return AnsiAction(kind: aaNone)
  of asDcsEsc:
    if b == uint8(ord('\\')):
      parser.state = astGround
    elif b != 0x1B'u8:
      parser.state = asDcs
    return AnsiAction(kind: aaNone)
