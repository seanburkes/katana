## Bounded incremental UTF-8 decoder and Unicode cell-width classifier.
##
## Pure, allocation-free byte state machine. One `utf8Feed` accepts one byte
## and reports either that a sequence is incomplete, that one scalar completed,
## or that the bytes were invalid. Invalid sequences produce U+FFFD at the
## caller; when a non-continuation byte interrupted a partial sequence,
## `reprocess` tells the caller to feed that same byte again in ground state.
## Decoding never buffers more than three continuation bytes (4-byte scalars),
## rejects overlong forms, UTF-16 surrogates, and values above U+10FFFF.

const
  Utf8Replacement* = 0xFFFD'u32
  Utf8MaxBytes* = 4

type
  Utf8Status* = enum
    usNeedMore,
    usScalar,
    usInvalid

  Utf8Step* = object
    status*: Utf8Status
    codepoint*: uint32
    reprocess*: bool

  Utf8Decoder* = object
    codepoint*: uint32
    remaining*: uint8
    minCodepoint*: uint32

proc utf8Reset*(decoder: var Utf8Decoder) {.inline.} =
  decoder.codepoint = 0'u32
  decoder.remaining = 0'u8
  decoder.minCodepoint = 0'u32

proc utf8IsContinuation(b: uint8): bool {.inline.} =
  (b and 0xC0'u8) == 0x80'u8

proc utf8CanStart(b: uint8): bool {.inline.} =
  b < 0x80'u8 or (b >= 0xC2'u8 and b <= 0xF4'u8)

proc utf8Feed*(decoder: var Utf8Decoder, b: uint8): Utf8Step =
  ## Consume one byte. For `usInvalid`, `reprocess` is true when the byte was
  ## not part of the invalid partial sequence and should be fed again after
  ## the decoder reset.
  result = Utf8Step(status: usNeedMore, codepoint: 0'u32, reprocess: false)
  if decoder.remaining > 0'u8:
    if not utf8IsContinuation(b):
      let restart = utf8CanStart(b)
      utf8Reset(decoder)
      result.status = usInvalid
      result.reprocess = restart
      return result
    decoder.codepoint = (decoder.codepoint shl 6) or
      uint32(b and 0x3F'u8)
    decoder.remaining = decoder.remaining - 1'u8
    if decoder.remaining > 0'u8:
      return result
    let cp = decoder.codepoint
    let minCp = decoder.minCodepoint
    utf8Reset(decoder)
    if cp < minCp or cp > 0x10FFFF'u32 or
        (cp >= 0xD800'u32 and cp <= 0xDFFF'u32):
      result.status = usInvalid
      return result
    result.status = usScalar
    result.codepoint = cp
    return result

  if b < 0x80'u8:
    result.status = usScalar
    result.codepoint = uint32(b)
  elif b >= 0xC2'u8 and b <= 0xDF'u8:
    decoder.codepoint = uint32(b and 0x1F'u8)
    decoder.remaining = 1'u8
    decoder.minCodepoint = 0x80'u32
  elif b >= 0xE0'u8 and b <= 0xEF'u8:
    decoder.codepoint = uint32(b and 0x0F'u8)
    decoder.remaining = 2'u8
    decoder.minCodepoint = 0x800'u32
  elif b >= 0xF0'u8 and b <= 0xF4'u8:
    decoder.codepoint = uint32(b and 0x07'u8)
    decoder.remaining = 3'u8
    decoder.minCodepoint = 0x10000'u32
  else:
    # C0/C1 (overlong leads), F5..FF, and lone continuation bytes.
    result.status = usInvalid

proc inRange(cp, lo, hi: uint32): bool {.inline.} =
  cp >= lo and cp <= hi

proc utf8Encode*(cp: uint32, dst: var array[4, uint8]): uint8 =
  ## Encode one valid scalar into canonical UTF-8 bytes. Returns 0 for
  ## surrogates or values outside the Unicode scalar range.
  if cp < 0x80'u32:
    dst[0] = uint8(cp)
    return 1'u8
  if cp < 0x800'u32:
    dst[0] = uint8(0xC0'u32 or (cp shr 6))
    dst[1] = uint8(0x80'u32 or (cp and 0x3F'u32))
    return 2'u8
  if cp >= 0xD800'u32 and cp <= 0xDFFF'u32:
    return 0'u8
  if cp < 0x10000'u32:
    dst[0] = uint8(0xE0'u32 or (cp shr 12))
    dst[1] = uint8(0x80'u32 or ((cp shr 6) and 0x3F'u32))
    dst[2] = uint8(0x80'u32 or (cp and 0x3F'u32))
    return 3'u8
  if cp <= 0x10FFFF'u32:
    dst[0] = uint8(0xF0'u32 or (cp shr 18))
    dst[1] = uint8(0x80'u32 or ((cp shr 12) and 0x3F'u32))
    dst[2] = uint8(0x80'u32 or ((cp shr 6) and 0x3F'u32))
    dst[3] = uint8(0x80'u32 or (cp and 0x3F'u32))
    return 4'u8
  0'u8

proc utf8CellWidth*(cp: uint32): uint8 =
  ## Zero-based display width of one scalar: 0 for combining/format/style
  ## scalars, 2 for East Asian wide/fullwidth and emoji ranges, else 1.
  if cp < 0x20'u32 or (cp >= 0x7F'u32 and cp < 0xA0'u32):
    return 0'u8
  # Combining marks, variation selectors, zero-width format controls, and
  # Hangul Jamo medial/final vowels and finals.
  if inRange(cp, 0x0300'u32, 0x036F'u32) or
      inRange(cp, 0x0483'u32, 0x0489'u32) or
      inRange(cp, 0x0591'u32, 0x05BD'u32) or
      cp == 0x05BF'u32 or
      inRange(cp, 0x05C1'u32, 0x05C2'u32) or
      inRange(cp, 0x05C4'u32, 0x05C5'u32) or
      cp == 0x05C7'u32 or
      inRange(cp, 0x0610'u32, 0x061A'u32) or
      inRange(cp, 0x064B'u32, 0x065F'u32) or
      cp == 0x0670'u32 or
      inRange(cp, 0x06D6'u32, 0x06DC'u32) or
      inRange(cp, 0x06DF'u32, 0x06E4'u32) or
      inRange(cp, 0x06E7'u32, 0x06E8'u32) or
      inRange(cp, 0x06EA'u32, 0x06ED'u32) or
      cp == 0x0711'u32 or
      inRange(cp, 0x0730'u32, 0x074A'u32) or
      inRange(cp, 0x07A6'u32, 0x07B0'u32) or
      inRange(cp, 0x07EB'u32, 0x07F3'u32) or
      inRange(cp, 0x0816'u32, 0x0819'u32) or
      inRange(cp, 0x081B'u32, 0x0823'u32) or
      inRange(cp, 0x0825'u32, 0x0827'u32) or
      inRange(cp, 0x0829'u32, 0x082D'u32) or
      inRange(cp, 0x0859'u32, 0x085B'u32) or
      inRange(cp, 0x08D3'u32, 0x0902'u32) or
      cp == 0x093A'u32 or cp == 0x093C'u32 or
      inRange(cp, 0x0941'u32, 0x0948'u32) or
      cp == 0x094D'u32 or
      inRange(cp, 0x0951'u32, 0x0957'u32) or
      inRange(cp, 0x0962'u32, 0x0963'u32) or
      inRange(cp, 0x0981'u32, 0x0981'u32) or
      cp == 0x09BC'u32 or
      inRange(cp, 0x09C1'u32, 0x09C4'u32) or
      cp == 0x09CD'u32 or
      inRange(cp, 0x0A01'u32, 0x0A02'u32) or
      cp == 0x0A3C'u32 or
      inRange(cp, 0x0A41'u32, 0x0A42'u32) or
      inRange(cp, 0x0A47'u32, 0x0A48'u32) or
      inRange(cp, 0x0A4B'u32, 0x0A4D'u32) or
      cp == 0x0A51'u32 or
      inRange(cp, 0x0A70'u32, 0x0A71'u32) or
      cp == 0x0A75'u32 or
      inRange(cp, 0x0B01'u32, 0x0B01'u32) or
      cp == 0x0B3C'u32 or cp == 0x0B3F'u32 or
      inRange(cp, 0x0B41'u32, 0x0B44'u32) or
      cp == 0x0B4D'u32 or
      cp == 0x0B56'u32 or
      inRange(cp, 0x0B62'u32, 0x0B63'u32) or
      cp == 0x0B82'u32 or
      inRange(cp, 0x0BC0'u32, 0x0BC0'u32) or
      cp == 0x0BCD'u32 or
      cp == 0x0C00'u32 or
      inRange(cp, 0x0C3E'u32, 0x0C40'u32) or
      inRange(cp, 0x0C46'u32, 0x0C48'u32) or
      inRange(cp, 0x0C4A'u32, 0x0C4D'u32) or
      inRange(cp, 0x0C55'u32, 0x0C56'u32) or
      inRange(cp, 0x0C62'u32, 0x0C63'u32) or
      cp == 0x0C81'u32 or
      cp == 0x0CBC'u32 or
      cp == 0x0CBF'u32 or
      cp == 0x0CC6'u32 or
      inRange(cp, 0x0CCC'u32, 0x0CCD'u32) or
      inRange(cp, 0x0CE2'u32, 0x0CE3'u32) or
      inRange(cp, 0x0D00'u32, 0x0D01'u32) or
      inRange(cp, 0x0D3B'u32, 0x0D3C'u32) or
      inRange(cp, 0x0D41'u32, 0x0D44'u32) or
      cp == 0x0D4D'u32 or
      inRange(cp, 0x0D62'u32, 0x0D63'u32) or
      cp == 0x0DCA'u32 or
      inRange(cp, 0x0DD2'u32, 0x0DD4'u32) or
      cp == 0x0DD6'u32 or
      cp == 0x0E31'u32 or
      inRange(cp, 0x0E34'u32, 0x0E3A'u32) or
      inRange(cp, 0x0E47'u32, 0x0E4E'u32) or
      cp == 0x0EB1'u32 or
      inRange(cp, 0x0EB4'u32, 0x0EBC'u32) or
      inRange(cp, 0x0EC8'u32, 0x0ECD'u32) or
      inRange(cp, 0x0F18'u32, 0x0F19'u32) or
      cp == 0x0F35'u32 or cp == 0x0F37'u32 or cp == 0x0F39'u32 or
      inRange(cp, 0x0F71'u32, 0x0F7E'u32) or
      inRange(cp, 0x0F80'u32, 0x0F84'u32) or
      inRange(cp, 0x0F86'u32, 0x0F87'u32) or
      inRange(cp, 0x0F8D'u32, 0x0F97'u32) or
      inRange(cp, 0x0F99'u32, 0x0FBC'u32) or
      cp == 0x0FC6'u32 or
      inRange(cp, 0x102D'u32, 0x1030'u32) or
      inRange(cp, 0x1032'u32, 0x1037'u32) or
      inRange(cp, 0x1039'u32, 0x103A'u32) or
      inRange(cp, 0x103D'u32, 0x103E'u32) or
      inRange(cp, 0x1058'u32, 0x1059'u32) or
      inRange(cp, 0x105E'u32, 0x1060'u32) or
      inRange(cp, 0x1071'u32, 0x1074'u32) or
      cp == 0x1082'u32 or
      inRange(cp, 0x1085'u32, 0x1086'u32) or
      cp == 0x108D'u32 or
      cp == 0x109D'u32 or
      inRange(cp, 0x1160'u32, 0x11FF'u32) or
      inRange(cp, 0x135D'u32, 0x135F'u32) or
      inRange(cp, 0x1712'u32, 0x1714'u32) or
      inRange(cp, 0x1732'u32, 0x1734'u32) or
      inRange(cp, 0x1752'u32, 0x1753'u32) or
      inRange(cp, 0x1772'u32, 0x1773'u32) or
      inRange(cp, 0x17B4'u32, 0x17B5'u32) or
      inRange(cp, 0x17B7'u32, 0x17BD'u32) or
      cp == 0x17C6'u32 or
      inRange(cp, 0x17C9'u32, 0x17D3'u32) or
      cp == 0x17DD'u32 or
      inRange(cp, 0x180B'u32, 0x180D'u32) or
      cp == 0x1885'u32 or cp == 0x1886'u32 or cp == 0x18A9'u32 or
      inRange(cp, 0x1920'u32, 0x1922'u32) or
      inRange(cp, 0x1927'u32, 0x1928'u32) or
      cp == 0x1932'u32 or
      inRange(cp, 0x1939'u32, 0x193B'u32) or
      inRange(cp, 0x1A17'u32, 0x1A18'u32) or
      cp == 0x1A1B'u32 or
      cp == 0x1A56'u32 or
      inRange(cp, 0x1A58'u32, 0x1A5E'u32) or
      cp == 0x1A60'u32 or cp == 0x1A62'u32 or
      inRange(cp, 0x1A65'u32, 0x1A6C'u32) or
      inRange(cp, 0x1A73'u32, 0x1A7C'u32) or
      cp == 0x1A7F'u32 or
      inRange(cp, 0x1AB0'u32, 0x1AFF'u32) or
      inRange(cp, 0x1B00'u32, 0x1B03'u32) or
      cp == 0x1B34'u32 or
      inRange(cp, 0x1B36'u32, 0x1B3A'u32) or
      cp == 0x1B3C'u32 or cp == 0x1B42'u32 or
      inRange(cp, 0x1B6B'u32, 0x1B73'u32) or
      inRange(cp, 0x1B80'u32, 0x1B81'u32) or
      inRange(cp, 0x1BA2'u32, 0x1BA5'u32) or
      inRange(cp, 0x1BA8'u32, 0x1BA9'u32) or
      inRange(cp, 0x1BAB'u32, 0x1BAD'u32) or
      cp == 0x1BE6'u32 or
      inRange(cp, 0x1BE8'u32, 0x1BE9'u32) or
      cp == 0x1BED'u32 or
      inRange(cp, 0x1BEF'u32, 0x1BF1'u32) or
      inRange(cp, 0x1C2C'u32, 0x1C33'u32) or
      inRange(cp, 0x1C36'u32, 0x1C37'u32) or
      inRange(cp, 0x1CD0'u32, 0x1CD2'u32) or
      inRange(cp, 0x1CD4'u32, 0x1CE0'u32) or
      inRange(cp, 0x1CE2'u32, 0x1CE8'u32) or
      cp == 0x1CED'u32 or cp == 0x1CF4'u32 or
      inRange(cp, 0x1CF8'u32, 0x1CF9'u32) or
      inRange(cp, 0x1DC0'u32, 0x1DFF'u32) or
      inRange(cp, 0x200B'u32, 0x200F'u32) or
      inRange(cp, 0x202A'u32, 0x202E'u32) or
      inRange(cp, 0x2060'u32, 0x206F'u32) or
      inRange(cp, 0x20D0'u32, 0x20FF'u32) or
      inRange(cp, 0x2CEF'u32, 0x2CF1'u32) or
      cp == 0x2D7F'u32 or
      inRange(cp, 0x2DE0'u32, 0x2DFF'u32) or
      inRange(cp, 0x302A'u32, 0x302D'u32) or
      inRange(cp, 0x3099'u32, 0x309A'u32) or
      inRange(cp, 0xA66F'u32, 0xA672'u32) or
      inRange(cp, 0xA674'u32, 0xA67D'u32) or
      inRange(cp, 0xA69E'u32, 0xA69F'u32) or
      inRange(cp, 0xA6F0'u32, 0xA6F1'u32) or
      cp == 0xA802'u32 or cp == 0xA806'u32 or cp == 0xA80B'u32 or
      inRange(cp, 0xA825'u32, 0xA826'u32) or
      cp == 0xA8C4'u32 or cp == 0xA8E0'u32 or
      inRange(cp, 0xA8E2'u32, 0xA8F1'u32) or
      cp == 0xA926'u32 or
      inRange(cp, 0xA947'u32, 0xA951'u32) or
      inRange(cp, 0xA980'u32, 0xA982'u32) or
      cp == 0xA9B3'u32 or
      inRange(cp, 0xA9B6'u32, 0xA9B9'u32) or
      inRange(cp, 0xA9BC'u32, 0xA9BD'u32) or
      cp == 0xA9E5'u32 or
      inRange(cp, 0xAA29'u32, 0xAA2E'u32) or
      inRange(cp, 0xAA31'u32, 0xAA32'u32) or
      inRange(cp, 0xAA35'u32, 0xAA36'u32) or
      cp == 0xAA43'u32 or cp == 0xAA4C'u32 or cp == 0xAA7C'u32 or
      cp == 0xAAB0'u32 or
      inRange(cp, 0xAAB2'u32, 0xAAB4'u32) or
      inRange(cp, 0xAAB7'u32, 0xAAB8'u32) or
      inRange(cp, 0xAABE'u32, 0xAABF'u32) or cp == 0xAAC1'u32 or
      cp == 0xAAEC'u32 or cp == 0xAAED'u32 or
      cp == 0xAAF6'u32 or cp == 0xABE5'u32 or cp == 0xABE8'u32 or
      cp == 0xABED'u32 or cp == 0xFB1E'u32 or
      inRange(cp, 0xFE00'u32, 0xFE0F'u32) or
      inRange(cp, 0xFE20'u32, 0xFE2F'u32) or
      cp == 0xFEFF'u32 or
      inRange(cp, 0xFFF9'u32, 0xFFFB'u32) or
      inRange(cp, 0x101FD'u32, 0x101FD'u32) or
      inRange(cp, 0x102E0'u32, 0x102E0'u32) or
      inRange(cp, 0x10376'u32, 0x1037A'u32) or
      inRange(cp, 0x10A01'u32, 0x10A03'u32) or
      inRange(cp, 0x10A05'u32, 0x10A06'u32) or
      inRange(cp, 0x10A0C'u32, 0x10A0F'u32) or
      inRange(cp, 0x10A38'u32, 0x10A3A'u32) or
      cp == 0x10A3F'u32 or
      inRange(cp, 0x10AE5'u32, 0x10AE6'u32) or
      inRange(cp, 0x11001'u32, 0x11001'u32) or
      inRange(cp, 0x11038'u32, 0x11046'u32) or
      inRange(cp, 0x1107F'u32, 0x11081'u32) or
      inRange(cp, 0x110B3'u32, 0x110B6'u32) or
      inRange(cp, 0x110B9'u32, 0x110BA'u32) or
      inRange(cp, 0x11100'u32, 0x11102'u32) or
      inRange(cp, 0x11127'u32, 0x1112B'u32) or
      inRange(cp, 0x1112D'u32, 0x11134'u32) or
      cp == 0x11173'u32 or
      inRange(cp, 0x11180'u32, 0x11181'u32) or
      inRange(cp, 0x111B6'u32, 0x111BE'u32) or
      inRange(cp, 0x111CA'u32, 0x111CC'u32) or
      inRange(cp, 0x1122F'u32, 0x11231'u32) or
      cp == 0x11234'u32 or
      inRange(cp, 0x11236'u32, 0x11237'u32) or
      cp == 0x1123E'u32 or
      inRange(cp, 0x112DF'u32, 0x112DF'u32) or
      inRange(cp, 0x112E3'u32, 0x112EA'u32) or
      inRange(cp, 0x11300'u32, 0x11301'u32) or
      inRange(cp, 0x1133C'u32, 0x1133C'u32) or
      cp == 0x11340'u32 or
      inRange(cp, 0x11366'u32, 0x1136C'u32) or
      inRange(cp, 0x11370'u32, 0x11374'u32) or
      inRange(cp, 0x11438'u32, 0x1143F'u32) or
      inRange(cp, 0x11442'u32, 0x11444'u32) or
      cp == 0x11446'u32 or
      inRange(cp, 0x114B3'u32, 0x114B8'u32) or
      cp == 0x114BA'u32 or
      inRange(cp, 0x114BF'u32, 0x114C0'u32) or
      inRange(cp, 0x114C2'u32, 0x114C3'u32) or
      inRange(cp, 0x115B2'u32, 0x115B5'u32) or
      inRange(cp, 0x115BC'u32, 0x115BD'u32) or
      inRange(cp, 0x115BF'u32, 0x115C0'u32) or
      inRange(cp, 0x115DC'u32, 0x115DD'u32) or
      inRange(cp, 0x11633'u32, 0x1163A'u32) or
      cp == 0x1163D'u32 or
      inRange(cp, 0x1163F'u32, 0x11640'u32) or
      cp == 0x116AB'u32 or cp == 0x116AD'u32 or
      inRange(cp, 0x116B0'u32, 0x116B5'u32) or
      cp == 0x116B7'u32 or
      inRange(cp, 0x1171D'u32, 0x1171F'u32) or
      inRange(cp, 0x11722'u32, 0x11725'u32) or
      inRange(cp, 0x11727'u32, 0x1172B'u32) or
      inRange(cp, 0x11A01'u32, 0x11A06'u32) or
      inRange(cp, 0x11A09'u32, 0x11A0A'u32) or
      inRange(cp, 0x11A33'u32, 0x11A38'u32) or
      inRange(cp, 0x11A3B'u32, 0x11A3E'u32) or
      cp == 0x11A47'u32 or
      inRange(cp, 0x11A51'u32, 0x11A56'u32) or
      inRange(cp, 0x11A59'u32, 0x11A5B'u32) or
      inRange(cp, 0x11A8A'u32, 0x11A96'u32) or
      inRange(cp, 0x11A98'u32, 0x11A99'u32) or
      inRange(cp, 0x11C30'u32, 0x11C36'u32) or
      inRange(cp, 0x11C38'u32, 0x11C3D'u32) or
      cp == 0x11C3F'u32 or
      inRange(cp, 0x11C92'u32, 0x11CA7'u32) or
      inRange(cp, 0x11CAA'u32, 0x11CB0'u32) or
      inRange(cp, 0x11CB2'u32, 0x11CB3'u32) or
      inRange(cp, 0x11CB5'u32, 0x11CB6'u32) or
      inRange(cp, 0x11D31'u32, 0x11D36'u32) or
      cp == 0x11D3A'u32 or
      inRange(cp, 0x11D3C'u32, 0x11D3D'u32) or
      inRange(cp, 0x11D3F'u32, 0x11D45'u32) or
      cp == 0x11D47'u32 or
      inRange(cp, 0x11D90'u32, 0x11D91'u32) or
      cp == 0x11D95'u32 or cp == 0x11D97'u32 or
      inRange(cp, 0x11EF3'u32, 0x11EF4'u32) or
      inRange(cp, 0x16AF0'u32, 0x16AF4'u32) or
      inRange(cp, 0x16B30'u32, 0x16B36'u32) or
      cp == 0x16F8F'u32 or
      inRange(cp, 0x16F92'u32, 0x16F92'u32) or
      inRange(cp, 0x1BC9D'u32, 0x1BC9E'u32) or
      inRange(cp, 0x1D167'u32, 0x1D169'u32) or
      inRange(cp, 0x1D17B'u32, 0x1D182'u32) or
      inRange(cp, 0x1D185'u32, 0x1D18B'u32) or
      inRange(cp, 0x1D1AA'u32, 0x1D1AD'u32) or
      inRange(cp, 0x1D242'u32, 0x1D244'u32) or
      inRange(cp, 0x1DA00'u32, 0x1DA36'u32) or
      inRange(cp, 0x1DA3B'u32, 0x1DA6C'u32) or
      cp == 0x1DA75'u32 or cp == 0x1DA84'u32 or
      inRange(cp, 0x1DA9B'u32, 0x1DA9F'u32) or
      inRange(cp, 0x1DAA1'u32, 0x1DAAF'u32) or
      inRange(cp, 0x1E000'u32, 0x1E006'u32) or
      inRange(cp, 0x1E008'u32, 0x1E018'u32) or
      inRange(cp, 0x1E01B'u32, 0x1E021'u32) or
      inRange(cp, 0x1E023'u32, 0x1E024'u32) or
      inRange(cp, 0x1E026'u32, 0x1E02A'u32) or
      inRange(cp, 0x1E8D0'u32, 0x1E8D6'u32) or
      inRange(cp, 0x1E944'u32, 0x1E94A'u32) or
      inRange(cp, 0xE0001'u32, 0xE0001'u32) or
      inRange(cp, 0xE0020'u32, 0xE007F'u32) or
      inRange(cp, 0xE0100'u32, 0xE01EF'u32):
    return 0'u8
  # East Asian Wide/Fullwidth and emoji ranges. Non-CJK extensions beyond the
  # BMP are restricted to commonly rendered wide blocks rather than all planes.
  if inRange(cp, 0x1100'u32, 0x115F'u32) or
      inRange(cp, 0x2329'u32, 0x232A'u32) or
      inRange(cp, 0x2E80'u32, 0x303E'u32) or
      inRange(cp, 0x3041'u32, 0x33FF'u32) or
      inRange(cp, 0x3400'u32, 0x4DBF'u32) or
      inRange(cp, 0x4E00'u32, 0x9FFF'u32) or
      inRange(cp, 0xA000'u32, 0xA4CF'u32) or
      inRange(cp, 0xA960'u32, 0xA97F'u32) or
      inRange(cp, 0xAC00'u32, 0xD7A3'u32) or
      inRange(cp, 0xF900'u32, 0xFAFF'u32) or
      inRange(cp, 0xFE10'u32, 0xFE19'u32) or
      inRange(cp, 0xFE30'u32, 0xFE6F'u32) or
      inRange(cp, 0xFF00'u32, 0xFF60'u32) or
      inRange(cp, 0xFFE0'u32, 0xFFE6'u32) or
      inRange(cp, 0x1B000'u32, 0x1B2FF'u32) or
      cp == 0x1F004'u32 or cp == 0x1F0CF'u32 or cp == 0x1F18E'u32 or
      inRange(cp, 0x1F191'u32, 0x1F19A'u32) or
      inRange(cp, 0x1F1E6'u32, 0x1F1FF'u32) or
      inRange(cp, 0x1F200'u32, 0x1F2FF'u32) or
      inRange(cp, 0x1F300'u32, 0x1F64F'u32) or
      inRange(cp, 0x1F680'u32, 0x1F6FF'u32) or
      inRange(cp, 0x1F900'u32, 0x1F9FF'u32) or
      inRange(cp, 0x1FA70'u32, 0x1FAFF'u32) or
      inRange(cp, 0x20000'u32, 0x2FFFD'u32) or
      inRange(cp, 0x30000'u32, 0x3FFFD'u32):
    return 2'u8
  1'u8
