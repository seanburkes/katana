## ELF64 loader and process lifecycle self-test: malformed-image rejection
## without frame leaks, initial argv stack verification, kernel spawn/wait/reap,
## fault-tag status, and user SYS_SPAWN/SYS_WAIT error/blocking paths.

import ./address
import ./memory
import ./paging
import ./elf
import ./exceptions
import ./usermode
import ./tasks
import ./serial

const
  KatanaElfTest {.intdefine.} = -1
  MaxWaitYields = 1_000_000
  MalformedBufSize = 16 * 1024

var
  katanaElfParentStart {.importc: "katana_elf_parent_start".}: uint8
  katanaElfParentEnd {.importc: "katana_elf_parent_end".}: uint8
  katanaElfChildStart {.importc: "katana_elf_child_start".}: uint8
  katanaElfChildEnd {.importc: "katana_elf_child_end".}: uint8
  katanaElfFaultStart {.importc: "katana_elf_fault_start".}: uint8
  katanaElfFaultEnd {.importc: "katana_elf_fault_end".}: uint8
  mutatedElf: array[MalformedBufSize, uint8]

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: ELF FAIL: ")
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

proc parentPtr(): ptr uint8 = addr katanaElfParentStart
proc childPtr(): ptr uint8 = addr katanaElfChildStart
proc faultPtr(): ptr uint8 = addr katanaElfFaultStart

proc parentLen(): uint64 =
  cast[uint64](addr katanaElfParentEnd) -
    cast[uint64](addr katanaElfParentStart)

proc childLen(): uint64 =
  cast[uint64](addr katanaElfChildEnd) -
    cast[uint64](addr katanaElfChildStart)

proc faultLen(): uint64 =
  cast[uint64](addr katanaElfFaultEnd) -
    cast[uint64](addr katanaElfFaultStart)

proc setArg(arg: var ElfArg, s: static string) =
  arg.length = uint64(s.len)
  for i in 0 ..< s.len:
    arg.bytes[i] = uint8(ord(s[i]))
  for i in s.len ..< MaxElfArgLen:
    arg.bytes[i] = 0'u8

proc put16(buf: ptr UncheckedArray[uint8], off: int, value: uint16) =
  buf[off] = uint8(value and 0xFF'u16)
  buf[off + 1] = uint8((value shr 8) and 0xFF'u16)

proc put64(buf: ptr UncheckedArray[uint8], off: int, value: uint64) =
  for i in 0 ..< 8:
    buf[off + i] = uint8((value shr (i * 8)) and 0xFF'u64)

proc resetMutated(length: uint64) =
  let src = cast[ptr UncheckedArray[uint8]](childPtr())
  for i in 0 ..< int(length):
    mutatedElf[i] = src[i]

proc expectMalformed(expected: ElfError, label: string) =
  let framesBefore = freeFrameCount()
  let res = loadElf64Kernel(cast[ptr uint8](addr mutatedElf[0]), childLen(),
    nil, 0)
  if res.error != expected:
    discard serial.writeString("ELF: malformed case '")
    discard serial.writeString(label)
    discard serial.writeString("' got error ")
    writeU64(uint64(ord(res.error)))
    discard serial.writeString(" expected ")
    writeU64(uint64(ord(expected)))
    discard serial.writeString("\n")
    fail("malformed image result mismatch")
  if res.aspace.rootPhys != 0'u64:
    fail("rejected ELF kept an address space")
  if freeFrameCount() != framesBefore:
    fail("rejected ELF leaked frames")

proc testMalformed() =
  let len = childLen()
  if len > uint64(MalformedBufSize) or len < 512'u64:
    fail("fixture size out of test range")
  let buf = cast[ptr UncheckedArray[uint8]](addr mutatedElf[0])
  var cases = 0

  resetMutated(len); buf[0] = 0'u8
  expectMalformed(elfBadMagic, "magic"); inc cases

  resetMutated(len); buf[4] = 1'u8
  expectMalformed(elfBadClass, "class"); inc cases

  resetMutated(len); buf[5] = 2'u8
  expectMalformed(elfBadData, "data"); inc cases

  resetMutated(len); buf[6] = 0'u8
  expectMalformed(elfBadVersion, "version"); inc cases

  resetMutated(len); put16(buf, 16, 3'u16)
  expectMalformed(elfBadType, "type"); inc cases

  resetMutated(len); put16(buf, 18, 3'u16)
  expectMalformed(elfBadMachine, "machine"); inc cases

  resetMutated(len); put16(buf, 52, 63'u16)
  expectMalformed(elfBadHeader, "ehsize"); inc cases

  resetMutated(len); put16(buf, 54, 55'u16)
  expectMalformed(elfBadHeader, "phentsize"); inc cases

  resetMutated(len); put16(buf, 56, 0'u16)
  expectMalformed(elfBadProgramHeader, "phnum0"); inc cases

  resetMutated(len); put64(buf, 32, 0xFFFF'u64)
  expectMalformed(elfBadProgramHeader, "phoff-oob"); inc cases

  let trunc = loadElf64Kernel(childPtr(), 63'u64, nil, 0)
  if trunc.error != elfTooShort:
    fail("truncated header not rejected as too-short")
  inc cases

  # First PT_LOAD starts at phoff 64; p_flags is at +4.
  resetMutated(len); buf[64 + 4] = 7'u8
  expectMalformed(elfWritableExecutable, "wx"); inc cases

  # First PT_LOAD p_filesz (+32) > p_memsz (0xb8).
  resetMutated(len); put64(buf, 64 + 32, 0x1000'u64)
  expectMalformed(elfBadSegment, "filesz-gt-memsz"); inc cases

  # First PT_LOAD p_vaddr (+16) outside the user arena.
  resetMutated(len); put64(buf, 64 + 16, 0x0000004000000000'u64)
  expectMalformed(elfBadSegmentAddress, "vaddr-kernel"); inc cases

  # Non-congruent p_vaddr/p_offset mod page size.
  resetMutated(len); put64(buf, 64 + 16, UserAddressSpaceBase + 1'u64)
  expectMalformed(elfBadSegmentAlignment, "alignment"); inc cases

  # Second program header changed to PT_INTERP.
  resetMutated(len); put64(buf, 64 + 56, 3'u64)
  expectMalformed(elfUnsupportedSegment, "interp"); inc cases

  # Second PT_LOAD maps the first page again -> overlap.
  resetMutated(len); put64(buf, 64 + 56 + 16, UserAddressSpaceBase)
  expectMalformed(elfOverlappingSegments, "overlap"); inc cases

  # All program headers become PT_NULL -> no loadable segment.
  resetMutated(len)
  for i in 0 ..< 4:
    for b in 0 ..< 8:
      buf[64 + i * 56 + b] = 0'u8
  expectMalformed(elfNoLoadableSegment, "no-load"); inc cases

  # Entry moved into the non-executable rodata segment.
  resetMutated(len); put64(buf, 24, UserAddressSpaceBase + PageSize)
  expectMalformed(elfBadEntry, "bad-entry"); inc cases

  # Kernel #PF inside copyFromUser while loading from a partially mapped user
  # image must cleanup the partially built address space.
  let framesBefore = freeFrameCount()
  let kernelRoot = pagingRootPhys()
  var aspace: AddressSpace
  if createAddressSpace(aspace) != pgOk:
    fail("could not create partial-image aspace")
  let frame = allocFrame()
  if frame == 0'u64:
    fail("could not allocate partial-image frame")
  var virt = 0'u64
  if not physToVirt(frame, PageSize, virt):
    fail("partial-image frame not mapped")
  let dst = cast[ptr UncheckedArray[uint8]](virt)
  let src = cast[ptr UncheckedArray[uint8]](childPtr())
  for i in 0 ..< int(PageSize):
    dst[i] = src[i]
  let rwPerms = PagePerms(writable: true, executable: false, user: true,
    cache: cpWriteBack)
  if mapAddressSpacePage(aspace, UserAddressSpaceBase, frame, rwPerms) != pgOk:
    fail("could not map partial-image page")
  if switchAddressSpace(aspace.rootPhys) != pgOk:
    fail("could not switch to partial-image aspace")
  let afterMapFrames = freeFrameCount()
  let partial = loadElf64User(UserAddressSpaceBase, len, nil, 0)
  if partial.error != elfImageFault:
    fail("partial user ELF load did not report image fault")
  if freeFrameCount() != afterMapFrames:
    fail("partial user ELF load leaked frames")
  if currentAddressSpaceRoot() != aspace.rootPhys:
    fail("partial user ELF load switched CR3")
  if switchAddressSpace(kernelRoot) != pgOk:
    fail("could not restore kernel root")
  if destroyAddressSpace(aspace) != pgOk:
    fail("could not destroy partial-image aspace")
  if freeFrameCount() != framesBefore:
    fail("partial-image test leaked frames")
  inc cases

  discard serial.writeString("ELF: malformed cases=")
  writeU64(uint64(cases))
  discard serial.writeString("\n")

proc waitTaskDone(id: TaskId, label: string) =
  var spins = 0
  while taskState(id) != tsDone:
    taskYield()
    inc spins
    if spins > MaxWaitYields:
      fail(label)
  if currentAddressSpaceRoot() != pagingRootPhys():
    fail("kernel root not restored after ELF task")

proc reapTask(id: TaskId, label: string): uint64 =
  if not taskReap(id, result):
    fail(label)

proc aspaceReadU8(aspace: AddressSpace, va: uint64, outByte: var uint8): bool =
  var pa, flags: uint64
  if not lookupAddressSpacePage(aspace, alignDownPage(va), pa, flags):
    return false
  if (flags and FlagUser) == 0'u64:
    return false
  var virt = 0'u64
  if not physToVirt(pa, PageSize, virt):
    return false
  outByte = cast[ptr UncheckedArray[uint8]](virt)[int(va and PageMask)]
  true

proc aspaceReadU64(aspace: AddressSpace, va: uint64,
    outVal: var uint64): bool =
  outVal = 0'u64
  for i in 0 ..< 8:
    var b: uint8 = 0'u8
    if not aspaceReadU8(aspace, va + uint64(i), b):
      return false
    outVal = outVal or (uint64(b) shl (i * 8))
  true

proc aspaceStringEquals(aspace: AddressSpace, va: uint64,
    expected: static string): bool =
  for i in 0 ..< expected.len:
    var b: uint8 = 0'u8
    if not aspaceReadU8(aspace, va + uint64(i), b):
      return false
    if b != uint8(ord(expected[i])):
      return false
  var nul: uint8 = 0'u8
  aspaceReadU8(aspace, va + uint64(expected.len), nul) and nul == 0'u8

proc checkArgStack(aspace: AddressSpace, initialRsp: uint64) =
  if (initialRsp and 0xF'u64) != 0'u64:
    fail("initial stack pointer is not 16-byte aligned")
  if initialRsp < UserElfStackBottom or initialRsp >= UserElfStackTop:
    fail("initial stack pointer outside stack window")
  var argc, argv0, argv1, term: uint64
  if not aspaceReadU64(aspace, initialRsp, argc) or argc != 2'u64:
    fail("initial argc mismatch")
  if not aspaceReadU64(aspace, initialRsp + 8'u64, argv0) or
      not aspaceReadU64(aspace, initialRsp + 16'u64, argv1) or
      not aspaceReadU64(aspace, initialRsp + 24'u64, term) or
      term != 0'u64:
    fail("initial argv table mismatch")
  if not aspaceStringEquals(aspace, argv0, "child"):
    fail("initial argv[0] mismatch")
  if not aspaceStringEquals(aspace, argv1, "gamma"):
    fail("initial argv[1] mismatch")

proc testDirectLoads() =
  let framesBefore = freeFrameCount()
  var args: array[MaxElfArgc, ElfArg]
  setArg(args[0], "child")
  setArg(args[1], "gamma")
  var res = loadElf64Kernel(childPtr(), childLen(),
    cast[ptr UncheckedArray[ElfArg]](addr args[0]), 2)
  if res.error != elfOk:
    fail("valid child ELF failed to load")
  if res.aspace.rootPhys == 0'u64 or
      res.aspace.rootPhys == pagingRootPhys():
    fail("child load returned invalid root")
  if res.entry != UserAddressSpaceBase:
    fail("child entry mismatch")
  checkArgStack(res.aspace, res.initialRsp)

  let childId = spawnLoadedElf(res, 0'u32)
  if childId == 0'u32:
    fail("could not spawn loaded child")
  waitTaskDone(childId, "direct child did not finish")
  let childStatus = reapTask(childId, "could not reap direct child")
  if childStatus != 42'u64:
    fail("direct child exit status mismatch")
  if freeFrameCount() != framesBefore:
    fail("direct child leaked frames")
  if taskState(childId) != tsFree:
    fail("direct child slot not freed by reap")

  # Fault fixture exits with the tagged vector status.
  let beforeFault = userAuditSnapshot()
  let faultFrames = freeFrameCount()
  var fres = loadElf64Kernel(faultPtr(), faultLen(), nil, 0)
  if fres.error != elfOk:
    fail("fault fixture failed to load")
  let faultId = spawnLoadedElf(fres, 0'u32)
  if faultId == 0'u32:
    fail("could not spawn fault fixture")
  waitTaskDone(faultId, "fault fixture did not terminate")
  let faultStatus = reapTask(faultId, "could not reap fault fixture")
  if faultStatus != (FaultExitTag or 14'u64):
    fail("fault fixture status tag mismatch")
  if userAuditSnapshot().userFaults != beforeFault.userFaults + 1'u64:
    fail("fault fixture did not record a user fault")
  if freeFrameCount() != faultFrames:
    fail("fault fixture leaked frames")
  if taskState(faultId) != tsFree:
    fail("fault fixture slot not freed by reap")

proc testParentChild() =
  let framesBefore = freeFrameCount()
  let before = userAuditSnapshot()
  var args: array[MaxElfArgc, ElfArg]
  setArg(args[0], "parent")
  setArg(args[1], "alpha")
  setArg(args[2], "beta")
  var err: ElfError
  let id = spawnElfKernel(parentPtr(), parentLen(),
    cast[ptr UncheckedArray[ElfArg]](addr args[0]), 3, err, 0'u32)
  if err != elfOk or id == 0'u32:
    fail("could not spawn parent ELF")
  waitTaskDone(id, "parent ELF did not finish")
  let status = reapTask(id, "could not reap parent")
  if status != 7'u64:
    discard serial.writeString("ELF: parent status=")
    writeU64(status)
    discard serial.writeString("\n")
    fail("parent exit status mismatch")
  let after = userAuditSnapshot()
  if after.spawns != before.spawns + 1'u64:
    fail("parent spawn audit mismatch")
  if after.spawnFaults != before.spawnFaults + 1'u64:
    fail("parent spawn fault audit mismatch")
  if after.waitBlocks != before.waitBlocks + 1'u64:
    fail("parent wait block audit mismatch")
  if after.waits != before.waits + 1'u64:
    fail("parent wait audit mismatch")
  if after.waitErrors != before.waitErrors + 2'u64:
    fail("parent wait error audit mismatch")
  if after.reaps != before.reaps + 1'u64:
    fail("parent reap audit mismatch")
  if after.badUserCopies != before.badUserCopies + 2'u64:
    fail("parent bad user copy audit mismatch")
  if freeFrameCount() != framesBefore:
    fail("parent/child test leaked frames")
  if taskCount() != 1:
    fail("user task slots were not all reaped")
  if taskState(id) != tsFree:
    fail("parent slot not freed by reap")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after parent test")
  if tssRsp0() != 0'u64:
    fail("TSS rsp0 not cleared for boot task")
  discard serial.writeString(
    "ELF: summary spawns=1 spawnfaults=1 waits=1 waitblocks=1 reaps=1 errors=2 badcopies=2\n")

proc runPositive() =
  if not userModeInitialized():
    fail("user mode not initialized")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt before ELF tests")
  testMalformed()
  testDirectLoads()
  testParentChild()
  discard serial.writeString("KATANA: ELF OK\n")
  katanaHalt()

proc elfTestVariant*(): int =
  when KatanaElfTest >= 0:
    KatanaElfTest
  else:
    -1

proc runElfTest*(which: int) =
  case which
  of 1:
    runPositive()
  else:
    fail("bad ELF test variant")
