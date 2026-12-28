## Single system console terminal device.
##
## Reading drains the existing interrupt-fed console input ring and uses the
## same wait channel/blocking contract as the old fd-0 special case. Writing
## uses the terminal sink so framebuffer ANSI rendering and raw COM1 mirroring
## stay unchanged. Line discipline and signals belong to later milestones; this
## device passes bytes through verbatim.

import ./console
import ./consoleinput

const
  TtyAccessRead* = 0'u8
  TtyAccessWrite* = 1'u8
  TtyAccessReadWrite* = 2'u8
  TtyAccessMask* = 3'u8

proc ttyCanRead*(access: uint8): bool {.inline.} =
  (access and TtyAccessWrite) == 0'u8 or
    (access and TtyAccessReadWrite) == TtyAccessReadWrite

proc ttyCanWrite*(access: uint8): bool {.inline.} =
  (access and TtyAccessWrite) != 0'u8 or
    (access and TtyAccessReadWrite) == TtyAccessReadWrite

proc ttyWriteBytes*(src: ptr uint8, length: uint64): bool =
  ## Render/write bytes through the console terminal sink. Returns false only
  ## when the underlying framebuffer or serial sink reports failure.
  if src.isNil and length > 0'u64:
    return false
  let bytes = cast[ptr UncheckedArray[uint8]](src)
  var i = 0'u64
  while i < length:
    if not consoleWriteTerminalChar(char(bytes[int(i)])):
      return false
    i = i + 1'u64
  true

proc ttyInputPeek*(dst: ptr uint8, maxLen: uint64, outN: var uint64): bool =
  consoleInputPeek(dst, maxLen, outN)

proc ttyInputConsume*(amount: uint64) =
  consoleInputConsume(amount)

proc ttyInputWaitBlocked*() {.inline.} =
  consoleInputWaitBlocked()

proc ttyInputWaitChannel*(): pointer {.inline.} =
  consoleWaitChannelAddr()
