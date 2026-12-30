## Symbolic-link and bounded path-resolution self-test. Boot 1 exercises
## KATFS2 symlink storage, relative/absolute/intermediate/dangling/loop links,
## `..` expansion order, final follow/no-follow rules, cwd canonicalization,
## the ring-3 syscall probe, and leaves persisted links. Boot 2 remounts and
## verifies persistence plus post-remount chained links.

import ./memory
import ./exceptions
import ./fs
import ./fs2
import ./usermode
import ./tasks
import ./serial

const
  KatanaSymlinkTest {.intdefine.} = -1

var
  dentBuf: array[MaxDirBatch * DirEntrySize, uint8]

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: SYMLINK FAIL: ")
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

proc symlinkLit(owner: TaskId, target, linkPath: static string): FsError =
  var t: array[160, uint8]
  var l: array[160, uint8]
  let tn = litBuf(t, target)
  let ln = litBuf(l, linkPath)
  fsSymlinkForTask(owner, addr t[0], tn, addr l[0], ln)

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

proc expectResolve(owner: TaskId, s: static string, expectedKind: FsKind,
    expectedSize: uint64) =
  var node = -999
  if resolveLit(owner, s, node) != fsOk:
    fail("resolve failed")
  var st: FsStat
  if fsNodeStat(node, st) != fsOk or st.kind != expectedKind or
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

proc expectReadlink(owner: TaskId, s: static string, expected: static string) =
  var p: array[160, uint8]
  let pn = litBuf(p, s)
  var buf: array[160, uint8]
  var got = 0'u64
  if fsReadlinkForTask(owner, addr p[0], pn, addr buf[0], 160'u64,
      got) != fsOk:
    fail("readlink failed")
  if got != uint64(expected.len):
    fail("readlink length mismatch")
  for i in 0 ..< expected.len:
    if buf[i] != uint8(ord(expected[i])):
      fail("readlink content mismatch")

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

proc spawnLinkprobe() =
  if not userModeInitialized():
    fail("user mode not initialized")
  let framesBefore = freeFrameCount()
  let userBefore = userAuditSnapshot()
  var spawnErr = 0'u64
  let id = spawnInitProcess("/bin/linkprobe", spawnErr)
  if id == 0'u32:
    fail("could not spawn /bin/linkprobe")
  var spins = 0
  var status = 0'u64
  while taskState(id) != tsDone:
    taskYield()
    inc spins
    if spins > 2_000_000:
      fail("linkprobe did not finish")
  if not taskReap(id, status):
    fail("could not reap linkprobe")
  let userAfter = userAuditSnapshot()
  if status != 0'u64:
    fail("linkprobe exit status mismatch")
  if userAfter.symlinks != userBefore.symlinks + 8'u64:
    fail("linkprobe symlink audit mismatch")
  if userAfter.readlinks != userBefore.readlinks + 3'u64:
    fail("linkprobe readlink audit mismatch")
  if userAfter.lstats != userBefore.lstats + 4'u64:
    fail("linkprobe lstat audit mismatch")
  if userAfter.badUserCopies != userBefore.badUserCopies + 3'u64:
    fail("linkprobe EFAULT copy audit mismatch")
  if userAfter.userFaults != userBefore.userFaults:
    fail("linkprobe faulted")
  if taskCount() != 1:
    fail("task table not clean after linkprobe")
  if freeFrameCount() != framesBefore:
    fail("linkprobe leaked frames")
  if fsOpenHandleCount() != 0:
    fail("linkprobe leaked descriptors")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after linkprobe")
  if tssRsp0() != 0'u64:
    fail("TSS rsp0 not cleared after linkprobe")

proc testSymlinks() =
  let owner = TaskId(0)
  fsResetCwdForTask(owner)

  if mkdirLit(owner, "/t") != fsOk or mkdirLit(owner, "/t/sub") != fsOk or
      writeNewLit(owner, "/t/target.txt", "target") != fsOk:
    fail("symlink fixture setup failed")
  if symlinkLit(owner, "target.txt", "/t/rel") != fsOk:
    fail("relative symlink create failed")
  let symlinkBefore = fs2Audit().symlinks
  if symlinkLit(owner, "target.txt", "/t/rel2") != fsOk:
    fail("second symlink create failed")
  if fs2Audit().symlinks != symlinkBefore + 1'u64:
    fail("fs2 symlink audit mismatch")

  expectReadlink(owner, "/t/rel", "target.txt")
  expectLstat(owner, "/t/rel", fkSymlink, 10'u64)
  expectResolve(owner, "/t/rel", fkFile, 6'u64)
  checkReadPath(owner, "/t/rel", "target")

  # Readlink respects the caller's buffer bound.
  var pbuf: array[160, uint8]
  let pln = litBuf(pbuf, "/t/rel")
  var lbuf: array[160, uint8]
  var got = 0'u64
  if fsReadlinkForTask(owner, addr pbuf[0], pln, addr lbuf[0], 4'u64,
      got) != fsOk or got != 4'u64 or lbuf[0] != uint8(ord('t')) or
      lbuf[3] != uint8(ord('g')):
    fail("bounded readlink truncation mismatch")

  # Absolute symlink and intermediate directory symlink.
  if symlinkLit(owner, "/t/target.txt", "/abs") != fsOk or
      symlinkLit(owner, "/t", "/dirlink") != fsOk:
    fail("absolute/dir symlink create failed")
  expectReadlink(owner, "/abs", "/t/target.txt")
  expectLstat(owner, "/abs", fkSymlink, 13'u64)
  checkReadPath(owner, "/abs", "target")
  checkReadPath(owner, "/dirlink/target.txt", "target")
  var fd = 0
  if openLit(owner, "/dirlink/created.txt",
      FsOpenWriteAccess or FsOpenCreate or FsOpenTruncate, fd) != fsOk or
      writeLit(owner, fd, "via-link") != fsOk or
      fsCloseForTask(owner, fd) != fsOk:
    fail("create through dir symlink failed")
  checkReadPath(owner, "/t/created.txt", "via-link")
  if mkdirLit(owner, "/dirlink/newdir") != fsOk:
    fail("mkdir through dir symlink failed")
  expectResolve(owner, "/t/newdir", fkDir, 0'u64)
  if rmdirLit(owner, "/dirlink/newdir") != fsOk:
    fail("rmdir through dir symlink failed")
  expectMissing(owner, "/t/newdir")

  # Chained links and dangling link create-through.
  if symlinkLit(owner, "/t/rel", "/chain2") != fsOk:
    fail("chained symlink create failed")
  checkReadPath(owner, "/chain2", "target")
  expectReadlink(owner, "/chain2", "/t/rel")
  if symlinkLit(owner, "/dangling_target", "/dangling") != fsOk:
    fail("dangling symlink create failed")
  expectLstat(owner, "/dangling", fkSymlink, 16'u64)
  expectReadlink(owner, "/dangling", "/dangling_target")
  expectMissing(owner, "/dangling_target")
  if openLit(owner, "/dangling", FsOpenReadWriteAccess, fd) != fsNotFound:
    fail("follow dangling read open not ENOENT")
  if openLit(owner, "/dangling",
      FsOpenWriteAccess or FsOpenCreate or FsOpenTruncate, fd) != fsOk or
      writeLit(owner, fd, "made") != fsOk or
      fsCloseForTask(owner, fd) != fsOk:
    fail("create through dangling symlink failed")
  checkReadPath(owner, "/dangling_target", "made")
  checkReadPath(owner, "/dangling", "made")
  expectLstat(owner, "/dangling", fkSymlink, 16'u64)

  # Loops: no-follow operations work, follow returns ELOOP.
  if symlinkLit(owner, "/loopB", "/loopA") != fsOk or
      symlinkLit(owner, "/loopA", "/loopB") != fsOk or
      symlinkLit(owner, "/self", "/self") != fsOk:
    fail("loop symlink create failed")
  expectLstat(owner, "/loopA", fkSymlink, 6'u64)
  expectReadlink(owner, "/loopA", "/loopB")
  var node = -999
  if resolveLit(owner, "/loopA", node) != fsLoop:
    fail("one-hop loop follow not ELOOP")
  if resolveLit(owner, "/self", node) != fsLoop:
    fail("self loop follow not ELOOP")
  if openLit(owner, "/loopA", 0'u64, fd) != fsLoop:
    fail("loop open not ELOOP")
  if openLit(owner, "/loopA",
      FsOpenWriteAccess or FsOpenCreate or FsOpenTruncate, fd) != fsLoop:
    fail("loop create open not ELOOP")

  # `..` is resolved after the symlink target, not collapsed lexically.
  if mkdirLit(owner, "/a") != fsOk or mkdirLit(owner, "/a/b") != fsOk or
      writeNewLit(owner, "/a/target.txt", "A") != fsOk or
      writeNewLit(owner, "/target.txt", "ROOT") != fsOk or
      symlinkLit(owner, "/a/b", "/x") != fsOk:
    fail("dotdot fixture setup failed")
  checkReadPath(owner, "/x/../target.txt", "A")
  if chdirLit(owner, "/x") != fsOk:
    fail("chdir through symlink failed")
  expectCwdLit(owner, "/a/b")
  if chdirLit(owner, "..") != fsOk:
    fail("chdir dotdot after symlink failed")
  expectCwdLit(owner, "/a")
  if chdirLit(owner, "/") != fsOk:
    fail("chdir root failed")

  # Final no-follow rules for unlink/rename/rmdir and type replacement.
  if symlinkLit(owner, "target.txt", "/t/unlink_me") != fsOk:
    fail("unlink symlink create failed")
  if unlinkLit(owner, "/t/unlink_me") != fsOk:
    fail("unlink symlink failed")
  expectMissing(owner, "/t/unlink_me")
  checkReadPath(owner, "/t/target.txt", "target")
  if symlinkLit(owner, "target.txt", "/t/oldlink") != fsOk or
      renameLit(owner, "/t/oldlink", "/t/newlink") != fsOk:
    fail("rename symlink failed")
  expectMissing(owner, "/t/oldlink")
  expectReadlink(owner, "/t/newlink", "target.txt")
  expectLstat(owner, "/t/newlink", fkSymlink, 10'u64)
  if rmdirLit(owner, "/t/newlink") != fsNotDir:
    fail("rmdir symlink not ENOTDIR")

  if mkdirLit(owner, "/o") != fsOk or
      writeNewLit(owner, "/o/real.txt", "real") != fsOk or
      symlinkLit(owner, "/t/target.txt", "/t/over") != fsOk:
    fail("replacement fixture setup failed")
  if renameLit(owner, "/o/real.txt", "/t/over") != fsOk:
    fail("file over symlink rename failed")
  checkReadPath(owner, "/t/over", "real")
  expectResolve(owner, "/t/over", fkFile, 4'u64)
  checkReadPath(owner, "/t/target.txt", "target")
  if symlinkLit(owner, "target.txt", "/t/overlink") != fsOk or
      renameLit(owner, "/t/overlink", "/t/over") != fsOk:
    fail("symlink over file rename failed")
  expectReadlink(owner, "/t/over", "target.txt")
  checkReadPath(owner, "/t/over", "target")
  expectLstat(owner, "/t/over", fkSymlink, 10'u64)
  if mkdirLit(owner, "/d1") != fsOk or
      renameLit(owner, "/d1", "/t/over") != fsNotDir:
    fail("dir over symlink rename not ENOTDIR")

  # Directory rename rewrites symlink child paths; description kind is 3.
  if mkdirLit(owner, "/mvdir") != fsOk or
      writeNewLit(owner, "/mvdir/target.txt", "mv") != fsOk or
      symlinkLit(owner, "target.txt", "/mvdir/link") != fsOk or
      renameLit(owner, "/mvdir", "/mvdir2") != fsOk:
    fail("directory symlink rename failed")
  expectReadlink(owner, "/mvdir2/link", "target.txt")
  checkReadPath(owner, "/mvdir2/link", "mv")
  if mkdirLit(owner, "/ld") != fsOk or
      writeNewLit(owner, "/ld/f", "f") != fsOk or
      symlinkLit(owner, "f", "/ld/s") != fsOk:
    fail("dirent symlink setup failed")
  readDirCheck(owner, "/ld", [(1'u64, "f"), (3'u64, "s")])

  # Error and target-length boundaries.
  if symlinkLit(owner, "target.txt", "/t/rel") != fsExists:
    fail("symlink existing not EEXIST")
  var emptyTarget: array[160, uint8]
  var linkName: array[160, uint8]
  let lnn = litBuf(linkName, "/longlink")
  if fsSymlinkForTask(owner, addr emptyTarget[0], 0'u64,
      addr linkName[0], lnn) != fsBadArgument:
    fail("empty symlink target not EINVAL")
  var longTarget: array[160, uint8]
  for i in 0 ..< 128:
    longTarget[i] = uint8(ord('a'))
  if fsSymlinkForTask(owner, addr longTarget[0], 128'u64,
      addr linkName[0], lnn) != fsNameTooLong:
    fail("oversized symlink target not ENAMETOOLONG")
  for i in 0 ..< 127:
    longTarget[i] = uint8(ord('a'))
  if fsSymlinkForTask(owner, addr longTarget[0], 127'u64,
      addr linkName[0], lnn) != fsOk:
    fail("max-length symlink target rejected")
  expectLstat(owner, "/longlink", fkSymlink, 127'u64)
  var p2: array[160, uint8]
  let p2n = litBuf(p2, "/t/target.txt")
  if fsReadlinkForTask(owner, addr p2[0], p2n, addr lbuf[0], 160'u64,
      got) != fsBadArgument:
    fail("readlink non-symlink not EINVAL")
  expectLstat(owner, "/data/hello.txt", fkFile, 17'u64)
  var aPath: array[160, uint8]
  let aPathLen = litBuf(aPath, "/data/hello.txt")
  if fsReadlinkForTask(owner, addr aPath[0], aPathLen, addr lbuf[0],
      160'u64, got) != fsBadArgument:
    fail("archive readlink not EINVAL")

  # Clean up all non-persistent fixtures.
  if unlinkLit(owner, "/abs") != fsOk or
      unlinkLit(owner, "/dirlink") != fsOk or
      unlinkLit(owner, "/dangling") != fsOk or
      unlinkLit(owner, "/dangling_target") != fsOk or
      unlinkLit(owner, "/loopA") != fsOk or
      unlinkLit(owner, "/loopB") != fsOk or
      unlinkLit(owner, "/self") != fsOk or
      unlinkLit(owner, "/chain2") != fsOk or
      unlinkLit(owner, "/x") != fsOk or
      unlinkLit(owner, "/target.txt") != fsOk or
      unlinkLit(owner, "/longlink") != fsOk or
      unlinkLit(owner, "/a/target.txt") != fsOk or
      unlinkLit(owner, "/t/rel") != fsOk or
      unlinkLit(owner, "/t/rel2") != fsOk or
      unlinkLit(owner, "/t/created.txt") != fsOk or
      unlinkLit(owner, "/t/newlink") != fsOk or
      unlinkLit(owner, "/t/over") != fsOk or
      unlinkLit(owner, "/t/target.txt") != fsOk:
    fail("cleanup file/link failed")
  if chdirLit(owner, "/") != fsOk:
    fail("chdir root before cleanup failed")
  if rmdirLit(owner, "/a/b") != fsOk or
      rmdirLit(owner, "/a") != fsOk or
      rmdirLit(owner, "/t/sub") != fsOk or
      rmdirLit(owner, "/t") != fsOk or
      rmdirLit(owner, "/o") != fsOk or
      rmdirLit(owner, "/d1") != fsOk:
    fail("cleanup dir failed")
  if unlinkLit(owner, "/mvdir2/link") != fsOk or
      unlinkLit(owner, "/mvdir2/target.txt") != fsOk or
      rmdirLit(owner, "/mvdir2") != fsOk:
    fail("cleanup renamed mvdir failed")
  if unlinkLit(owner, "/ld/s") != fsOk or unlinkLit(owner, "/ld/f") != fsOk or
      rmdirLit(owner, "/ld") != fsOk:
    fail("cleanup ld failed")

  # Ring-3 syscall probe runs on a clean table so its own entries fit.
  spawnLinkprobe()

  # Persistent state for phase2/host checks.
  if mkdirLit(owner, "/persist") != fsOk or
      writeNewLit(owner, "/persist/file.txt", "persisted") != fsOk or
      symlinkLit(owner, "file.txt", "/persist/link") != fsOk:
    fail("persist symlink setup failed")
  expectReadlink(owner, "/persist/link", "file.txt")
  checkReadPath(owner, "/persist/link", "persisted")

  let audit = fs2Audit()
  if audit.liveEntries != 3:
    fail("phase1 live entry count mismatch")
  if audit.usedBlocks != 2'u64:
    fail("phase1 used block count mismatch")
  if audit.symlinks == 0'u64:
    fail("phase1 symlink audit did not advance")
  if fsOpenHandleCount() != 0:
    fail("phase1 leaked descriptors")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after phase1")
  discard serial.writeString("SYMLINK: phase1 links=")
  writeU64(audit.symlinks)
  discard serial.writeString(" live=3\n")
  discard serial.writeString("KATANA: SYMLINK PHASE1 OK\n")
  katanaHalt()

proc phase2() =
  let owner = TaskId(0)
  fsResetCwdForTask(owner)
  expectReadlink(owner, "/persist/link", "file.txt")
  expectLstat(owner, "/persist/link", fkSymlink, 8'u64)
  expectResolve(owner, "/persist/link", fkFile, 9'u64)
  checkReadPath(owner, "/persist/link", "persisted")

  # Post-remount chained link, then remove it to keep final disk state fixed.
  if symlinkLit(owner, "link", "/persist/link2") != fsOk:
    fail("post-remount symlink create failed")
  expectReadlink(owner, "/persist/link2", "link")
  checkReadPath(owner, "/persist/link2", "persisted")
  if unlinkLit(owner, "/persist/link2") != fsOk:
    fail("post-remount unlink link failed")
  expectMissing(owner, "/persist/link2")

  let audit = fs2Audit()
  if audit.liveEntries != 3:
    fail("phase2 live entry count mismatch")
  if audit.usedBlocks != 2'u64:
    fail("phase2 used block count mismatch")
  discard serial.writeString("SYMLINK: phase2 links=")
  writeU64(audit.symlinks)
  discard serial.writeString(" live=3\n")
  discard serial.writeString("KATANA: SYMLINK OK\n")
  katanaHalt()

proc linkTestVariant*(): int =
  when KatanaSymlinkTest >= 0:
    KatanaSymlinkTest
  else:
    -1

proc runLinkTest*(which: int) =
  if which != 1:
    fail("bad symlink test variant")
  let mountErr = fsMountWritable()
  if mountErr != fsOk:
    fail("writable mount failed")
  if not fs2Mounted():
    fail("KATFS2 not mounted")
  var node = -999
  if resolveLit(TaskId(0), "/persist", node) == fsOk:
    phase2()
  else:
    testSymlinks()
