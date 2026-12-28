## Fault-safe user-copy self-test: valid cross-page copies, recoverable kernel
## page faults on user memory, rejected ranges, string copies, and the
## bounce-buffered SYS_WRITE error path.

import ./address
import ./memory
import ./paging
import ./uaccess
import ./exceptions
import ./usermode
import ./tasks
import ./serial

const
  KatanaUaccessTest {.intdefine.} = -1
  MaxWaitYields = 1_000_000

var copySrc: array[128, uint8]
var copyDst: array[128, uint8]
var stringDst: array[32, uint8]

proc katanaHalt() {.importc: "katana_halt", noreturn.}
proc katanaTestPfRaw() {.importc: "katana_test_pf", cdecl.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: UACCESS FAIL: ")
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

proc frameVirt(frame: uint64): uint64 =
  if not physToVirt(frame, PageSize, result):
    fail("frame not HHDM mapped")

proc mapTestPage(aspace: var AddressSpace, va: uint64,
    perms: PagePerms): uint64 =
  result = allocFrame()
  if result == 0'u64:
    fail("out of frames")
  if mapAddressSpacePage(aspace, va, result, perms) != pgOk:
    fail("test page mapping failed")

proc waitAndReap(id: TaskId, label: string): uint64 =
  var spins = 0
  while taskState(id) != tsDone:
    taskYield()
    inc spins
    if spins > MaxWaitYields:
      fail(label)
  if currentAddressSpaceRoot() != pagingRootPhys():
    fail("kernel root not restored after user task")
  if not taskReap(id, result):
    fail(label)

proc testCopies() =
  let kernelRoot = pagingRootPhys()
  let framesBefore = freeFrameCount()
  let roPerms = PagePerms(writable: false, executable: true, user: true,
    cache: cpWriteBack)
  let rwPerms = PagePerms(writable: true, executable: false, user: true,
    cache: cpWriteBack)
  var aspace: AddressSpace
  if createAddressSpace(aspace) != pgOk:
    fail("could not create test address space")
  let vaCode = UserAddressSpaceBase
  let vaData1 = vaCode + PageSize
  let vaData2 = vaData1 + PageSize
  let vaGap = vaData2 + PageSize
  let codeFrame = mapTestPage(aspace, vaCode, roPerms)
  let data1Frame = mapTestPage(aspace, vaData1, rwPerms)
  let data2Frame = mapTestPage(aspace, vaData2, rwPerms)
  let codeVirt = frameVirt(codeFrame)
  let data1Virt = frameVirt(data1Frame)
  let data2Virt = frameVirt(data2Frame)

  let roBytes = cast[ptr UncheckedArray[uint8]](codeVirt)
  let d1Bytes = cast[ptr UncheckedArray[uint8]](data1Virt)
  let d2Bytes = cast[ptr UncheckedArray[uint8]](data2Virt)
  for i in 0 ..< 128:
    roBytes[i] = uint8(0x40 + (i and 0x3F))
  for i in 0 ..< int(PageSize):
    d1Bytes[i] = uint8(i and 0xFF)
    d2Bytes[i] = uint8((i + 7) and 0xFF)

  if switchAddressSpace(aspace.rootPhys) != pgOk:
    fail("could not switch to test address space")

  let audit0 = uaccessAuditSnapshot()

  # Valid cross-page copyFromUser (last 16 bytes of data1 + first 48 of data2).
  let crossVa = vaData1 + PageSize - 16'u64
  if copyFromUser(addr copyDst[0], crossVa, 64'u64) != uaOk:
    fail("valid cross-page copyFromUser failed")
  for i in 0 ..< 16:
    if copyDst[i] != uint8((int(PageSize) - 16 + i) and 0xFF):
      fail("cross-page copyFromUser data1 mismatch")
  for i in 0 ..< 48:
    if copyDst[16 + i] != uint8((i + 7) and 0xFF):
      fail("cross-page copyFromUser data2 mismatch")

  # Valid cross-page copyToUser.
  for i in 0 ..< 64:
    copySrc[i] = uint8(0xA0 + i)
  if copyToUser(crossVa, addr copySrc[0], 64'u64) != uaOk:
    fail("valid cross-page copyToUser failed")
  for i in 0 ..< 16:
    if d1Bytes[int(PageSize) - 16 + i] != uint8(0xA0 + i):
      fail("cross-page copyToUser data1 mismatch")
  for i in 0 ..< 48:
    if d2Bytes[i] != uint8(0xA0 + 16 + i):
      fail("cross-page copyToUser data2 mismatch")

  # Unmapped read and write faults recover through the kernel fault hook.
  let beforeFault = uaccessAuditSnapshot()
  if copyFromUser(addr copyDst[0], vaGap, 32'u64) != uaFault:
    fail("unmapped copyFromUser did not fault")
  if copyToUser(vaGap, addr copySrc[0], 16'u64) != uaFault:
    fail("unmapped copyToUser did not fault")

  # A read-only user code page rejects copyToUser and leaves bytes unchanged.
  if copyToUser(vaCode, addr copySrc[0], 16'u64) != uaFault:
    fail("read-only copyToUser did not fault")
  for i in 0 ..< 16:
    if roBytes[i] != uint8(0x40 + (i and 0x3F)):
      fail("read-only page modified after failed copyToUser")

  # Crossing from mapped data2 into the unmapped gap must fault and recover.
  if copyFromUser(addr copyDst[0], vaData2 + PageSize - 8'u64, 16'u64) !=
      uaFault:
    fail("cross-page unmapped copyFromUser did not fault")

  let afterFault = uaccessAuditSnapshot()
  let recovered = afterFault.recoveredFaults - beforeFault.recoveredFaults
  if recovered != 4'u64:
    fail("recovered kernel #PF count mismatch")
  if afterFault.fromUserFaults - beforeFault.fromUserFaults != 2'u64:
    fail("from-user fault count mismatch")
  if afterFault.toUserFaults - beforeFault.toUserFaults != 2'u64:
    fail("to-user fault count mismatch")

  # Range checks reject bad/supervisor/wrapping pointers without faulting.
  let beforeReject = uaccessAuditSnapshot()
  if copyFromUser(addr copyDst[0], 0xffffffff80000000'u64, 8'u64) !=
      uaInvalidRange:
    fail("supervisor address was not rejected")
  if copyToUser(0xffffffff80000000'u64, addr copySrc[0], 8'u64) !=
      uaInvalidRange:
    fail("supervisor destination was not rejected")
  if copyFromUser(addr copyDst[0], 0x0000800000000000'u64, 8'u64) !=
      uaInvalidRange:
    fail("non-canonical address was not rejected")
  if copyFromUser(addr copyDst[0], UserAddressSpaceBase - 1'u64, 8'u64) !=
      uaInvalidRange:
    fail("address below user arena was not rejected")
  if copyFromUser(addr copyDst[0], UserAddressSpaceLimit - 4'u64, 8'u64) !=
      uaInvalidRange:
    fail("wrapping user range was not rejected")
  if copyFromUser(nil, vaData1, 1'u64) != uaInvalidRange:
    fail("nil kernel destination was not rejected")
  if copyFromUser(nil, 0'u64, 0'u64) != uaOk or
      copyToUser(0'u64, nil, 0'u64) != uaOk:
    fail("zero-length copies should succeed")
  let afterReject = uaccessAuditSnapshot()
  if afterReject.recoveredFaults != afterFault.recoveredFaults:
    fail("rejected range triggered a fault")
  if afterReject.rejectedRanges - beforeReject.rejectedRanges != 6'u64:
    fail("rejected range count mismatch")

  # String copy, too-long capacity, and fault path.
  let s = cast[ptr UncheckedArray[uint8]](data1Virt + 0x200)
  let hello = uint64(0x0000006F6C6C6568'u64) # "hello\0\0\0"
  var j = 0
  while j < 8:
    s[j] = uint8((hello shr (j * 8)) and 0xFF'u64)
    inc j
  var outLen = 0'u64
  if copyStringFromUser(addr stringDst[0], 16'u64, vaData1 + 0x200'u64,
      outLen) != uaOk:
    fail("string copy failed")
  if outLen != 5'u64 or stringDst[0] != uint8(ord('h')) or
      stringDst[4] != uint8(ord('o')) or stringDst[5] != 0'u8:
    fail("string copy content mismatch")
  if copyStringFromUser(addr stringDst[0], 4'u64, vaData1 + 0x200'u64,
      outLen) != uaInvalidRange:
    fail("string copy did not reject short capacity")
  if copyStringFromUser(addr stringDst[0], 16'u64, vaGap, outLen) != uaFault:
    fail("string copy did not fault on unmapped page")

  if switchAddressSpace(kernelRoot) != pgOk:
    fail("could not switch back to kernel root")
  if destroyAddressSpace(aspace) != pgOk:
    fail("could not destroy test address space")
  if freeFrameCount() != framesBefore:
    fail("uaccess copy test leaked frames")
  let auditEnd = uaccessAuditSnapshot()
  if auditEnd.fromUserCalls <= audit0.fromUserCalls or
      auditEnd.toUserCalls <= audit0.toUserCalls or
      auditEnd.stringCalls <= audit0.stringCalls:
    fail("uaccess call counters did not advance")

proc testSysWriteFault() =
  let framesBefore = freeFrameCount()
  let before = userAuditSnapshot()
  let id = userCreateTask(userImageBadWrite())
  if id == 0'u32:
    fail("could not spawn bad-write probe")
  let status = waitAndReap(id, "bad-write probe did not exit")
  if status != 0'u64:
    fail("bad-write probe exited with failure status")
  let after = userAuditSnapshot()
  if after.badWrites != before.badWrites + 1'u64:
    fail("bad syscall write was not counted")
  if after.writes != before.writes + 1'u64:
    fail("valid syscall write after fault was not observed")
  if after.badUserCopies != before.badUserCopies + 1'u64:
    fail("bad user copy was not counted")
  if after.userFaults != before.userFaults:
    fail("bad-write probe faulted unexpectedly")
  if after.exits != before.exits + 1'u64:
    fail("bad-write probe exit not observed")
  if freeFrameCount() != framesBefore:
    fail("bad-write probe leaked frames")

proc printSummary() =
  let u = uaccessAuditSnapshot()
  let us = userAuditSnapshot()
  discard serial.writeString("UACCESS: from=")
  writeU64(u.fromUserCalls)
  discard serial.writeString(" to=")
  writeU64(u.toUserCalls)
  discard serial.writeString(" faults=")
  writeU64(u.fromUserFaults + u.toUserFaults)
  discard serial.writeString(" recovered=")
  writeU64(u.recoveredFaults)
  discard serial.writeString(" rejected=")
  writeU64(u.rejectedRanges)
  discard serial.writeString(" badwrites=")
  writeU64(us.badWrites)
  discard serial.writeString("\n")

proc runPositive() =
  if not userModeInitialized():
    fail("user mode not initialized")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt before uaccess tests")
  testCopies()
  testSysWriteFault()
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after uaccess tests")
  if tssRsp0() != 0'u64:
    fail("TSS rsp0 not cleared for boot task")
  printSummary()
  discard serial.writeString("KATANA: UACCESS OK\n")
  katanaHalt()

proc runNegative() =
  # A kernel #PF outside an active uaccess copy must remain fail-closed.
  katanaTestPfRaw()
  fail("kernel #PF outside copy did not halt")

proc uaccessTestVariant*(): int =
  when KatanaUaccessTest >= 0:
    KatanaUaccessTest
  else:
    -1

proc runUaccessTest*(which: int) =
  case which
  of 1:
    runPositive()
  of 2:
    runNegative()
  else:
    fail("bad uaccess test variant")
