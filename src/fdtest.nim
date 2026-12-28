## Terminal descriptor, dup/dup2/close, and descriptor-table self-test.
## Exercises the kernel model directly and then runs /bin/fdprobe through the
## normal user spawn/wait/reap path.

import ./memory
import ./exceptions
import ./fs
import ./fs2
import ./tty
import ./usermode
import ./tasks
import ./serial

const
  KatanaFdTest {.intdefine.} = -1
  MaxWaitYields = 2_000_000

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: FD FAIL: ")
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

proc writeStatic(owner: TaskId, fd: int, s: static string) =
  var buf: array[128, uint8]
  for i in 0 ..< s.len:
    buf[i] = uint8(ord(s[i]))
  var wrote = 0'u64
  if fsWriteForTask(owner, fd, addr buf[0], uint64(s.len), wrote) != fsOk or
      wrote != uint64(s.len):
    fail("fd model write failed")

proc expectRead(owner: TaskId, fd: int, s: static string) =
  var buf: array[128, uint8]
  var got = 0'u64
  if fsReadForTask(owner, fd, addr buf[0], uint64(s.len), got) != fsOk or
      got != uint64(s.len):
    fail("fd model read length mismatch")
  for i in 0 ..< s.len:
    if buf[i] != uint8(ord(s[i])):
      fail("fd model read content mismatch")

proc expectKind(owner: TaskId, fd: int, kind: FsFdKind, access: uint8) =
  var gotKind: FsFdKind
  var gotAccess: uint8
  if not fsFdInfoForTask(owner, fd, gotKind, gotAccess):
    fail("fd model lost descriptor")
  if gotKind != kind or gotAccess != access:
    fail("fd model descriptor kind/access mismatch")

proc testDefaultsAndLowestFree() =
  let owner = TaskId(0)
  fsCloseAllForTask(owner)
  if fsOpenHandleCount() != 0 or fsOpenDescriptionCount() != 0:
    fail("descriptor model not clean at start")
  if not fsInitDefaultFdsForTask(owner):
    fail("default fd init failed")
  if fsOpenHandleCount() != 3 or fsOpenDescriptionCount() != 3:
    fail("default fd accounting wrong")
  expectKind(owner, 0, fdkTerminal, tty.TtyAccessRead)
  expectKind(owner, 1, fdkTerminal, tty.TtyAccessWrite)
  expectKind(owner, 2, fdkTerminal, tty.TtyAccessWrite)

  var kind: FsFdKind
  var access: uint8
  if fsFdInfoForTask(owner, 3, kind, access) or
      fsFdInfoForTask(owner, -1, kind, access) or
      fsFdInfoForTask(owner, MaxFdsPerTask, kind, access):
    fail("invalid descriptor reported valid")
  if fsInitDefaultFdsForTask(owner):
    fail("default fd init accepted occupied table")
  if fsOpenHandleCount() != 3 or fsOpenDescriptionCount() != 3:
    fail("failed default init changed table")

  var newFd = 0
  if fsDupForTask(owner, 1, newFd) != fsOk or newFd != 3:
    fail("dup terminal did not return lowest free fd")
  if fsOpenHandleCount() != 4 or fsOpenDescriptionCount() != 3:
    fail("dup terminal refcount wrong")
  expectKind(owner, 3, fdkTerminal, tty.TtyAccessWrite)
  if fsCloseForTask(owner, 3) != fsOk:
    fail("dup terminal close failed")
  if fsOpenHandleCount() != 3 or fsOpenDescriptionCount() != 3:
    fail("dup terminal close refcount wrong")

  if fsCloseForTask(owner, 1) != fsOk:
    fail("close stdout failed")
  if fsCloseForTask(owner, 1) != fsBadHandle:
    fail("double close not EBADF")
  var fd = 0
  if openStatic(owner, "/data/hello.txt", 0'u64, fd) != fsOk or fd != 1:
    fail("open did not reuse closed low fd")
  expectKind(owner, 1, fdkFile, 0'u8)
  if fsCloseForTask(owner, 1) != fsOk:
    fail("low file close failed")
  if fsDup2ForTask(owner, 2, 1) != fsOk:
    fail("dup2 restore terminal failed")
  expectKind(owner, 1, fdkTerminal, tty.TtyAccessWrite)
  if fsOpenHandleCount() != 3 or fsOpenDescriptionCount() != 2:
    fail("restored terminal accounting wrong")

  var got = 0'u64
  var buf: array[8, uint8]
  if fsSeekForTask(owner, 1, 0, 0, got) != fsBadArgument:
    fail("seek on terminal not EINVAL")
  var dents: array[MaxDirBatch * DirEntrySize, uint8]
  if fsGetDentsForTask(owner, 1, addr dents[0], 1'u64, got) != fsBadArgument:
    fail("getdents on terminal not EINVAL")
  if fsReadForTask(owner, 1, addr buf[0], 1'u64, got) != fsBadHandle:
    fail("read on write-only terminal not EBADF")
  if fsWriteForTask(owner, 0, addr buf[0], 1'u64, got) != fsBadHandle:
    fail("write on read-only terminal not EBADF")

  # Fill all remaining slots with dup aliases; the next dup must fail EMFILE.
  for i in 0 ..< 5:
    if fsDupForTask(owner, 1, newFd) != fsOk:
      fail("dup fill failed")
  if fsOpenHandleCount() != MaxFdsPerTask:
    fail("dup fill handle count wrong")
  let descsBefore = fsOpenDescriptionCount()
  if fsDupForTask(owner, 1, newFd) != fsTooManyFiles:
    fail("dup on full table not EMFILE")
  if fsOpenHandleCount() != MaxFdsPerTask or
      fsOpenDescriptionCount() != descsBefore:
    fail("failed dup changed table")
  fsCloseAllForTask(owner)
  if fsOpenHandleCount() != 0 or fsOpenDescriptionCount() != 0:
    fail("default/lowest-free test leaked descriptors")

proc testFileSharingAndUnlink() =
  let owner = TaskId(0)
  fsCloseAllForTask(owner)
  if not fsInitDefaultFdsForTask(owner):
    fail("default fd init failed for file sharing")
  let mk = mkdirStatic(owner, "/work")
  if mk != fsOk and mk != fsExists:
    fail("mkdir /work failed")
  var fd = 0
  if openStatic(owner, "/work/fdmodel",
      FsOpenReadWriteAccess or FsOpenCreate or FsOpenTruncate, fd) != fsOk or
      fd != 3:
    fail("model file open failed")
  writeStatic(owner, fd, "ABCDEFGH")
  var off = 0'u64
  if fsSeekForTask(owner, fd, 0, 0, off) != fsOk or off != 0'u64:
    fail("model seek failed")
  var dupFd = 0
  if fsDupForTask(owner, fd, dupFd) != fsOk or dupFd != 4:
    fail("model file dup failed")
  if fsOpenHandleCount() != 5 or fsOpenDescriptionCount() != 4:
    fail("model file dup accounting wrong")
  expectRead(owner, fd, "ABC")
  expectRead(owner, dupFd, "DEF")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("model original close failed")
  if fsOpenHandleCount() != 4 or fsOpenDescriptionCount() != 4:
    fail("model shared reference closed too early")
  expectRead(owner, dupFd, "GH")
  var got = 0'u64
  var buf: array[4, uint8]
  if fsReadForTask(owner, dupFd, addr buf[0], 1'u64, got) != fsOk or
      got != 0'u64:
    fail("model file EOF mismatch")

  # dup2 replaces an occupied slot, sharing the file offset.
  if fsDup2ForTask(owner, dupFd, 1) != fsOk:
    fail("model dup2 file to stdout failed")
  expectKind(owner, 1, fdkFile, uint8(FsOpenReadWriteAccess))
  if fsOpenHandleCount() != 4 or fsOpenDescriptionCount() != 3:
    fail("model dup2 replacement accounting wrong")
  if fsSeekForTask(owner, 1, 0, 0, off) != fsOk or off != 0'u64:
    fail("model dup2 share seek failed")
  expectRead(owner, dupFd, "A")
  expectRead(owner, 1, "B")
  if fsDup2ForTask(owner, 2, 1) != fsOk:
    fail("model dup2 restore stdout failed")
  expectKind(owner, 1, fdkTerminal, tty.TtyAccessWrite)
  if fsCloseForTask(owner, dupFd) != fsOk:
    fail("model dup close failed")
  if fsOpenHandleCount() != 3 or fsOpenDescriptionCount() != 2:
    fail("model final file close accounting wrong")

  # Error paths must leave handles, descriptions, and slots unchanged.
  let handlesBefore = fsOpenHandleCount()
  let descsBefore = fsOpenDescriptionCount()
  var newFd = 0
  if fsDupForTask(owner, 99, newFd) != fsBadHandle:
    fail("invalid dup not EBADF")
  if fsDup2ForTask(owner, 99, 1) != fsBadHandle:
    fail("dup2 invalid oldfd not EBADF")
  if fsDup2ForTask(owner, 1, 99) != fsBadHandle:
    fail("dup2 invalid newfd not EBADF")
  if fsDup2ForTask(owner, 1, 1) != fsOk:
    fail("dup2 self no-op failed")
  if fsOpenHandleCount() != handlesBefore or
      fsOpenDescriptionCount() != descsBefore:
    fail("failed dup/dup2 changed table")

  # Unlinked tombstone survives through a duplicated descriptor reference.
  var unlinkFd = 0
  if openStatic(owner, "/work/fdunlinkmodel",
      FsOpenReadWriteAccess or FsOpenCreate or FsOpenTruncate, unlinkFd) !=
      fsOk:
    fail("unlink model open failed")
  writeStatic(owner, unlinkFd, "XYZ")
  if fsSeekForTask(owner, unlinkFd, 0, 0, off) != fsOk:
    fail("unlink model seek failed")
  if unlinkStatic(owner, "/work/fdunlinkmodel") != fsOk:
    fail("unlink model unlink failed")
  var unlinkDup = 0
  if fsDupForTask(owner, unlinkFd, unlinkDup) != fsOk:
    fail("unlink model dup failed")
  if fsCloseForTask(owner, unlinkFd) != fsOk:
    fail("unlink model original close failed")
  expectRead(owner, unlinkDup, "XYZ")
  if fsCloseForTask(owner, unlinkDup) != fsOk:
    fail("unlink model dup close failed")
  var node = -1
  var pathBuf: array[128, uint8]
  let plen = litBuf(pathBuf, "/work/fdunlinkmodel")
  if fsResolveForTask(owner, addr pathBuf[0], plen, node) != fsNotFound:
    fail("unlinked model file still resolves after last close")
  fsCloseAllForTask(owner)
  if fsOpenHandleCount() != 0 or fsOpenDescriptionCount() != 0:
    fail("file sharing test leaked descriptors")

proc testForkDescriptorTable() =
  let parent = TaskId(0)
  let child = TaskId(1)
  fsCloseAllForTask(parent)
  fsCloseAllForTask(child)
  if not fsInitDefaultFdsForTask(parent):
    fail("parent default fd init failed")
  let mk = mkdirStatic(parent, "/work")
  if mk != fsOk and mk != fsExists:
    fail("mkdir /work failed for fork")
  var fd = 0
  if openStatic(parent, "/work/fdforkmodel",
      FsOpenReadWriteAccess or FsOpenCreate or FsOpenTruncate, fd) != fsOk or
      fd != 3:
    fail("fork model file open failed")
  writeStatic(parent, fd, "FORKDATA")
  var off = 0'u64
  if fsSeekForTask(parent, fd, 0, 0, off) != fsOk:
    fail("fork model seek failed")
  if not fsForkForTask(child, parent):
    fail("fork descriptor table copy failed")
  if fsOpenHandleCount() != 8 or fsOpenDescriptionCount() != 4:
    fail("fork descriptor accounting wrong")
  expectKind(child, 0, fdkTerminal, tty.TtyAccessRead)
  expectKind(child, 1, fdkTerminal, tty.TtyAccessWrite)
  expectKind(child, 3, fdkFile, uint8(FsOpenReadWriteAccess))
  if fsCloseForTask(child, 1) != fsOk:
    fail("child terminal close failed")
  expectKind(parent, 1, fdkTerminal, tty.TtyAccessWrite)
  if fsOpenHandleCount() != 7:
    fail("child close affected parent handles")
  expectRead(child, fd, "FORK")
  expectRead(parent, fd, "DATA")
  if fsCloseForTask(child, fd) != fsOk or
      fsCloseForTask(parent, fd) != fsOk:
    fail("fork model file close failed")
  fsCloseAllForTask(parent)
  fsCloseAllForTask(child)
  if fsOpenHandleCount() != 0 or fsOpenDescriptionCount() != 0:
    fail("fork descriptor test leaked descriptors")

proc testConcurrentDefaultInit() =
  let owner = TaskId(2)
  fsCloseAllForTask(owner)
  if not fsInitDefaultFdsForTask(owner):
    fail("task default fd init failed")
  let handles = fsOpenHandleCount()
  let descs = fsOpenDescriptionCount()
  if handles != 3 or descs != 3:
    fail("task default fd accounting wrong")
  if fsInitDefaultFdsForTask(owner):
    fail("task default fd init accepted occupied table")
  if fsOpenHandleCount() != handles or fsOpenDescriptionCount() != descs:
    fail("failed task default init changed table")
  fsCloseAllForTask(owner)
  if fsOpenHandleCount() != 0 or fsOpenDescriptionCount() != 0:
    fail("default init task cleanup leaked descriptors")

proc waitAndReap(id: TaskId): uint64 =
  var spins = 0
  while taskState(id) != tsDone:
    taskYield()
    inc spins
    if spins > MaxWaitYields:
      fail("fdprobe did not finish")
  if not taskReap(id, result):
    fail("could not reap fdprobe")

proc runProbe() =
  let framesBefore = freeFrameCount()
  let before = userAuditSnapshot()
  var err = 0'u64
  let id = spawnInitProcess("/bin/fdprobe", err)
  if id == 0'u32:
    fail("could not spawn /bin/fdprobe")
  let status = waitAndReap(id)
  if status != 0'u64:
    discard serial.writeString("FD: probe status=")
    writeU64(status)
    discard serial.writeString("\n")
    fail("fdprobe exited nonzero")
  let after = userAuditSnapshot()
  if after.dups <= before.dups:
    fail("dup syscall audit did not advance")
  if after.dup2s <= before.dup2s:
    fail("dup2 syscall audit did not advance")
  if after.dupFaults <= before.dupFaults:
    fail("dup fault audit did not advance")
  if after.forks < before.forks + 3'u64:
    fail("fdprobe fork count too low")
  if after.execs < before.execs + 1'u64:
    fail("fdprobe exec count too low")
  if after.waits < before.waits + 3'u64:
    fail("fdprobe wait count too low")
  if taskCount() != 1:
    fail("fd test left tasks behind")
  if fsOpenHandleCount() != 0 or fsOpenDescriptionCount() != 0:
    fail("fdprobe leaked descriptors")
  if freeFrameCount() != framesBefore:
    fail("fdprobe leaked frames")

proc printSummary(dups, dup2s, dupFaults: uint64) =
  discard serial.writeString("FD: summary dups=")
  writeU64(dups)
  discard serial.writeString(" dup2s=")
  writeU64(dup2s)
  discard serial.writeString(" dupFaults=")
  writeU64(dupFaults)
  discard serial.writeString("\n")

proc runPositive() =
  let owner = TaskId(0)
  fsCloseAllForTask(owner)
  let before = userAuditSnapshot()
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt before fd test")
  testDefaultsAndLowestFree()
  testFileSharingAndUnlink()
  testForkDescriptorTable()
  testConcurrentDefaultInit()
  if fsOpenHandleCount() != 0 or fsOpenDescriptionCount() != 0:
    fail("model tests leaked descriptors")
  discard serial.writeString("FD: model ok\n")
  runProbe()
  let after = userAuditSnapshot()
  let dups = after.dups - before.dups
  let dup2s = after.dup2s - before.dup2s
  let dupFaults = after.dupFaults - before.dupFaults
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after fd test")
  if tssRsp0() != 0'u64:
    fail("TSS rsp0 not cleared after fd test")
  printSummary(dups, dup2s, dupFaults)
  discard serial.writeString("KATANA: FD OK\n")
  katanaHalt()

proc fdTestVariant*(): int =
  when KatanaFdTest >= 0:
    KatanaFdTest
  else:
    -1

proc runFdTest*(which: int) =
  if which != 1:
    fail("bad FD test variant")
  let mountErr = fsMountWritable()
  if mountErr != fsOk:
    fail("writable mount failed")
  if not fs2Mounted():
    fail("fs2Mounted false after mount")
  runPositive()
