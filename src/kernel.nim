## Katana kernel entry: bring up COM1, validate the Limine boot contract,
## install kernel-owned exception tables, validate physical memory, install
## kernel-owned page tables, emit the success line exactly once, run any
## compile-selected self-test, and halt forever.

import ./serial
import ./boot/limine
import ./exceptions
import ./memory
import ./paging

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: BOOT FAIL: ")
  discard serial.writeString(reason)
  discard serial.writeString("\n")
  katanaHalt()

proc kmain() {.exportc, cdecl.} =
  if not serial.serialInit():
    # COM1 is unusable, so no diagnostic can be sent; fail closed.
    katanaHalt()

  if not baseRevisionSupported():
    fail("unsupported Limine base revision")

  exceptionsInit()

  let memoryError = memoryInit()
  if memoryError != meOk:
    bootFailMemory(memoryError)

  let pagingError = pagingInit()
  if pagingError != pgOk:
    bootFailPaging(pagingError)

  if not serial.writeString("KATANA: BOOT OK\n"):
    katanaHalt()

  if memTestRequested():
    runMemorySelfTest()

  let testVector = excTestVector()
  if testVector >= 0:
    runExceptionTest(testVector)

  let pagingTest = pagingTestVariant()
  if pagingTest >= 0:
    runPagingTest(pagingTest)

  katanaHalt()
