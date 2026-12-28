## Fork and copy-on-write self-test: frame reference accounting, COW page-table
## cloning/break model, shared open-file descriptions, and a ring-3 probe that
## exercises SYS_FORK, wait/reap, fork+exec, child faults, shared descriptors,
## nested forks, and task-slot exhaustion.

import ./address
import ./memory
import ./paging
import ./exceptions
import ./elf
import ./fs
import ./fs2
import ./usermode
import ./tasks
import ./scheduler
import ./serial

const
  KatanaForkTest {.intdefine.} = -1
  MaxWaitYields = 2_000_000

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: FORK FAIL: ")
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

proc litBuf(dst: var array[128, uint8], s: static string): uint64 =
  for i in 0 ..< s.len:
    dst[i] = uint8(ord(s[i]))
  uint64(s.len)

proc mkdirStatic(owner: TaskId, s: static string): FsError =
  var buf: array[128, uint8]
  let n = litBuf(buf, s)
  fsMkdirForTask(owner, addr buf[0], n)

proc unlinkStatic(owner: TaskId, s: static string): FsError =
  var buf: array[128, uint8]
  let n = litBuf(buf, s)
  fsUnlinkForTask(owner, addr buf[0], n)

proc openStatic(owner: TaskId, s: static string, flags: uint64,
    outFd: var int): FsError =
  var buf: array[128, uint8]
  let n = litBuf(buf, s)
  fsOpenForTask(owner, addr buf[0], n, outFd, flags)

proc resolveStatic(owner: TaskId, s: static string, outNode: var int): FsError =
  var buf: array[128, uint8]
  let n = litBuf(buf, s)
  fsResolveForTask(owner, addr buf[0], n, outNode)

proc seekStatic(owner: TaskId, fd: int, offset: int64, whence: uint64,
    outOff: var uint64): FsError =
  fsSeekForTask(owner, fd, offset, whence, outOff)

proc testRefcounts() =
  let framesBefore = freeFrameCount()
  let frame = allocFrame()
  if frame == 0'u64:
    fail("allocFrame failed for refcount test")
  if frameRefCount(frame) != 1'u16:
    fail("new frame refcount is not 1")
  if not retainFrame(frame) or frameRefCount(frame) != 2'u16:
    fail("retainFrame did not increment")
  if freeFrame(frame):
    fail("freeFrame accepted a shared frame")
  if frameRefCount(frame) != 2'u16:
    fail("rejected shared free changed refcount")
  if not releaseFrame(frame) or frameRefCount(frame) != 1'u16:
    fail("releaseFrame did not decrement to 1")
  if not releaseFrame(frame) or frameRefCount(frame) != 0'u16:
    fail("releaseFrame did not free last reference")
  if releaseFrame(frame) or freeFrame(frame):
    fail("double release/free accepted")
  if retainFrame(frame):
    fail("retain accepted a freed frame")
  if retainFrame(0x1'u64) or releaseFrame(0x1'u64):
    fail("unaligned frame accepted")
  if retainFrame(kernelPhysBase()) or releaseFrame(kernelPhysBase()):
    fail("reserved kernel frame accepted")
  if frameRefCount(0'u64) != 0'u16:
    fail("invalid frame returned nonzero refcount")

  # Saturation rejection: 1 initial + 65534 retains reaches high(uint16).
  let sat = allocFrame()
  if sat == 0'u64:
    fail("allocFrame failed for saturation test")
  for i in 0 ..< 65534:
    if not retainFrame(sat):
      fail("retain overflowed before high(uint16)")
  if frameRefCount(sat) != high(uint16):
    fail("saturation refcount mismatch")
  if retainFrame(sat):
    fail("refcount overflow was accepted")
  for i in 0 ..< 65535:
    if not releaseFrame(sat):
      fail("release failed while draining saturation")
  if frameRefCount(sat) != 0'u16:
    fail("saturated frame not freed at zero")

  var lease: DmaLease
  if not dmaLeaseAlloc(lease):
    fail("DMA lease allocation failed")
  if frameRefCount(lease.phys) != 1'u16:
    fail("leased frame refcount mismatch")
  if releaseFrame(lease.phys) or freeFrame(lease.phys):
    fail("release/free accepted DMA-leased frame")
  if frameRefCount(lease.phys) != 1'u16:
    fail("rejected leased release changed refcount")
  if not dmaLeaseRelease(lease):
    fail("DMA lease release failed")
  if not freeFrame(lease.phys):
    fail("free failed after DMA lease release")

  if freeFrameCount() != framesBefore:
    fail("refcount test leaked frames")

proc testPagingClone() =
  let framesBefore = freeFrameCount()
  let roPerms = PagePerms(writable: false, executable: true, user: true,
    cache: cpWriteBack)
  let rwPerms = PagePerms(writable: true, executable: false, user: true,
    cache: cpWriteBack)
  let vaCode = UserAddressSpaceBase
  let vaData = UserAddressSpaceBase + PageSize
  let vaStack = UserAddressSpaceBase + 2'u64 * PageSize

  var parent: AddressSpace
  if createAddressSpace(parent) != pgOk:
    fail("parent address space creation failed")
  let codeFrame = allocFrame()
  let dataFrame = allocFrame()
  let stackFrame = allocFrame()
  if codeFrame == 0'u64 or dataFrame == 0'u64 or stackFrame == 0'u64:
    fail("frame allocation for clone test failed")
  if mapAddressSpacePage(parent, vaCode, codeFrame, roPerms) != pgOk or
      mapAddressSpacePage(parent, vaData, dataFrame, rwPerms) != pgOk or
      mapAddressSpacePage(parent, vaStack, stackFrame, rwPerms) != pgOk:
    fail("parent page mapping failed")

  let pattern = 0x1122334455667788'u64
  var dataVirt = 0'u64
  if not physToVirt(dataFrame, PageSize, dataVirt):
    fail("data frame not HHDM mapped")
  cast[ptr UncheckedArray[uint64]](dataVirt)[0] = pattern
  cast[ptr UncheckedArray[uint64]](dataVirt)[1] = not pattern

  var child: AddressSpace
  if cloneAddressSpace(parent, child) != pgOk:
    fail("cloneAddressSpace failed")
  if child.rootPhys == 0'u64 or child.rootPhys == parent.rootPhys or
      child.rootPhys == pagingRootPhys():
    fail("cloned address space root invalid")

  if frameRefCount(codeFrame) != 2'u16 or
      frameRefCount(dataFrame) != 2'u16 or
      frameRefCount(stackFrame) != 2'u16:
    fail("clone did not retain leaf frames")

  var pPa, pFlags, cPa, cFlags: uint64
  if not lookupAddressSpacePage(parent, vaData, pPa, pFlags) or
      not lookupAddressSpacePage(child, vaData, cPa, cFlags):
    fail("data lookup after clone failed")
  if pPa != dataFrame or cPa != dataFrame:
    fail("data physical frame not shared after clone")
  if (pFlags and FlagCow) == 0'u64 or (cFlags and FlagCow) == 0'u64:
    fail("data COW bit missing after clone")
  if (pFlags and FlagWritable) != 0'u64 or
      (cFlags and FlagWritable) != 0'u64:
    fail("data page remained writable after clone")
  if (pFlags and FlagNx) == 0'u64 or (cFlags and FlagNx) == 0'u64:
    fail("data NX permission not preserved")

  if not lookupAddressSpacePage(parent, vaCode, pPa, pFlags) or
      not lookupAddressSpacePage(child, vaCode, cPa, cFlags):
    fail("code lookup after clone failed")
  if pPa != codeFrame or cPa != codeFrame:
    fail("code physical frame not shared")
  if (pFlags and FlagCow) != 0'u64 or (cFlags and FlagCow) != 0'u64:
    fail("read-only code page marked COW")
  if (pFlags and FlagNx) != 0'u64 or (cFlags and FlagNx) != 0'u64:
    fail("code executable permission not preserved")
  if (pFlags and FlagWritable) != 0'u64 or
      (cFlags and FlagWritable) != 0'u64:
    fail("code page writable after clone")

  if breakCowPage(child.rootPhys, vaData) != crOk:
    fail("COW break on child data page failed")
  if not lookupAddressSpacePage(child, vaData, cPa, cFlags):
    fail("child data lookup after break failed")
  if cPa == dataFrame or cPa == 0'u64:
    fail("COW break reused shared frame")
  if (cFlags and FlagWritable) == 0'u64 or
      (cFlags and FlagCow) != 0'u64:
    fail("COW break did not install writable private PTE")
  if (cFlags and FlagNx) == 0'u64 or (cFlags and FlagUser) == 0'u64:
    fail("COW break lost NX/user permissions")
  if frameRefCount(cPa) != 1'u16 or frameRefCount(dataFrame) != 1'u16:
    fail("COW break refcounts wrong")
  var newVirt = 0'u64
  if not physToVirt(cPa, PageSize, newVirt):
    fail("broken frame not HHDM mapped")
  if cast[ptr UncheckedArray[uint64]](newVirt)[0] != pattern or
      cast[ptr UncheckedArray[uint64]](newVirt)[1] != not pattern:
    fail("COW break did not copy contents")
  if breakCowPage(child.rootPhys, vaData) != crNotCow:
    fail("second break on private page not crNotCow")
  if breakCowPage(child.rootPhys, vaCode) != crNotCow or
      breakCowPage(parent.rootPhys, vaCode) != crNotCow:
    fail("read-only code page treated as COW")
  if not lookupAddressSpacePage(parent, vaData, pPa, pFlags) or
      pPa != dataFrame or (pFlags and FlagCow) == 0'u64 or
      (pFlags and FlagWritable) != 0'u64:
    fail("parent page altered by child COW break")

  discard serial.writeString("FORK: model va=")
  writeHex64(vaData)
  discard serial.writeString(" parentRoot=")
  writeHex64(parent.rootPhys)
  discard serial.writeString(" childRoot=")
  writeHex64(child.rootPhys)
  discard serial.writeString(" sharedPa=")
  writeHex64(dataFrame)
  discard serial.writeString(" parentFlags=")
  writeHex64(pFlags)
  discard serial.writeString(" childPa=")
  writeHex64(cPa)
  discard serial.writeString(" childFlags=")
  writeHex64(cFlags)
  discard serial.writeString(" refs=")
  writeU64(uint64(frameRefCount(dataFrame)))
  discard serial.writeString(",")
  writeU64(uint64(frameRefCount(cPa)))
  discard serial.writeString("\n")

  if destroyAddressSpace(child) != pgOk:
    fail("destroy first cloned child failed")
  if frameRefCount(dataFrame) != 1'u16 or
      frameRefCount(codeFrame) != 1'u16 or
      frameRefCount(stackFrame) != 1'u16:
    fail("child destroy did not release references")

  var child2: AddressSpace
  if cloneAddressSpace(parent, child2) != pgOk:
    fail("second clone failed")
  if frameRefCount(dataFrame) != 2'u16:
    fail("second clone did not retain data frame")
  var c2Pa, c2Flags: uint64
  if breakCowPage(child2.rootPhys, vaData) != crOk or
      not lookupAddressSpacePage(child2, vaData, c2Pa, c2Flags):
    fail("second child COW break failed")
  if c2Pa == dataFrame or frameRefCount(dataFrame) != 1'u16:
    fail("second child COW break refcount wrong")
  if destroyAddressSpace(parent) != pgOk:
    fail("destroy parent failed")
  if frameRefCount(dataFrame) != 0'u16 or
      frameRefCount(stackFrame) != 1'u16 or
      frameRefCount(codeFrame) != 1'u16:
    fail("parent destroy released refs incorrectly")
  if destroyAddressSpace(child2) != pgOk:
    fail("destroy second child failed")

  var badSource = AddressSpace(rootPhys: pagingRootPhys())
  var badOut = AddressSpace(rootPhys: 0'u64)
  if cloneAddressSpace(badSource, badOut) != pgInvalidAddressSpace or
      badOut.rootPhys != 0'u64:
    fail("clone accepted kernel address space")
  if freeFrameCount() != framesBefore:
    fail("paging clone test leaked frames")

proc testFsDescriptions() =
  let owner0 = TaskId(0)
  let owner1 = TaskId(1)
  fsCloseAllForTask(owner0)
  fsCloseAllForTask(owner1)
  fsResetCwdForTask(owner0)
  fsResetCwdForTask(owner1)
  if fsOpenHandleCount() != 0 or fsOpenDescriptionCount() != 0:
    fail("descriptor model not clean at start")

  var fd0 = 0
  if openStatic(owner0, "/work/fsmodel",
      FsOpenReadWriteAccess or FsOpenCreate or FsOpenTruncate, fd0) != fsOk:
    fail("fsmodel open failed")
  if fd0 != 0:
    fail("fsmodel fd not lowest free")
  var writeBuf: array[8, uint8]
  for i in 0 ..< 8:
    writeBuf[i] = uint8(ord("ABCDEFGH"[i]))
  var wrote = 0'u64
  if fsWriteForTask(owner0, fd0, addr writeBuf[0],
      8'u64, wrote) != fsOk or wrote != 8'u64:
    fail("fsmodel write failed")
  var off = 0'u64
  if seekStatic(owner0, fd0, 0, 0, off) != fsOk or off != 0'u64:
    fail("fsmodel seek failed")
  var buf: array[16, uint8]
  var got = 0'u64
  if fsReadForTask(owner0, fd0, addr buf[0], 2'u64, got) != fsOk or
      got != 2'u64 or buf[0] != uint8(ord('A')) or buf[1] != uint8(ord('B')):
    fail("fsmodel prefix read failed")

  if not fsForkForTask(owner1, owner0):
    fail("fsForkForTask failed")
  if fsOpenHandleCount() != 2 or fsOpenDescriptionCount() != 1:
    fail("fork descriptor accounting wrong")
  if fsReadForTask(owner1, fd0, addr buf[0], 2'u64, got) != fsOk or
      got != 2'u64 or buf[0] != uint8(ord('C')) or buf[1] != uint8(ord('D')):
    fail("forked descriptor read failed")
  if fsReadForTask(owner0, fd0, addr buf[0], 2'u64, got) != fsOk or
      got != 2'u64 or buf[0] != uint8(ord('E')) or buf[1] != uint8(ord('F')):
    fail("shared offset not observed by parent")
  if seekStatic(owner1, fd0, 0, 1, off) != fsOk or off != 6'u64:
    fail("shared seek offset mismatch")

  if unlinkStatic(owner0, "/work/fsmodel") != fsOk:
    fail("fsmodel unlink while open failed")
  if fsCloseForTask(owner1, fd0) != fsOk:
    fail("forked close failed")
  if fsOpenHandleCount() != 1 or fsOpenDescriptionCount() != 1:
    fail("child close released parent description")
  if seekStatic(owner0, fd0, 0, 0, off) != fsOk:
    fail("parent seek after child close failed")
  if fsReadForTask(owner0, fd0, addr buf[0], 8'u64, got) != fsOk or
      got != 8'u64:
    fail("unlinked tombstone read failed")
  for i in 0 ..< 8:
    if buf[i] != uint8(ord("ABCDEFGH"[i])):
      fail("unlinked tombstone content mismatch")

  # Re-fork into owner1 then fail a second fork because its slot is occupied.
  if not fsForkForTask(owner1, owner0):
    fail("second fsForkForTask failed")
  let handlesBefore = fsOpenHandleCount()
  let descsBefore = fsOpenDescriptionCount()
  if fsForkForTask(owner1, owner0):
    fail("fsForkForTask succeeded into occupied child")
  if fsOpenHandleCount() != handlesBefore or
      fsOpenDescriptionCount() != descsBefore:
    fail("failed fsForkForTask changed accounting")
  if fsCloseForTask(owner1, fd0) != fsOk or
      fsCloseForTask(owner0, fd0) != fsOk:
    fail("fsmodel final close failed")
  if fsOpenHandleCount() != 0 or fsOpenDescriptionCount() != 0:
    fail("fsmodel leaked descriptors")

  var node = -1
  if resolveStatic(owner0, "/work/fsmodel", node) != fsNotFound:
    fail("unlinked file still resolves after last close")
  if fsForkForTask(owner1, owner1):
    fail("fsForkForTask accepted self parent")
  fsCloseAllForTask(owner0)
  fsCloseAllForTask(owner1)
  fsResetCwdForTask(owner0)
  fsResetCwdForTask(owner1)

proc setArg(args: var array[MaxElfArgc, ElfArg], idx: int,
    s: static string) =
  if idx < 0 or idx >= MaxElfArgc or s.len > MaxElfArgLen:
    fail("bad fork test argument")
  args[idx].length = uint64(s.len)
  for i in 0 ..< s.len:
    args[idx].bytes[i] = uint8(ord(s[i]))

proc waitAndReap(id: TaskId, label: string): uint64 =
  var spins = 0
  while taskState(id) != tsDone:
    taskYield()
    inc spins
    if spins > MaxWaitYields:
      fail(label)
  if not taskReap(id, result):
    fail("could not reap fork probe")

proc runProbe(owner: TaskId) =
  var args: array[MaxElfArgc, ElfArg]
  setArg(args, 0, "forkprobe")
  setArg(args, 1, "core")
  var buf: array[128, uint8]
  let n = litBuf(buf, "/bin/forkprobe")
  var err = 0'u64
  let id = spawnPathForTask(owner, addr buf[0], n,
    cast[ptr UncheckedArray[ElfArg]](addr args[0]), 2, err)
  if id == 0'u32:
    discard serial.writeString("FORK: spawn err=")
    writeU64(err)
    discard serial.writeString("\n")
    fail("could not spawn /bin/forkprobe")
  let status = waitAndReap(id, "forkprobe did not finish")
  if status != 0'u64:
    discard serial.writeString("FORK: probe status=")
    writeU64(status)
    discard serial.writeString("\n")
    fail("forkprobe exited nonzero")

proc printSummary(forks, forkFaults, cowBreaks, cowFaults: uint64) =
  discard serial.writeString("FORK: summary forks=")
  writeU64(forks)
  discard serial.writeString(" forkFaults=")
  writeU64(forkFaults)
  discard serial.writeString(" cowBreaks=")
  writeU64(cowBreaks)
  discard serial.writeString(" cowFaults=")
  writeU64(cowFaults)
  discard serial.writeString("\n")

proc runPositive() =
  let owner = TaskId(0)
  fsCloseAllForTask(owner)
  fsCloseAllForTask(TaskId(1))
  fsResetCwdForTask(owner)
  fsResetCwdForTask(TaskId(1))

  if taskAllStackCanariesIntact() == false:
    fail("stack canary corrupt before fork test")
  let framesBefore = freeFrameCount()
  if freeFrameCount() == 0'u64:
    fail("no free frames before fork test")

  testRefcounts()
  testPagingClone()

  let mk1 = mkdirStatic(owner, "/work")
  if mk1 != fsOk and mk1 != fsExists:
    fail("mkdir /work failed")
  let mk2 = mkdirStatic(owner, "/work/sub")
  if mk2 != fsOk and mk2 != fsExists:
    fail("mkdir /work/sub failed")
  testFsDescriptions()

  if freeFrameCount() != framesBefore:
    fail("model tests leaked frames")
  if fsOpenHandleCount() != 0 or fsOpenDescriptionCount() != 0:
    fail("model tests leaked descriptors")
  discard serial.writeString("FORK: model ok\n")

  let userBefore = userAuditSnapshot()
  runProbe(owner)
  let userAfter = userAuditSnapshot()
  let forks = userAfter.forks - userBefore.forks
  let forkFaults = userAfter.forkFaults - userBefore.forkFaults
  let cowBreaks = userAfter.cowBreaks - userBefore.cowBreaks
  let cowFaults = userAfter.cowFaults - userBefore.cowFaults
  if forks != 11'u64:
    fail("SYS_FORK success audit mismatch")
  if forkFaults != 1'u64:
    fail("SYS_FORK failure audit mismatch")
  if cowBreaks == 0'u64:
    fail("no COW breaks recorded")
  if cowFaults != 0'u64:
    fail("unexpected COW failures")

  if taskCount() != 1:
    fail("fork test left tasks behind")
  if fsOpenHandleCount() != 0 or fsOpenDescriptionCount() != 0:
    fail("fork test leaked descriptors")
  if freeFrameCount() != framesBefore:
    fail("fork test leaked frames")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after fork test")
  if tssRsp0() != 0'u64:
    fail("TSS rsp0 not cleared after fork test")
  printSummary(forks, forkFaults, cowBreaks, cowFaults)
  discard serial.writeString("KATANA: FORK OK\n")
  katanaHalt()

proc forkTestVariant*(): int =
  when KatanaForkTest >= 0:
    KatanaForkTest
  else:
    -1

proc runForkTest*(which: int) =
  if which != 1:
    fail("bad FORK test variant")
  let mountErr = fsMountWritable()
  if mountErr != fsOk:
    fail("writable mount failed")
  if not fs2Mounted():
    fail("fs2Mounted false after mount")
  runPositive()
