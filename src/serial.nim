## Bounded polling driver for the 16550 UART on COM1 (0x3F8), 115200 8N1.
##
## All loops are bounded so a missing or wedged UART fails closed instead of
## hanging silently. Port I/O helpers live in src/boot/start.S.

const
  Com1Port = 0x3F8'u16
  RegData = 0'u16
  RegIer = 1'u16
  RegFcr = 2'u16
  RegLcr = 3'u16
  RegMcr = 4'u16
  RegLsr = 5'u16

  LsrDataReady = 0x01'u8
  LsrThrEmpty = 0x20'u8

  PollLimit = 1_000_000'u32

proc katanaOutb(port: uint16, value: uint8) {.importc: "katana_outb", cdecl.}
proc katanaInb(port: uint16): uint8 {.importc: "katana_inb", cdecl.}

proc outb(reg: uint16, value: uint8) {.inline.} =
  katanaOutb(Com1Port + reg, value)

proc inb(reg: uint16): uint8 {.inline.} =
  katanaInb(Com1Port + reg)

proc writeByte*(value: uint8): bool =
  var spins = PollLimit
  while (inb(RegLsr) and LsrThrEmpty) == 0'u8:
    if spins == 0'u32:
      return false
    dec spins
  outb(RegData, value)
  true

proc writeString*(s: string): bool =
  for i in 0 ..< s.len:
    if not writeByte(uint8(s[i])):
      return false
  true

proc rxReady*(): bool {.inline.} =
  (inb(RegLsr) and LsrDataReady) != 0'u8

proc readByteNow*(): uint8 {.inline.} =
  inb(RegData)

proc enableRxIrq*() =
  ## Enable only the received-data-available interrupt on COM1.
  outb(RegIer, 0x01'u8)

proc disableRxIrq*() =
  outb(RegIer, 0x00'u8)

proc serialInit*(): bool =
  outb(RegIer, 0x00'u8)   # disable all UART interrupts
  outb(RegLcr, 0x80'u8)   # DLAB on
  outb(RegData, 0x01'u8)  # divisor low: 115200 / 115200 = 1
  outb(RegIer, 0x00'u8)   # divisor high
  outb(RegLcr, 0x03'u8)   # 8N1, DLAB off
  outb(RegFcr, 0x07'u8)   # enable/flush FIFOs, 1-byte RX trigger
  outb(RegMcr, 0x0B'u8)   # DTR, RTS, OUT2

  # Bounded loopback self-test distinguishes a present UART from an absent one.
  outb(RegMcr, 0x1E'u8)   # loopback (bit 4), OUT2, OUT1, RTS
  outb(RegData, 0xAE'u8)
  var spins = PollLimit
  while (inb(RegLsr) and LsrDataReady) == 0'u8:
    if spins == 0'u32:
      outb(RegMcr, 0x0B'u8)
      return false
    dec spins
  let echoed = inb(RegData)
  outb(RegMcr, 0x0B'u8)
  if echoed != 0xAE'u8:
    return false
  true

## C-ABI bridge used by panicoverride.nim (which is included inside system).
proc katanaSerialWriteRaw(s: string) {.exportc: "katana_serial_write_raw", cdecl.} =
  discard writeString(s)
