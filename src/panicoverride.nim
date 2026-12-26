## panicoverride.nim is included inside Nim's system module for --os:standalone.
## Both entry points route to the COM1 driver; panic fails closed.

proc katanaSerialWriteRaw(s: string) {.importc: "katana_serial_write_raw", cdecl.}
proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc rawoutput(s: string) {.nimcall.} =
  katanaSerialWriteRaw(s)

proc panic(s: string) {.nimcall.} =
  katanaSerialWriteRaw("KATANA: PANIC: ")
  katanaSerialWriteRaw(s)
  katanaSerialWriteRaw("\n")
  katanaHalt()
