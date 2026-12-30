## Rename/rmdir namespace self-test. Boot 1 exercises KATFS2/VFS rename and
## rmdir semantics, the ring-3 syscall probe, cwd updates, open-handle
## replacement, error errnos, audit counters, and leaves persisted renamed/
## removed entries. Boot 2 remounts the same disk and verifies persistence.

import ./memory
import ./exceptions
import ./fs
import ./fs2
import ./usermode
import ./tasks
import ./serial

const
  KatanaNamespaceTest {.intdefine.} = -1

var
  dentBuf: array[MaxDirBatch * DirEntrySize, uint8]

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: NAMESPACE FAIL: ")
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

proc litBuf(dst: var array[160, uint8], s: static string): uint64 =
  for i in 0 ..< s.len:
    dst[i] = uint8(ord(s[i]))
  uint64(s.len)

proc openLit(owner: TaskId, s: static string, flags: uint64,
    outFd: var int): FsError =
  var buf: array[160, uint8]
  let n = litBuf(buf, s)
  fsOpenForTask(owner, addr buf[0], n, outFd, flags)

proc mkdirLit(owner: TaskId, s: static string): FsError =
  var buf: array[160, uint8]
  let n = litBuf(buf, s)
  fsMkdirForTask(owner, addr buf[0], n)

proc unlinkLit(owner: TaskId, s: static string): FsError =
  var buf: array[160, uint8]
  let n = litBuf(buf, s)
  fsUnlinkForTask(owner, addr buf[0], n)

proc rmdirLit(owner: TaskId, s: static string): FsError =
  var buf: array[160, uint8]
  let n = litBuf(buf, s)
  fsRmdirForTask(owner, addr buf[0], n)

proc renameLit(owner: TaskId, oldS, newS: static string): FsError =
  var a: array[160, uint8]
  var b: array[160, uint8]
  let an = litBuf(a, oldS)
  let bn = litBuf(b, newS)
  fsRenameForTask(owner, addr a[0], an, addr b[0], bn)

proc chdirLit(owner: TaskId, s: static string): FsError =
  var buf: array[160, uint8]
  let n = litBuf(buf, s)
  fsChdirForTask(owner, addr buf[0], n)

proc resolveLit(owner: TaskId, s: static string, outNode: var int): FsError =
  var buf: array[160, uint8]
  let n = litBuf(buf, s)
  fsResolveForTask(owner, addr buf[0], n, outNode)

proc writeLit(owner: TaskId, fd: int, s: static string): FsError =
  var buf: array[160, uint8]
  for i in 0 ..< s.len:
    buf[i] = uint8(ord(s[i]))
  var wrote = 0'u64
  let err = fsWriteForTask(owner, fd, addr buf[0], uint64(s.len), wrote)
  if err == fsOk and wrote != uint64(s.len):
    return fsIoError
  err

proc writeNewLit(owner: TaskId, path, content: static string): FsError =
  var fd = 0
  let err = openLit(owner, path,
    FsOpenWriteAccess or FsOpenCreate or FsOpenTruncate, fd)
  if err != fsOk:
    return err
  let werr = writeLit(owner, fd, content)
  let cerr = fsCloseForTask(owner, fd)
  if werr != fsOk:
    return werr
  cerr

proc readPathLit(owner: TaskId, path, expected: static string): FsError =
  var fd = 0
  let err = openLit(owner, path, 0'u64, fd)
  if err != fsOk:
    return err
  var buf: array[256, uint8]
  var got = 0'u64
  let rerr = fsReadForTask(owner, fd, addr buf[0],
    uint64(expected.len) + 1'u64, got)
  let cerr = fsCloseForTask(owner, fd)
  if rerr != fsOk:
    return rerr
  if cerr != fsOk:
    return cerr
  if got != uint64(expected.len):
    return fsIoError
  for i in 0 ..< expected.len:
    if buf[i] != uint8(ord(expected[i])):
      return fsIoError
  fsOk

proc expectMissing(owner: TaskId, s: static string) =
  var node = -999
  if resolveLit(owner, s, node) != fsNotFound:
    fail("expected missing path")

proc expectCwdLit(owner: TaskId, expected: static string) =
  var buf: array[MaxFsPathBuffer + 2, uint8]
  var outLen = 0'u64
  if fsGetCwdForTask(owner, addr buf[0], uint64(sizeof(buf)), outLen) != fsOk:
    fail("getcwd failed")
  if outLen != uint64(expected.len):
    fail("cwd length mismatch")
  for i in 0 ..< expected.len:
    if buf[i] != uint8(ord(expected[i])):
      fail("cwd content mismatch")

proc expectDent(index: int, kind: uint64, name: string) =
  let base = index * DirEntrySize
  var kindGot = 0'u64
  var lenGot = 0'u64
  for b in 0 ..< 8:
    kindGot = kindGot or (uint64(dentBuf[base + b]) shl (b * 8))
    lenGot = lenGot or (uint64(dentBuf[base + 8 + b]) shl (b * 8))
  if kindGot != kind or lenGot != uint64(name.len):
    fail("dent kind/length mismatch")
  for k in 0 ..< name.len:
    if dentBuf[base + 16 + k] != uint8(ord(name[k])):
      fail("dent name mismatch")

proc readDirCheck(owner: TaskId, path: static string,
    expected: openArray[(uint64, string)]) =
  var fd = 0
  if openLit(owner, path, 0'u64, fd) != fsOk:
    fail("readDirCheck open failed")
  var got = 0'u64
  let err = fsGetDentsForTask(owner, fd, addr dentBuf[0], 16'u64, got)
  if err != fsOk or got != uint64(expected.len):
    fail("readDirCheck getdents count mismatch")
  for i in 0 ..< expected.len:
    expectDent(i, expected[i][0], expected[i][1])
  if fsGetDentsForTask(owner, fd, addr dentBuf[0], 16'u64, got) != fsOk or
      got != 0'u64:
    fail("readDirCheck end marker mismatch")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("readDirCheck close failed")

proc spawnNameprobe(): uint64 =
  if not userModeInitialized():
    fail("user mode not initialized")
  let framesBefore = freeFrameCount()
  let userBefore = userAuditSnapshot()
  var spawnErr = 0'u64
  let id = spawnInitProcess("/bin/nameprobe", spawnErr)
  if id == 0'u32:
    fail("could not spawn /bin/nameprobe")
  var spins = 0
  while taskState(id) != tsDone:
    taskYield()
    inc spins
    if spins > 2_000_000:
      fail("nameprobe did not finish")
  if not taskReap(id, result):
    fail("could not reap nameprobe")
  let userAfter = userAuditSnapshot()
  if result != 0'u64:
    fail("nameprobe exit status mismatch")
  if userAfter.renames != userBefore.renames + 3'u64:
    fail("nameprobe rename audit mismatch")
  if userAfter.rmdirs != userBefore.rmdirs + 4'u64:
    fail("nameprobe rmdir audit mismatch")
  if userAfter.badUserCopies != userBefore.badUserCopies + 2'u64:
    fail("nameprobe EFAULT copy audit mismatch")
  if userAfter.userFaults != userBefore.userFaults:
    fail("nameprobe faulted")
  if taskCount() != 1:
    fail("task table not clean after nameprobe")
  if freeFrameCount() != framesBefore:
    fail("nameprobe leaked frames")
  if fsOpenHandleCount() != 0:
    fail("nameprobe leaked descriptors")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after nameprobe")
  if tssRsp0() != 0'u64:
    fail("TSS rsp0 not cleared after nameprobe")

proc testRenameAndRmdir() =
  let owner = TaskId(0)
  fsResetCwdForTask(owner)

  # Build a small tree for file/dir rename and replacement cases.
  if mkdirLit(owner, "/a") != fsOk or mkdirLit(owner, "/a/sub") != fsOk or
      mkdirLit(owner, "/b") != fsOk:
    fail("mkdir tree failed")
  if writeNewLit(owner, "/a/f.txt", "one") != fsOk or
      writeNewLit(owner, "/a/sub/deep.txt", "deep") != fsOk or
      writeNewLit(owner, "/b/old.txt", "old") != fsOk or
      writeNewLit(owner, "/b/keep.txt", "keep") != fsOk:
    fail("write tree failed")
  readDirCheck(owner, "/",
    [(2'u64, "a"), (2'u64, "b"), (2'u64, "bin"), (2'u64, "data")])
  readDirCheck(owner, "/a", [(1'u64, "f.txt"), (2'u64, "sub")])

  let renameBefore = fs2Audit().renames
  if renameLit(owner, "/a/f.txt", "/a/f2.txt") != fsOk:
    fail("file rename failed")
  if fs2Audit().renames != renameBefore + 1'u64:
    fail("file rename audit mismatch")
  expectMissing(owner, "/a/f.txt")
  if readPathLit(owner, "/a/f2.txt", "one") != fsOk:
    fail("renamed file content mismatch")

  # Open handle survives source rename and sees the same data.
  var fd = 0
  if openLit(owner, "/a/f2.txt", FsOpenReadWriteAccess, fd) != fsOk:
    fail("open before rename failed")
  if renameLit(owner, "/a/f2.txt", "/a/live.txt") != fsOk:
    fail("open file rename failed")
  var newOff = 0'u64
  var got = 0'u64
  var readBuf: array[8, uint8]
  if fsSeekForTask(owner, fd, 0'i64, 0'u64, newOff) != fsOk or
      fsReadForTask(owner, fd, addr readBuf[0], 3'u64, got) != fsOk or
      got != 3'u64 or readBuf[0] != uint8(ord('o')) or
      readBuf[1] != uint8(ord('n')) or readBuf[2] != uint8(ord('e')):
    fail("open handle read after rename failed")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("close renamed handle failed")

  # Atomic file replacement preserves the old destination handle until close.
  var oldFd = 0
  if openLit(owner, "/b/old.txt", 0'u64, oldFd) != fsOk:
    fail("open replacement destination failed")
  if renameLit(owner, "/a/live.txt", "/b/old.txt") != fsOk:
    fail("replace file rename failed")
  if readPathLit(owner, "/b/old.txt", "one") != fsOk:
    fail("replacement content mismatch")
  if fsSeekForTask(owner, oldFd, 0'i64, 0'u64, newOff) != fsOk or
      fsReadForTask(owner, oldFd, addr readBuf[0], 3'u64, got) != fsOk or
      got != 3'u64 or readBuf[0] != uint8(ord('o')) or
      readBuf[1] != uint8(ord('l')) or readBuf[2] != uint8(ord('d')):
    fail("replaced destination handle data mismatch")
  if fsCloseForTask(owner, oldFd) != fsOk:
    fail("close replaced destination handle failed")
  expectMissing(owner, "/a/live.txt")
  readDirCheck(owner, "/a", [(2'u64, "sub")])
  readDirCheck(owner, "/b",
    [(1'u64, "keep.txt"), (1'u64, "old.txt")])

  # Directory rename rewrites descendants and updates a task cwd inside it.
  if chdirLit(owner, "/a/sub") != fsOk:
    fail("chdir before dir rename failed")
  expectCwdLit(owner, "/a/sub")
  if renameLit(owner, "/a", "/a_moved") != fsOk:
    fail("directory rename failed")
  expectCwdLit(owner, "/a_moved/sub")
  if readPathLit(owner, "deep.txt", "deep") != fsOk:
    fail("cwd-relative read after dir rename failed")
  expectMissing(owner, "/a")
  readDirCheck(owner, "/a_moved", [(2'u64, "sub")])
  readDirCheck(owner, "/a_moved/sub", [(1'u64, "deep.txt")])
  if chdirLit(owner, "/") != fsOk:
    fail("chdir root failed")

  # Rename error matrix.
  if renameLit(owner, "/data/hello.txt", "/x") != fsReadOnly:
    fail("archive rename not EROFS")
  if renameLit(owner, "/missing", "/x") != fsNotFound:
    fail("missing rename not ENOENT")
  if renameLit(owner, "/b/old.txt", "/nope/x") != fsNotFound:
    fail("missing parent rename not ENOENT")
  if renameLit(owner, "/b/old.txt", "/b/keep.txt/x") != fsNotDir:
    fail("file parent rename not ENOTDIR")
  if renameLit(owner, "/b/old.txt", "/a_moved") != fsIsDir:
    fail("file onto dir not EISDIR")
  if renameLit(owner, "/a_moved", "/b/keep.txt") != fsNotDir:
    fail("dir onto file not ENOTDIR")
  if renameLit(owner, "/a_moved", "/b") != fsNotEmpty:
    fail("dir onto nonempty dir not ENOTEMPTY")
  if mkdirLit(owner, "/destcwd") != fsOk or
      chdirLit(owner, "/destcwd") != fsOk:
    fail("destcwd setup failed")
  if renameLit(owner, "/a_moved", "/destcwd") != fsBusy:
    fail("dir onto cwd dir not EBUSY")
  if chdirLit(owner, "/") != fsOk or rmdirLit(owner, "/destcwd") != fsOk:
    fail("destcwd cleanup failed")
  if mkdirLit(owner, "/a_moved/inner") != fsOk:
    fail("mkdir inner failed")
  if renameLit(owner, "/a_moved", "/a_moved/inner/x") != fsBadArgument:
    fail("dir into own subtree not EINVAL")
  if renameLit(owner, "/b/old.txt", "/b/old.txt") != fsOk:
    fail("same-path rename failed")

  # Descendant target path overflow must reject before changing anything.
  if mkdirLit(owner, "/d12345678") != fsOk or
      writeNewLit(owner, "/d12345678/childfilename", "childdata") != fsOk:
    fail("long-path fixture setup failed")
  var newLong: array[160, uint8]
  var newLongLen = 0
  newLong[newLongLen] = uint8(ord('/'))
  inc newLongLen
  for i in 0 ..< 30:
    newLong[newLongLen] = uint8(ord('q'))
    inc newLongLen
  var oldD: array[160, uint8]
  let oldDLen = litBuf(oldD, "/d12345678")
  if fsRenameForTask(owner, addr oldD[0], oldDLen,
      addr newLong[0], uint64(newLongLen)) != fsNameTooLong:
    fail("descendant path overflow not ENAMETOOLONG")
  if readPathLit(owner, "/d12345678/childfilename", "childdata") != fsOk:
    fail("overflowing rename mutated source")

  # rmdir error matrix and success paths.
  if rmdirLit(owner, "/b") != fsNotEmpty:
    fail("rmdir nonempty not ENOTEMPTY")
  if rmdirLit(owner, "/b/old.txt") != fsNotDir:
    fail("rmdir file not ENOTDIR")
  if rmdirLit(owner, "/missing") != fsNotFound:
    fail("rmdir missing not ENOENT")
  if rmdirLit(owner, "/") != fsBadArgument:
    fail("rmdir root not EINVAL")
  if rmdirLit(owner, "/data") != fsReadOnly:
    fail("rmdir archive dir not EROFS")
  if rmdirLit(owner, "/data/hello.txt") != fsNotDir:
    fail("rmdir archive file not ENOTDIR")
  var dirFd = 0
  if openLit(owner, "/a_moved/sub", 0'u64, dirFd) != fsOk:
    fail("open dir before rmdir failed")
  if rmdirLit(owner, "/a_moved/sub") != fsBusy:
    fail("rmdir open dir not EBUSY")
  if fsCloseForTask(owner, dirFd) != fsOk:
    fail("close open dir failed")
  if unlinkLit(owner, "/a_moved/sub/deep.txt") != fsOk:
    fail("unlink deep before rmdir failed")
  if chdirLit(owner, "/a_moved/sub") != fsOk:
    fail("chdir into rmdir target failed")
  if rmdirLit(owner, "/a_moved/sub") != fsBusy:
    fail("rmdir cwd not EBUSY")
  if chdirLit(owner, "/") != fsOk:
    fail("chdir root before rmdir failed")
  let rmdirBefore = fs2Audit().rmdirs
  if rmdirLit(owner, "/a_moved/sub") != fsOk:
    fail("rmdir empty dir failed")
  if fs2Audit().rmdirs != rmdirBefore + 1'u64:
    fail("rmdir audit mismatch")
  expectMissing(owner, "/a_moved/sub")

  # Persisted state for phase2 and host metadata verification.
  if mkdirLit(owner, "/persist") != fsOk or
      writeNewLit(owner, "/persist/old.txt", "persisted") != fsOk or
      renameLit(owner, "/persist/old.txt", "/persist/new.txt") != fsOk:
    fail("persist file rename failed")
  if mkdirLit(owner, "/pdir_old") != fsOk or
      mkdirLit(owner, "/pdir_old/sub") != fsOk or
      writeNewLit(owner, "/pdir_old/sub/keep.txt", "nested") != fsOk or
      renameLit(owner, "/pdir_old", "/pdir_new") != fsOk:
    fail("persist dir rename failed")
  if mkdirLit(owner, "/gone") != fsOk or rmdirLit(owner, "/gone") != fsOk:
    fail("persist rmdir failed")

  # Ring-3 syscall probe.
  discard spawnNameprobe()

  # Clean up non-persistent fixtures so the disk has a small known state.
  if unlinkLit(owner, "/b/old.txt") != fsOk or
      unlinkLit(owner, "/b/keep.txt") != fsOk or
      rmdirLit(owner, "/b") != fsOk:
    fail("cleanup /b failed")
  if rmdirLit(owner, "/a_moved/inner") != fsOk or
      rmdirLit(owner, "/a_moved") != fsOk:
    fail("cleanup /a_moved failed")
  if unlinkLit(owner, "/d12345678/childfilename") != fsOk or
      rmdirLit(owner, "/d12345678") != fsOk:
    fail("cleanup long path failed")
  expectMissing(owner, "/a_moved")
  readDirCheck(owner, "/",
    [(2'u64, "bin"), (2'u64, "data"), (2'u64, "pdir_new"),
     (2'u64, "persist")])

  let audit = fs2Audit()
  if audit.liveEntries != 5:
    fail("phase1 live entry count mismatch")
  if audit.usedBlocks != 2'u64:
    fail("phase1 used block count mismatch")
  if fsOpenHandleCount() != 0:
    fail("phase1 leaked descriptors")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after phase1")
  discard serial.writeString("NAMESPACE: phase1 renames=")
  writeU64(audit.renames)
  discard serial.writeString(" rmdirs=")
  writeU64(audit.rmdirs)
  discard serial.writeString(" live=5\n")
  discard serial.writeString("KATANA: NAMESPACE PHASE1 OK\n")
  katanaHalt()

proc phase2() =
  let owner = TaskId(0)
  fsResetCwdForTask(owner)
  expectMissing(owner, "/persist/old.txt")
  if readPathLit(owner, "/persist/new.txt", "persisted") != fsOk:
    fail("persisted renamed file mismatch")
  expectMissing(owner, "/pdir_old")
  if readPathLit(owner, "/pdir_new/sub/keep.txt", "nested") != fsOk:
    fail("persisted renamed dir content mismatch")
  expectMissing(owner, "/gone")
  readDirCheck(owner, "/",
    [(2'u64, "bin"), (2'u64, "data"), (2'u64, "pdir_new"),
     (2'u64, "persist")])

  # Verify rename works after remount and round-trip the persisted file name.
  if renameLit(owner, "/persist/new.txt", "/persist/after.txt") != fsOk:
    fail("post-remount rename failed")
  expectMissing(owner, "/persist/new.txt")
  if readPathLit(owner, "/persist/after.txt", "persisted") != fsOk:
    fail("post-remount renamed content mismatch")
  if renameLit(owner, "/persist/after.txt", "/persist/new.txt") != fsOk:
    fail("post-remount rename back failed")
  expectMissing(owner, "/persist/after.txt")
  if mkdirLit(owner, "/reboot_empty") != fsOk or
      rmdirLit(owner, "/reboot_empty") != fsOk:
    fail("post-remount rmdir failed")
  expectMissing(owner, "/reboot_empty")

  let audit = fs2Audit()
  if audit.liveEntries != 5:
    fail("phase2 live entry count mismatch")
  if audit.usedBlocks != 2'u64:
    fail("phase2 used block count mismatch")
  if fsOpenHandleCount() != 0:
    fail("phase2 leaked descriptors")
  discard serial.writeString("NAMESPACE: phase2 renames=")
  writeU64(audit.renames)
  discard serial.writeString(" rmdirs=")
  writeU64(audit.rmdirs)
  discard serial.writeString(" live=5\n")
  discard serial.writeString("KATANA: NAMESPACE OK\n")
  katanaHalt()

proc nameTestVariant*(): int =
  when KatanaNamespaceTest >= 0:
    KatanaNamespaceTest
  else:
    -1

proc runNameTest*(which: int) =
  if which != 1:
    fail("bad namespace test variant")
  let mountErr = fsMountWritable()
  if mountErr != fsOk:
    fail("writable mount failed")
  if not fs2Mounted():
    fail("KATFS2 not mounted")
  var node = -999
  if resolveLit(TaskId(0), "/persist", node) == fsOk:
    phase2()
  else:
    testRenameAndRmdir()
