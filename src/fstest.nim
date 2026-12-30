## Read-only initramfs and filesystem self-test: archive validation mutations,
## path normalization and lookup errors, descriptor model/exhaustion, ring-3
## filesystem syscalls, path-based spawn/wait/reap, and orphan reaping.

import ./memory
import ./paging
import ./exceptions
import ./fs
import ./elf
import ./usermode
import ./tasks
import ./timer
import ./serial

const
  KatanaFsTest {.intdefine.} = -1
  MaxWaitYields = 1_000_000
  ArchiveTestBufferSize = 512 * 1024
  EntryOffset = 32

var
  katanaFsStart {.importc: "katana_initramfs_start".}: uint8
  katanaFsEnd {.importc: "katana_initramfs_end".}: uint8
  mutatedArchive: array[ArchiveTestBufferSize, uint8]

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: FS FAIL: ")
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

proc archivePtr(): ptr uint8 = addr katanaFsStart

proc archiveLen(): uint64 =
  cast[uint64](addr katanaFsEnd) - cast[uint64](addr katanaFsStart)

proc resetArchive() =
  let len = int(archiveLen())
  if len > ArchiveTestBufferSize:
    fail("initramfs exceeds test buffer")
  let src = cast[ptr UncheckedArray[uint8]](archivePtr())
  for i in 0 ..< len:
    mutatedArchive[i] = src[i]

proc put32(off: int, value: uint32) =
  for i in 0 ..< 4:
    mutatedArchive[off + i] = uint8((value shr (i * 8)) and 0xFF'u32)

proc put64(off: int, value: uint64) =
  for i in 0 ..< 8:
    mutatedArchive[off + i] = uint8((value shr (i * 8)) and 0xFF'u64)

proc setEntryPath(index: int, path: static string) =
  let eoff = EntryOffset + index * 64
  put32(eoff + 4, uint32(path.len))
  for i in 0 ..< 40:
    mutatedArchive[eoff + 24 + i] = 0'u8
  for i in 0 ..< path.len:
    mutatedArchive[eoff + 24 + i] = uint8(ord(path[i]))

proc expectMalformed(expected: FsError, label: string) =
  let readyBefore = fsReady()
  let countBefore = fsEntryCount()
  let err = fsValidateArchive(cast[ptr uint8](addr mutatedArchive[0]),
    archiveLen())
  if err != expected:
    discard serial.writeString("FS: malformed '")
    discard serial.writeString(label)
    discard serial.writeString("' got ")
    writeU64(uint64(ord(err)))
    discard serial.writeString(" expected ")
    writeU64(uint64(ord(expected)))
    discard serial.writeString("\n")
    fail("malformed archive result mismatch")
  if fsReady() != readyBefore or fsEntryCount() != countBefore:
    fail("archive validation changed filesystem state")

proc testArchiveValidation() =
  if fsValidateArchive(archivePtr(), archiveLen()) != fsOk:
    fail("embedded archive did not validate")
  if not fsReady():
    fail("filesystem not ready after boot init")
  if fsEntryCount() != 27:
    fail("unexpected embedded archive entry count")
  if fsArchiveBytes() != archiveLen():
    fail("embedded archive size mismatch")
  let len = archiveLen()
  if len < 700'u64 or len > uint64(ArchiveTestBufferSize):
    fail("embedded archive size out of test range")
  var cases = 0

  let shortErr = fsValidateArchive(archivePtr(), 31'u64)
  if shortErr != fsInvalidArchive:
    fail("short archive not rejected")
  inc cases
  let hugeErr = fsValidateArchive(archivePtr(), MaxFsArchiveBytes + 1'u64)
  if hugeErr != fsInvalidArchive:
    fail("oversized archive not rejected")
  inc cases

  resetArchive(); mutatedArchive[0] = uint8(ord('X'))
  expectMalformed(fsBadMagic, "magic"); inc cases

  resetArchive(); put32(8, 2'u32)
  expectMalformed(fsBadVersion, "version"); inc cases

  resetArchive(); put32(12, uint32(MaxFsEntries + 1))
  expectMalformed(fsBadEntryCount, "entry-count"); inc cases

  resetArchive(); put64(16, 64'u64)
  expectMalformed(fsBadTable, "table-offset"); inc cases

  resetArchive(); put64(24, len - 1'u64)
  expectMalformed(fsBadTotalSize, "total-size"); inc cases

  resetArchive(); put32(EntryOffset, 7'u32)
  expectMalformed(fsBadEntryType, "entry-type"); inc cases

  resetArchive(); put32(EntryOffset + 4, 0'u32)
  expectMalformed(fsBadPath, "path-empty"); inc cases

  resetArchive(); put32(EntryOffset + 4, 40'u32)
  expectMalformed(fsBadPath, "path-too-long"); inc cases

  resetArchive(); mutatedArchive[EntryOffset + 24] = uint8(ord('/'))
  expectMalformed(fsBadPath, "path-leading-slash"); inc cases

  resetArchive(); mutatedArchive[EntryOffset + 24 + 3] = uint8(ord('x'))
  expectMalformed(fsBadPath, "path-no-nul"); inc cases

  resetArchive(); setEntryPath(0, ".")
  expectMalformed(fsBadPath, "path-dot"); inc cases

  resetArchive(); setEntryPath(0, "..")
  expectMalformed(fsBadPath, "path-dotdot"); inc cases

  resetArchive(); setEntryPath(1, "a//b")
  expectMalformed(fsBadPath, "path-double-slash"); inc cases

  resetArchive(); setEntryPath(0, "bin/")
  expectMalformed(fsBadPath, "path-trailing-slash"); inc cases

  resetArchive(); setEntryPath(1, "bin")
  expectMalformed(fsDuplicatePath, "duplicate-path"); inc cases

  resetArchive(); setEntryPath(1, "nope/child")
  expectMalformed(fsBadParent, "missing-parent"); inc cases

  resetArchive(); put64(EntryOffset + 16, 1'u64)
  expectMalformed(fsBadDataRange, "dir-data-length"); inc cases

  resetArchive(); put64(EntryOffset + 64 + 8, len + 8'u64)
  expectMalformed(fsBadDataRange, "data-offset-oob"); inc cases

  resetArchive(); put64(EntryOffset + 64 + 16, len)
  expectMalformed(fsBadDataRange, "data-length-oob"); inc cases

  discard serial.writeString("FS: malformed cases=")
  writeU64(uint64(cases))
  discard serial.writeString("\n")

proc resolveLiteral(s: static string, outNode: var int): FsError =
  var buf: array[128, uint8]
  for i in 0 ..< s.len:
    buf[i] = uint8(ord(s[i]))
  fsResolveBytes(addr buf[0], uint64(s.len), outNode)

proc checkDataPrefix(node: int, expected: static string) =
  var ptrData: ptr uint8 = nil
  var dataLen = 0'u64
  if fsNodeData(node, ptrData, dataLen) != fsOk:
    fail("node data lookup failed")
  if dataLen < uint64(expected.len):
    fail("node data shorter than expected")
  let p = cast[ptr UncheckedArray[uint8]](ptrData)
  for i in 0 ..< expected.len:
    if p[i] != uint8(ord(expected[i])):
      fail("node data prefix mismatch")

proc testPathModel() =
  var node = -999
  var st: FsStat

  if resolveLiteral("/", node) != fsOk or node != -1:
    fail("root resolution failed")
  if fsNodeStat(node, st) != fsOk or st.kind != fkDir or st.size != 0'u64:
    fail("root stat mismatch")
  if resolveLiteral("///", node) != fsOk or node != -1:
    fail("slash-only path did not resolve to root")
  if resolveLiteral("/../../data/hello.txt", node) != fsOk:
    fail("root-clamped dotdot path failed")
  if fsNodeStat(node, st) != fsOk or st.kind != fkFile or st.size != 17'u64:
    fail("hello stat mismatch")
  checkDataPrefix(node, "KATANA initramfs")

  if resolveLiteral("data//nested/./deep.txt", node) != fsOk:
    fail("normalized nested path failed")
  if fsNodeStat(node, st) != fsOk or st.kind != fkFile or st.size != 5'u64:
    fail("deep stat mismatch")
  checkDataPrefix(node, "deep")

  if resolveLiteral("/data/../bin/child", node) != fsOk:
    fail("dotdot file path failed")
  if fsNodeStat(node, st) != fsOk or st.kind != fkFile or st.size == 0'u64:
    fail("child stat mismatch")
  checkDataPrefix(node, "\x7fELF")

  if resolveLiteral("data/empty", node) != fsOk:
    fail("empty file resolution failed")
  if fsNodeStat(node, st) != fsOk or st.kind != fkFile or st.size != 0'u64:
    fail("empty file stat mismatch")

  if resolveLiteral("/data", node) != fsOk:
    fail("data directory resolution failed")
  if fsNodeStat(node, st) != fsOk or st.kind != fkDir:
    fail("data directory stat mismatch")
  var dp: ptr uint8 = nil
  var dl = 0'u64
  if fsNodeData(node, dp, dl) != fsIsDir:
    fail("directory node data was not rejected")

  if resolveLiteral("/data/..", node) != fsOk or node != -1:
    fail("dotdot to root failed")
  if resolveLiteral("data/hello.txt", node) != fsOk:
    fail("relative path resolution failed")

  if resolveLiteral("/missing", node) != fsNotFound:
    fail("missing path not ENOENT")
  if resolveLiteral("/data/hello.txt/x", node) != fsNotDir:
    fail("file-as-directory not ENOTDIR")
  if resolveLiteral("", node) != fsBadPath:
    fail("empty path not rejected")
  if resolveLiteral("data/data/data/data/data/data/data/data/data/data",
      node) != fsNameTooLong:
    fail("overlong normalized path not rejected")

proc wireU64(buf: ptr uint8, off: int): uint64 =
  var value = 0'u64
  let p = cast[ptr UncheckedArray[uint8]](buf)
  for i in 0 ..< 8:
    value = value or (uint64(p[off + i]) shl (i * 8))
  value

proc wireNameEquals(buf: ptr uint8, expected: static string): bool =
  let p = cast[ptr UncheckedArray[uint8]](buf)
  for i in 0 ..< expected.len:
    if p[16 + i] != uint8(ord(expected[i])):
      return false
  true

proc openLiteral(owner: TaskId, s: static string, outFd: var int): FsError =
  var buf: array[128, uint8]
  for i in 0 ..< s.len:
    buf[i] = uint8(ord(s[i]))
  fsOpenForTask(owner, addr buf[0], uint64(s.len), outFd)

proc testFdModel() =
  let owner = TaskId(0)
  fsCloseAllForTask(owner)
  if fsOpenHandleCount() != 0:
    fail("descriptor table not empty before model test")
  var fd = 0
  if openLiteral(owner, "/data/hello.txt", fd) != fsOk:
    fail("model open failed")
  var buf: array[32, uint8]
  var got = 0'u64
  if fsReadForTask(owner, fd, addr buf[0], 5'u64, got) != fsOk or got != 5'u64:
    fail("model read failed")
  if buf[0] != uint8(ord('K')) or buf[4] != uint8(ord('N')):
    fail("model read content mismatch")
  if fsRollbackForTask(owner, fd, 5'u64) != fsOk:
    fail("model rollback failed")
  if fsReadForTask(owner, fd, addr buf[0], 32'u64, got) != fsOk or
      got != 17'u64:
    fail("model re-read after rollback failed")
  if fsReadForTask(owner, fd, addr buf[0], 32'u64, got) != fsOk or
      got != 0'u64:
    fail("model EOF read failed")
  if fsGetDentsForTask(owner, fd, addr buf[0], 1'u64, got) != fsNotDir:
    fail("getdents on file descriptor not ENOTDIR")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("model close failed")
  if fsCloseForTask(owner, fd) != fsBadHandle:
    fail("double close not EBADF")
  if fsRollbackForTask(owner, fd, 1'u64) != fsBadHandle:
    fail("rollback on closed fd not EBADF")

  if openLiteral(owner, "/data", fd) != fsOk:
    fail("model directory open failed")
  if fsReadForTask(owner, fd, addr buf[0], 8'u64, got) != fsIsDir:
    fail("read on directory not EISDIR")
  var dirent: array[MaxDirBatch * DirEntrySize, uint8]
  if fsGetDentsForTask(owner, fd, addr dirent[0], 1'u64, got) != fsOk or
      got != 1'u64:
    fail("model getdents first batch failed")
  if wireU64(addr dirent[0], 0) != 1'u64 or
      wireU64(addr dirent[0], 8) != 5'u64 or
      not wireNameEquals(addr dirent[0], "empty"):
    fail("model getdents first entry mismatch")
  if fsGetDentsForTask(owner, fd, addr dirent[0], 16'u64, got) != fsOk or
      got != 2'u64:
    fail("model getdents second batch failed")
  if wireU64(addr dirent[0], 0) != 1'u64 or
      wireU64(addr dirent[0], 8) != 9'u64 or
      not wireNameEquals(addr dirent[0], "hello.txt"):
    fail("model getdents second entry mismatch")
  if wireU64(addr dirent[64], 0) != 2'u64 or
      wireU64(addr dirent[64], 8) != 6'u64 or
      not wireNameEquals(addr dirent[64], "nested"):
    fail("model getdents third entry mismatch")
  if fsGetDentsForTask(owner, fd, addr dirent[0], 16'u64, got) != fsOk or
      got != 0'u64:
    fail("model getdents end failed")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("model directory close failed")

  var fds: array[MaxOpenFilesPerTask, int]
  for i in 0 ..< MaxOpenFilesPerTask:
    if openLiteral(owner, "/data/hello.txt", fds[i]) != fsOk:
      fail("model fill open failed")
    if fds[i] < 0 or fds[i] >= MaxFdsPerTask:
      fail("file open returned out-of-range descriptor")
  if openLiteral(owner, "/data/hello.txt", fd) != fsTooManyFiles:
    fail("model fd exhaustion not EMFILE")
  if fsOpenHandleCount() != MaxOpenFilesPerTask:
    fail("model handle count mismatch after fill")
  for i in 0 ..< MaxOpenFilesPerTask:
    if fsCloseForTask(owner, fds[i]) != fsOk:
      fail("model fill close failed")
  if fsOpenHandleCount() != 0:
    fail("model handle count not zero after close")

proc spawnArchive(path: static string): TaskId =
  var pathBuf: array[128, uint8]
  for i in 0 ..< path.len:
    pathBuf[i] = uint8(ord(path[i]))
  var node = -1
  if fsResolveBytes(addr pathBuf[0], uint64(path.len), node) != fsOk:
    fail("archive spawn path missing")
  var imagePtr: ptr uint8 = nil
  var imageLen = 0'u64
  if fsNodeData(node, imagePtr, imageLen) != fsOk:
    fail("archive spawn data lookup failed")
  var res = loadElf64Kernel(imagePtr, imageLen, nil, 0)
  if res.error != elfOk:
    fail("archive spawn ELF load failed")
  let id = spawnLoadedElf(res, 0'u32)
  if id == 0'u32:
    fail("archive spawn failed")
  id

proc waitTaskDone(id: TaskId, label: string) =
  var spins = 0
  while taskState(id) != tsDone:
    taskYield()
    inc spins
    if spins > MaxWaitYields:
      fail(label)
  if currentAddressSpaceRoot() != pagingRootPhys():
    fail("kernel root not restored after user task")

proc reapTask(id: TaskId, label: string): uint64 =
  if not taskReap(id, result):
    fail(label)

proc testUserFsProbe() =
  if fsOpenHandleCount() != 0:
    fail("open handles leaked before probe")
  let framesBefore = freeFrameCount()
  let before = userAuditSnapshot()
  let taskBefore = taskAuditSnapshot()
  let id = spawnArchive("bin/fsprobe")
  waitTaskDone(id, "fsprobe did not finish")
  let status = reapTask(id, "could not reap fsprobe")
  if status != 0'u64:
    discard serial.writeString("FS: fsprobe status=")
    writeU64(status)
    discard serial.writeString("\n")
    fail("fsprobe exit status mismatch")
  if taskState(id) != tsFree:
    fail("fsprobe slot not freed by reap")
  if fsOpenHandleCount() != 0:
    fail("fsprobe left open descriptors after termination")
  if freeFrameCount() != framesBefore:
    fail("fsprobe leaked frames")
  let after = userAuditSnapshot()
  if after.opens != before.opens + 6'u64:
    fail("probe open audit mismatch")
  if after.reads != before.reads + 3'u64:
    fail("probe read audit mismatch")
  if after.closes != before.closes + 5'u64:
    fail("probe close audit mismatch")
  if after.stats != before.stats + 1'u64:
    fail("probe stat audit mismatch")
  if after.dirReads != before.dirReads + 5'u64:
    fail("probe getdents call audit mismatch")
  if after.dirEntries != before.dirEntries + 5'u64:
    fail("probe getdents entry audit mismatch")
  if after.fsErrors != before.fsErrors + 8'u64:
    fail("probe filesystem error audit mismatch")
  if after.badUserCopies != before.badUserCopies + 2'u64:
    fail("probe bad user copy audit mismatch")
  if after.spawns != before.spawns + 1'u64:
    fail("probe spawn audit mismatch")
  if after.spawnFaults != before.spawnFaults + 2'u64:
    fail("probe spawn error audit mismatch")
  if after.waitBlocks != before.waitBlocks + 1'u64:
    fail("probe wait block audit mismatch")
  if after.waits != before.waits + 1'u64:
    fail("probe wait audit mismatch")
  if after.reaps != before.reaps + 1'u64:
    fail("probe reap audit mismatch")
  if after.waitErrors != before.waitErrors:
    fail("probe wait error audit mismatch")
  let taskAfter = taskAuditSnapshot()
  if taskAfter.reaps != taskBefore.reaps + 2'u64:
    fail("probe task reap audit mismatch")

proc testOrphans() =
  if not timerIdleHookInstalled():
    fail("kernel idle orphan hook not installed")
  let framesBefore = freeFrameCount()
  let before = taskAuditSnapshot()
  let id = spawnArchive("bin/orphan")
  waitTaskDone(id, "orphan parent did not finish")
  let status = reapTask(id, "could not reap orphan parent")
  if status != 5'u64:
    fail("orphan parent status mismatch")
  var spins = 0
  var reaped = 0'u64
  while reaped == 0'u64:
    reaped = taskReapOrphans()
    if reaped > 0'u64:
      break
    taskYield()
    inc spins
    if spins > MaxWaitYields:
      fail("orphan child was not reaped")
  if reaped != 1'u64:
    fail("orphan reaper count mismatch")
  if taskCount() != 1:
    fail("orphan test left tasks behind")
  if freeFrameCount() != framesBefore:
    fail("orphan test leaked frames")
  if fsOpenHandleCount() != 0:
    fail("orphan test left open handles")
  let after = taskAuditSnapshot()
  if after.orphanReaps != before.orphanReaps + 1'u64:
    fail("orphan reap audit mismatch")
  if after.reaps != before.reaps + 2'u64:
    fail("orphan total reap audit mismatch")

proc runPositive() =
  if not userModeInitialized():
    fail("user mode not initialized")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt before FS tests")
  let framesBefore = freeFrameCount()
  testArchiveValidation()
  testPathModel()
  testFdModel()
  testUserFsProbe()
  testOrphans()
  if taskCount() != 1:
    fail("task table not clean after FS tests")
  if freeFrameCount() != framesBefore:
    fail("FS tests leaked frames")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after FS tests")
  if tssRsp0() != 0'u64:
    fail("TSS rsp0 not cleared for boot task")
  discard serial.writeString(
    "FS: summary malformed=21 entries=27 opens=6 reads=3 dirReads=5 spawns=2 orphans=1\n")
  discard serial.writeString("KATANA: FS OK\n")
  katanaHalt()

proc fsTestVariant*(): int =
  when KatanaFsTest >= 0:
    KatanaFsTest
  else:
    -1

proc runFsTest*(which: int) =
  case which
  of 1:
    runPositive()
  else:
    fail("bad FS test variant")
