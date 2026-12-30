## Hard-link and link-count self-test. Boot 1 exercises KATFS2 alias metadata,
## shared extents across names, truncation/read/write visibility, unlink/rename
## lifecycle and link-count-free timing, error/audit paths, the ring-3 syscall
## probe, and leaves persisted canonical + unlinked-canonical aliases. Boot 2
## remounts and verifies both persisted link shapes and post-remount mutation.

import ./memory
import ./exceptions
import ./fs
import ./fs2
import ./usermode
import ./tasks
import ./serial

const
  KatanaHardlinkTest {.intdefine.} = -1

var
  dentBuf: array[MaxDirBatch * DirEntrySize, uint8]

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: HARDLINK FAIL: ")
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

proc linkLit(owner: TaskId, oldS, newS: static string): FsError =
  var a: array[160, uint8]
  var b: array[160, uint8]
  let an = litBuf(a, oldS)
  let bn = litBuf(b, newS)
  fsLinkForTask(owner, addr a[0], an, addr b[0], bn)

proc symlinkLit(owner: TaskId, target, linkPath: static string): FsError =
  var t: array[160, uint8]
  var l: array[160, uint8]
  let tn = litBuf(t, target)
  let ln = litBuf(l, linkPath)
  fsSymlinkForTask(owner, addr t[0], tn, addr l[0], ln)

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

proc checkReadPath(owner: TaskId, path, expected: static string) =
  var fd = 0
  if openLit(owner, path, 0'u64, fd) != fsOk:
    fail("open read path failed")
  var buf: array[256, uint8]
  var got = 0'u64
  if fsReadForTask(owner, fd, addr buf[0],
      uint64(expected.len) + 1'u64, got) != fsOk:
    fail("read path failed")
  discard fsCloseForTask(owner, fd)
  if got != uint64(expected.len):
    fail("read path length mismatch")
  for i in 0 ..< expected.len:
    if buf[i] != uint8(ord(expected[i])):
      fail("read path content mismatch")

proc expectMissing(owner: TaskId, s: static string) =
  var node = -999
  if resolveLit(owner, s, node) != fsNotFound:
    fail("expected missing path")

proc expectResolve(owner: TaskId, s: static string,
    expectedSize: uint64) =
  var node = -999
  if resolveLit(owner, s, node) != fsOk:
    fail("resolve failed")
  var st: FsStat
  if fsNodeStat(node, st) != fsOk or st.kind != fkFile or
      st.size != expectedSize:
    fail("follow stat mismatch")

proc expectLstat(owner: TaskId, s: static string, expectedKind: FsKind,
    expectedSize: uint64) =
  var buf: array[160, uint8]
  let n = litBuf(buf, s)
  var st: FsStat
  if fsLstatForTask(owner, addr buf[0], n, st) != fsOk or
      st.kind != expectedKind or st.size != expectedSize:
    fail("lstat mismatch")

proc expectLinkCount(owner: TaskId, s: static string, expected: uint32) =
  var node = -999
  if resolveLit(owner, s, node) != fsOk or node > -2:
    fail("link count resolve failed")
  let idx = -2 - node
  if fs2EntryLinkCount(idx) != expected:
    fail("link count mismatch")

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

proc capDirPath(n: int, dst: var array[32, uint8]): int =
  dst[0] = uint8(ord('/'))
  dst[1] = uint8(ord('c'))
  dst[2] = uint8(ord('a'))
  dst[3] = uint8(ord('p'))
  dst[4] = uint8(ord('/'))
  dst[5] = uint8(ord('d'))
  result = 6
  var x = n
  var digits: array[8, int]
  var dn = 0
  if x == 0:
    dst[result] = uint8(ord('0'))
    inc result
    return
  while x > 0:
    digits[dn] = x mod 10
    inc dn
    x = x div 10
  while dn > 0:
    dec dn
    dst[result] = uint8(ord('0') + digits[dn])
    inc result

proc testCapacity(owner: TaskId) =
  if mkdirLit(owner, "/cap") != fsOk or
      writeNewLit(owner, "/cap/src", "") != fsOk:
    fail("capacity fixture setup failed")
  var created = 0
  var sawFull = false
  for i in 0 ..< 64:
    var p: array[32, uint8]
    let n = capDirPath(i, p)
    let err = fsMkdirForTask(owner, addr p[0], uint64(n))
    if err == fsOk:
      inc created
    elif err == fsNoSpace:
      sawFull = true
      break
    else:
      fail("unexpected capacity fill error")
  if not sawFull or created != 30:
    fail("capacity fill count mismatch")
  let before = fs2Audit().hardlinks
  if linkLit(owner, "/cap/src", "/cap/link") != fsNoSpace:
    fail("full-table hardlink not ENOSPC")
  if fs2Audit().hardlinks != before:
    fail("failed hardlink advanced audit")
  for i in 0 ..< created:
    var p: array[32, uint8]
    let n = capDirPath(i, p)
    if fsRmdirForTask(owner, addr p[0], uint64(n)) != fsOk:
      fail("capacity cleanup rmdir failed")
  if unlinkLit(owner, "/cap/src") != fsOk or
      rmdirLit(owner, "/cap") != fsOk:
    fail("capacity cleanup failed")
  if fs2Audit().liveEntries != 0:
    fail("capacity cleanup leaked entries")

proc testHardlinkLifecycle(owner: TaskId) =
  if mkdirLit(owner, "/h") != fsOk or
      writeNewLit(owner, "/h/a.txt", "alpha") != fsOk:
    fail("hardlink fixture setup failed")
  let beforeLink = fs2Audit()
  if linkLit(owner, "/h/a.txt", "/h/b.txt") != fsOk:
    fail("hardlink create failed")
  let afterLink = fs2Audit()
  if afterLink.hardlinks != beforeLink.hardlinks + 1'u64:
    fail("hardlink audit mismatch")
  if afterLink.liveEntries != beforeLink.liveEntries + 1:
    fail("hardlink live entry count mismatch")
  if afterLink.usedBlocks != beforeLink.usedBlocks:
    fail("hardlink allocated extra data blocks")
  expectLinkCount(owner, "/h/a.txt", 2'u32)
  expectLinkCount(owner, "/h/b.txt", 2'u32)
  checkReadPath(owner, "/h/a.txt", "alpha")
  checkReadPath(owner, "/h/b.txt", "alpha")
  expectResolve(owner, "/h/b.txt", 5'u64)

  var fd = 0
  var newOff = 0'u64
  if openLit(owner, "/h/b.txt", FsOpenReadWriteAccess, fd) != fsOk:
    fail("open alias write failed")
  if fsSeekForTask(owner, fd, 0'i64, 2'u64, newOff) != fsOk or
      newOff != 5'u64:
    fail("seek alias end failed")
  if writeLit(owner, fd, "!") != fsOk or
      fsCloseForTask(owner, fd) != fsOk:
    fail("write alias failed")
  checkReadPath(owner, "/h/a.txt", "alpha!")

  if openLit(owner, "/h/a.txt",
      FsOpenWriteAccess or FsOpenTruncate, fd) != fsOk or
      fsCloseForTask(owner, fd) != fsOk:
    fail("truncate through canonical failed")
  expectResolve(owner, "/h/b.txt", 0'u64)
  if openLit(owner, "/h/a.txt", FsOpenWriteAccess, fd) != fsOk or
      writeLit(owner, fd, "beta") != fsOk or
      fsCloseForTask(owner, fd) != fsOk:
    fail("rewrite through canonical failed")
  checkReadPath(owner, "/h/b.txt", "beta")
  readDirCheck(owner, "/h", [(1'u64, "a.txt"), (1'u64, "b.txt")])

  if linkLit(owner, "/h/b.txt", "/h/c.txt") != fsOk:
    fail("third hardlink create failed")
  expectLinkCount(owner, "/h/c.txt", 3'u32)
  checkReadPath(owner, "/h/c.txt", "beta")
  if renameLit(owner, "/h/a.txt", "/h/b.txt") != fsOk:
    fail("same-file hardlink rename not no-op")
  expectResolve(owner, "/h/a.txt", 4'u64)
  expectResolve(owner, "/h/b.txt", 4'u64)
  checkReadPath(owner, "/h/a.txt", "beta")
  if renameLit(owner, "/h/c.txt", "/h/d.txt") != fsOk:
    fail("alias rename failed")
  expectMissing(owner, "/h/c.txt")
  checkReadPath(owner, "/h/d.txt", "beta")
  expectLinkCount(owner, "/h/d.txt", 3'u32)
  if renameLit(owner, "/h/a.txt", "/h/a2.txt") != fsOk:
    fail("canonical rename failed")
  expectMissing(owner, "/h/a.txt")
  checkReadPath(owner, "/h/a2.txt", "beta")
  expectLinkCount(owner, "/h/a2.txt", 3'u32)
  if unlinkLit(owner, "/h/b.txt") != fsOk:
    fail("unlink one hardlink failed")
  expectMissing(owner, "/h/b.txt")
  expectLinkCount(owner, "/h/a2.txt", 2'u32)
  expectLinkCount(owner, "/h/d.txt", 2'u32)
  checkReadPath(owner, "/h/a2.txt", "beta")
  checkReadPath(owner, "/h/d.txt", "beta")

  let usedBeforeLast = fs2Audit().usedBlocks
  if openLit(owner, "/h/a2.txt", FsOpenReadWriteAccess, fd) != fsOk:
    fail("open before last unlink failed")
  if unlinkLit(owner, "/h/a2.txt") != fsOk or
      unlinkLit(owner, "/h/d.txt") != fsOk:
    fail("last path unlink failed")
  expectMissing(owner, "/h/a2.txt")
  expectMissing(owner, "/h/d.txt")
  if fs2Audit().usedBlocks != usedBeforeLast:
    fail("data freed while descriptor open")
  var readBuf: array[8, uint8]
  var got = 0'u64
  if fsSeekForTask(owner, fd, 0'i64, 0'u64, newOff) != fsOk or
      fsReadForTask(owner, fd, addr readBuf[0], 4'u64, got) != fsOk or
      got != 4'u64 or readBuf[0] != uint8(ord('b')):
    fail("unlinked alias data unavailable through fd")
  if writeLit(owner, fd, "!") != fsOk or
      fsCloseForTask(owner, fd) != fsOk:
    fail("write/close last unlinked alias failed")
  if fs2Audit().usedBlocks != usedBeforeLast - 1'u64:
    fail("last descriptor close did not free extent")

  # Unlink the canonical name while an alias and an open fd survive.
  if writeNewLit(owner, "/h/canon.txt", "canon") != fsOk or
      linkLit(owner, "/h/canon.txt", "/h/alias.txt") != fsOk:
    fail("alias-with-open setup failed")
  if openLit(owner, "/h/alias.txt", FsOpenReadWriteAccess, fd) != fsOk:
    fail("open alias before canonical unlink failed")
  if unlinkLit(owner, "/h/canon.txt") != fsOk:
    fail("unlink canonical with alias failed")
  expectMissing(owner, "/h/canon.txt")
  expectLinkCount(owner, "/h/alias.txt", 1'u32)
  checkReadPath(owner, "/h/alias.txt", "canon")
  if fsSeekForTask(owner, fd, 0'i64, 2'u64, newOff) != fsOk or
      newOff != 5'u64 or writeLit(owner, fd, "!") != fsOk or
      fsCloseForTask(owner, fd) != fsOk:
    fail("append through descriptor after canonical unlink failed")
  checkReadPath(owner, "/h/alias.txt", "canon!")
  let usedBeforeFinal = fs2Audit().usedBlocks
  if unlinkLit(owner, "/h/alias.txt") != fsOk:
    fail("unlink final alias failed")
  if fs2Audit().usedBlocks != usedBeforeFinal - 1'u64:
    fail("final alias unlink did not free extent")

  # Rename over an alias decrements only the replaced canonical's link count.
  if writeNewLit(owner, "/h/f1", "one") != fsOk or
      linkLit(owner, "/h/f1", "/h/l1") != fsOk or
      writeNewLit(owner, "/h/f2", "two") != fsOk:
    fail("replace-alias setup failed")
  if renameLit(owner, "/h/f2", "/h/l1") != fsOk:
    fail("rename over alias failed")
  expectMissing(owner, "/h/f2")
  expectLinkCount(owner, "/h/f1", 1'u32)
  expectLinkCount(owner, "/h/l1", 1'u32)
  checkReadPath(owner, "/h/f1", "one")
  checkReadPath(owner, "/h/l1", "two")
  if unlinkLit(owner, "/h/f1") != fsOk or
      unlinkLit(owner, "/h/l1") != fsOk:
    fail("replace-alias cleanup failed")

  # Directory rename rewrites alias paths and preserves shared data.
  if mkdirLit(owner, "/hd") != fsOk or
      writeNewLit(owner, "/hd/x", "xdata") != fsOk or
      linkLit(owner, "/hd/x", "/hd/y") != fsOk or
      renameLit(owner, "/hd", "/hd2") != fsOk:
    fail("directory hardlink rename setup failed")
  expectMissing(owner, "/hd")
  checkReadPath(owner, "/hd2/x", "xdata")
  checkReadPath(owner, "/hd2/y", "xdata")
  expectLinkCount(owner, "/hd2/x", 2'u32)
  readDirCheck(owner, "/hd2", [(1'u64, "x"), (1'u64, "y")])
  if unlinkLit(owner, "/hd2/x") != fsOk or
      unlinkLit(owner, "/hd2/y") != fsOk or
      rmdirLit(owner, "/hd2") != fsOk:
    fail("directory hardlink cleanup failed")

  # A symlink source follows to the regular file target before linking.
  if writeNewLit(owner, "/h/real.txt", "real") != fsOk or
      symlinkLit(owner, "real.txt", "/h/sym") != fsOk or
      linkLit(owner, "/h/sym", "/h/symlinkhard") != fsOk:
    fail("symlink-source hardlink setup failed")
  expectResolve(owner, "/h/symlinkhard", 4'u64)
  expectLstat(owner, "/h/symlinkhard", fkFile, 4'u64)
  checkReadPath(owner, "/h/symlinkhard", "real")
  expectLinkCount(owner, "/h/real.txt", 2'u32)
  if unlinkLit(owner, "/h/symlinkhard") != fsOk:
    fail("unlink symlink-source alias failed")
  expectLinkCount(owner, "/h/real.txt", 1'u32)
  if unlinkLit(owner, "/h/sym") != fsOk or
      unlinkLit(owner, "/h/real.txt") != fsOk:
    fail("symlink-source cleanup failed")

proc testErrors(owner: TaskId) =
  if writeNewLit(owner, "/h/errfile", "err") != fsOk or
      writeNewLit(owner, "/h/exist", "e") != fsOk:
    fail("error fixture setup failed")
  if linkLit(owner, "/missing", "/h/x") != fsNotFound:
    fail("missing source not ENOENT")
  if linkLit(owner, "/h/errfile", "/missing/x") != fsNotFound:
    fail("missing destination parent not ENOENT")
  if linkLit(owner, "/", "/h/rootlink") != fsPermission:
    fail("root source not EPERM")
  if linkLit(owner, "/h", "/h/dirlink") != fsPermission:
    fail("directory source not EPERM")
  if linkLit(owner, "/data/hello.txt", "/h/ro") != fsReadOnly:
    fail("archive source not EROFS")
  if linkLit(owner, "/h/errfile", "/h/errfile") != fsExists:
    fail("same-path hardlink not EEXIST")
  if linkLit(owner, "/h/errfile", "/h/exist") != fsExists:
    fail("existing destination not EEXIST")
  if linkLit(owner, "/h/errfile", "/h/errfile/child") != fsNotDir:
    fail("file parent destination not ENOTDIR")
  if symlinkLit(owner, "missing", "/h/dsym") != fsOk:
    fail("dangling symlink setup failed")
  if linkLit(owner, "/h/dsym", "/h/dhard") != fsNotFound:
    fail("dangling symlink source not ENOENT")
  if linkLit(owner, "/h/errfile", "/h/dsym") != fsExists:
    fail("existing symlink destination not EEXIST")

  var oldBuf: array[160, uint8]
  let oldLen = litBuf(oldBuf, "/h/errfile")
  var longBuf: array[48, uint8]
  longBuf[0] = uint8(ord('/'))
  longBuf[1] = uint8(ord('h'))
  longBuf[2] = uint8(ord('/'))
  var lp = 3
  for i in 0 ..< 38:
    longBuf[lp] = uint8(ord('q'))
    inc lp
  if fsLinkForTask(owner, addr oldBuf[0], oldLen,
      addr longBuf[0], uint64(lp)) != fsNameTooLong:
    fail("oversized destination not ENAMETOOLONG")

  if unlinkLit(owner, "/h/errfile") != fsOk or
      unlinkLit(owner, "/h/exist") != fsOk or
      unlinkLit(owner, "/h/dsym") != fsOk or
      rmdirLit(owner, "/h") != fsOk:
    fail("error fixture cleanup failed")

proc spawnHardlinkprobe() =
  if not userModeInitialized():
    fail("user mode not initialized")
  let framesBefore = freeFrameCount()
  let userBefore = userAuditSnapshot()
  var spawnErr = 0'u64
  let id = spawnInitProcess("/bin/hardlinkprobe", spawnErr)
  if id == 0'u32:
    fail("could not spawn /bin/hardlinkprobe")
  var spins = 0
  var status = 0'u64
  while taskState(id) != tsDone:
    taskYield()
    inc spins
    if spins > 2_000_000:
      fail("hardlinkprobe did not finish")
  if not taskReap(id, status):
    fail("could not reap hardlinkprobe")
  let userAfter = userAuditSnapshot()
  if status != 0'u64:
    fail("hardlinkprobe exit status mismatch")
  if userAfter.links != userBefore.links + 3'u64:
    fail("hardlinkprobe link audit mismatch")
  if userAfter.badUserCopies != userBefore.badUserCopies + 2'u64:
    fail("hardlinkprobe EFAULT copy audit mismatch")
  if userAfter.userFaults != userBefore.userFaults:
    fail("hardlinkprobe faulted")
  if taskCount() != 1:
    fail("task table not clean after hardlinkprobe")
  if freeFrameCount() != framesBefore:
    fail("hardlinkprobe leaked frames")
  if fsOpenHandleCount() != 0:
    fail("hardlinkprobe leaked descriptors")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after hardlinkprobe")
  if tssRsp0() != 0'u64:
    fail("TSS rsp0 not cleared after hardlinkprobe")

proc phase1() =
  let owner = TaskId(0)
  fsResetCwdForTask(owner)
  if fs2Audit().liveEntries != 0:
    fail("disk not blank at phase1 start")
  testCapacity(owner)
  testHardlinkLifecycle(owner)
  testErrors(owner)
  spawnHardlinkprobe()

  if mkdirLit(owner, "/persist") != fsOk or
      writeNewLit(owner, "/persist/file.txt", "persisted") != fsOk or
      linkLit(owner, "/persist/file.txt", "/persist/hard") != fsOk or
      writeNewLit(owner, "/persist/gone.txt", "orphan") != fsOk or
      linkLit(owner, "/persist/gone.txt", "/persist/gonehard") != fsOk or
      unlinkLit(owner, "/persist/gone.txt") != fsOk:
    fail("persistent hardlink setup failed")
  expectMissing(owner, "/persist/gone.txt")
  checkReadPath(owner, "/persist/file.txt", "persisted")
  checkReadPath(owner, "/persist/hard", "persisted")
  checkReadPath(owner, "/persist/gonehard", "orphan")
  expectLinkCount(owner, "/persist/file.txt", 2'u32)
  expectLinkCount(owner, "/persist/gonehard", 1'u32)

  let audit = fs2Audit()
  if audit.liveEntries != 4:
    fail("phase1 live entry count mismatch")
  if audit.usedBlocks != 2'u64:
    fail("phase1 used block count mismatch")
  if audit.hardlinks == 0'u64:
    fail("phase1 hardlink audit did not advance")
  if fsOpenHandleCount() != 0:
    fail("phase1 leaked descriptors")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after phase1")
  discard serial.writeString("HARDLINK: phase1 links=")
  writeU64(audit.hardlinks)
  discard serial.writeString(" live=4 blocks=")
  writeU64(audit.usedBlocks)
  discard serial.writeString("\n")
  discard serial.writeString("KATANA: HARDLINK PHASE1 OK\n")
  katanaHalt()

proc phase2() =
  let owner = TaskId(0)
  fsResetCwdForTask(owner)
  expectMissing(owner, "/persist/gone.txt")
  checkReadPath(owner, "/persist/file.txt", "persisted")
  checkReadPath(owner, "/persist/hard", "persisted")
  expectResolve(owner, "/persist/file.txt", 9'u64)
  expectResolve(owner, "/persist/hard", 9'u64)
  expectLinkCount(owner, "/persist/file.txt", 2'u32)
  expectLinkCount(owner, "/persist/hard", 2'u32)
  checkReadPath(owner, "/persist/gonehard", "orphan")
  expectResolve(owner, "/persist/gonehard", 6'u64)
  expectLinkCount(owner, "/persist/gonehard", 1'u32)

  # Post-remount mutation of an alias whose canonical name is already gone.
  if linkLit(owner, "/persist/gonehard", "/persist/gonehard2") != fsOk:
    fail("post-remount link to unlinked canonical failed")
  expectLinkCount(owner, "/persist/gonehard2", 2'u32)
  checkReadPath(owner, "/persist/gonehard2", "orphan")
  if renameLit(owner, "/persist/hard", "/persist/renamed") != fsOk:
    fail("post-remount alias rename failed")
  expectMissing(owner, "/persist/hard")
  checkReadPath(owner, "/persist/renamed", "persisted")
  if renameLit(owner, "/persist/renamed", "/persist/hard") != fsOk:
    fail("post-remount alias rename back failed")
  if unlinkLit(owner, "/persist/gonehard2") != fsOk:
    fail("post-remount extra alias cleanup failed")
  expectLinkCount(owner, "/persist/gonehard", 1'u32)

  let audit = fs2Audit()
  if audit.liveEntries != 4:
    fail("phase2 live entry count mismatch")
  if audit.usedBlocks != 2'u64:
    fail("phase2 used block count mismatch")
  if fsOpenHandleCount() != 0:
    fail("phase2 leaked descriptors")
  discard serial.writeString("HARDLINK: phase2 links=")
  writeU64(audit.hardlinks)
  discard serial.writeString(" live=4 blocks=")
  writeU64(audit.usedBlocks)
  discard serial.writeString("\n")
  discard serial.writeString("KATANA: HARDLINK OK\n")
  katanaHalt()

proc hardlinkTestVariant*(): int =
  when KatanaHardlinkTest >= 0:
    KatanaHardlinkTest
  else:
    -1

proc runHardlinkTest*(which: int) =
  if which != 1:
    fail("bad hardlink test variant")
  let mountErr = fsMountWritable()
  if mountErr != fsOk:
    fail("writable mount failed")
  if not fs2Mounted():
    fail("KATFS2 not mounted")
  var node = -999
  if resolveLit(TaskId(0), "/persist", node) == fsOk:
    phase2()
  else:
    phase1()
