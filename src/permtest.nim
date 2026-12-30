## Permissions, ownership, and timestamp self-test. Boot 1 exercises KATFS2
## metadata validation, owner/group/other permission checks, credentials,
## chmod/chown/utime, timestamp mutation rules, hardlink metadata sharing, the
## ring-3 probe, and leaves persisted metadata; boot 2 remounts and verifies
## the exact mode/owner/times and post-remount mutation.

import ./memory
import ./exceptions
import ./fs
import ./fs2
import ./usermode
import ./tasks
import ./serial

const
  KatanaPermTest {.intdefine.} = -1
  NonRootId = TaskId(5)

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: PERM FAIL: ")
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

proc chdirLit(owner: TaskId, s: static string): FsError =
  var buf: array[160, uint8]
  let n = litBuf(buf, s)
  fsChdirForTask(owner, addr buf[0], n)

proc chmodLit(owner: TaskId, s: static string, mode: uint64): FsError =
  var buf: array[160, uint8]
  let n = litBuf(buf, s)
  fsChmodForTask(owner, addr buf[0], n, mode)

proc chownLit(owner: TaskId, s: static string, uid, gid: uint64): FsError =
  var buf: array[160, uint8]
  let n = litBuf(buf, s)
  fsChownForTask(owner, addr buf[0], n, uid, gid)

proc utimeLit(owner: TaskId, s: static string, haveTimes: bool,
    atime, mtime: uint64): FsError =
  var buf: array[160, uint8]
  let n = litBuf(buf, s)
  fsUtimeForTask(owner, addr buf[0], n, haveTimes, atime, mtime)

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

proc statLit(owner: TaskId, s: static string, st: var FsStat): FsError =
  var node = -999
  let rerr = resolveLit(owner, s, node)
  if rerr != fsOk:
    return rerr
  fsNodeStat(node, st)

proc lstatLit(owner: TaskId, s: static string, st: var FsStat): FsError =
  var buf: array[160, uint8]
  let n = litBuf(buf, s)
  fsLstatForTask(owner, addr buf[0], n, st)

proc expectStatFields(owner: TaskId, s: static string, st: var FsStat,
    mode, uid, gid: uint32, size: uint64) =
  if statLit(owner, s, st) != fsOk:
    fail("stat path failed")
  if st.mode != mode or st.uid != uid or st.gid != gid or st.size != size:
    fail("stat metadata mismatch")

proc expectDenied(err: FsError, label: string) =
  if err != fsPermission:
    fail(label)

proc testCredentials() =
  taskSetCredentialsForTest(NonRootId, 1000'u32, 100'u32)
  if taskUid(TaskId(0)) != 0'u32 or taskGid(TaskId(0)) != 0'u32:
    fail("root credentials not default")
  if taskUid(NonRootId) != 1000'u32 or taskGid(NonRootId) != 100'u32:
    fail("test credentials not seeded")

proc testPermissionMatrix() =
  let root = TaskId(0)
  let user = NonRootId
  if mkdirLit(root, "/p") != fsOk or
      mkdirLit(root, "/p/w") != fsOk or
      mkdirLit(root, "/p/r") != fsOk or
      mkdirLit(root, "/p/lock") != fsOk:
    fail("permission fixture mkdir failed")
  if chmodLit(root, "/p/w", 0o777) != fsOk or
      chmodLit(root, "/p/r", 0o555) != fsOk or
      chmodLit(root, "/p/lock", 0o700) != fsOk:
    fail("permission fixture chmod failed")
  if writeNewLit(root, "/p/w/own", "abcdef") != fsOk or
      chownLit(root, "/p/w/own", 1000'u64, 100'u64) != fsOk or
      chmodLit(root, "/p/w/own", 0o640) != fsOk:
    fail("owner-class fixture failed")
  if writeNewLit(root, "/p/w/grp", "grp") != fsOk or
      chownLit(root, "/p/w/grp", 2000'u64, 100'u64) != fsOk or
      chmodLit(root, "/p/w/grp", 0o640) != fsOk:
    fail("group-class fixture failed")
  if writeNewLit(root, "/p/w/oth", "oth") != fsOk or
      chownLit(root, "/p/w/oth", 2000'u64, 200'u64) != fsOk or
      chmodLit(root, "/p/w/oth", 0o644) != fsOk:
    fail("other-class fixture failed")
  if writeNewLit(root, "/p/w/none", "none") != fsOk or
      chownLit(root, "/p/w/none", 2000'u64, 200'u64) != fsOk or
      chmodLit(root, "/p/w/none", 0o600) != fsOk:
    fail("no-access fixture failed")
  if writeNewLit(root, "/p/w/wo", "wo") != fsOk or
      chownLit(root, "/p/w/wo", 1000'u64, 100'u64) != fsOk or
      chmodLit(root, "/p/w/wo", 0o200) != fsOk:
    fail("write-only fixture failed")
  if writeNewLit(root, "/p/r/f", "ro") != fsOk or
      writeNewLit(root, "/p/lock/f", "lock") != fsOk:
    fail("directory fixtures failed")

  # Owner/group/other class selection and r/w checks.
  var fd = 0
  if openLit(user, "/p/w/own", 0'u64, fd) != fsOk:
    fail("owner read denied")
  discard fsCloseForTask(user, fd)
  if openLit(user, "/p/w/own", FsOpenWriteAccess, fd) != fsOk:
    fail("owner write denied")
  discard fsCloseForTask(user, fd)
  if openLit(user, "/p/w/grp", 0'u64, fd) != fsOk:
    fail("group read denied")
  discard fsCloseForTask(user, fd)
  expectDenied(openLit(user, "/p/w/grp", FsOpenWriteAccess, fd),
    "group write allowed")
  if openLit(user, "/p/w/oth", 0'u64, fd) != fsOk:
    fail("other read denied")
  discard fsCloseForTask(user, fd)
  expectDenied(openLit(user, "/p/w/oth", FsOpenWriteAccess, fd),
    "other write allowed")
  expectDenied(openLit(user, "/p/w/none", 0'u64, fd),
    "no-access read allowed")
  expectDenied(openLit(user, "/p/w/wo", 0'u64, fd),
    "write-only read allowed")
  if openLit(user, "/p/w/wo", FsOpenWriteAccess, fd) != fsOk:
    fail("write-only write denied")
  discard fsCloseForTask(user, fd)

  # Directory search/read/write semantics.
  if openLit(user, "/p/w", 0'u64, fd) != fsOk:
    fail("world dir read denied")
  discard fsCloseForTask(user, fd)
  expectDenied(openLit(user, "/p/lock", 0'u64, fd),
    "locked dir read allowed")
  var lockSt: FsStat
  if statLit(user, "/p/lock/f", lockSt) != fsPermission:
    fail("locked dir traversal allowed")
  expectDenied(mkdirLit(user, "/p/lock/new"), "locked dir mkdir allowed")
  expectDenied(chdirLit(user, "/p/lock"), "locked dir chdir allowed")
  if chdirLit(user, "/p/w") != fsOk:
    fail("world chdir denied")
  if chdirLit(user, "/") != fsOk:
    fail("root chdir denied")
  expectDenied(mkdirLit(user, "/p/r/sub"), "read-only dir mkdir allowed")
  expectDenied(mkdirLit(user, "/newroot"), "root mkdir allowed")
  expectDenied(unlinkLit(user, "/p/r/f"), "read-only dir unlink allowed")
  expectDenied(renameLit(user, "/p/w/own", "/p/r/moved"),
    "rename into read-only dir allowed")
  expectDenied(linkLit(user, "/p/w/own", "/p/r/hard"),
    "link into read-only dir allowed")
  expectDenied(symlinkLit(user, "target", "/p/r/sym"),
    "symlink into read-only dir allowed")

  # Create/mutate/cleanup in a writable directory as the non-root user.
  if openLit(user, "/p/w/new",
      FsOpenWriteAccess or FsOpenCreate or FsOpenTruncate, fd) != fsOk:
    fail("non-root create failed")
  if writeLit(user, fd, "newdata") != fsOk or
      fsCloseForTask(user, fd) != fsOk:
    fail("non-root write failed")
  var st: FsStat
  expectStatFields(root, "/p/w/new", st, 0o644'u32, 1000'u32, 100'u32, 7)
  if st.atime == 0'u64 or st.mtime == 0'u64 or st.ctime == 0'u64:
    fail("new file timestamps not initialized")
  if mkdirLit(user, "/p/w/sub") != fsOk or
      rmdirLit(user, "/p/w/sub") != fsOk:
    fail("non-root mkdir/rmdir failed")

  # chmod/chown/utime permission and value rules.
  expectDenied(chmodLit(user, "/p/w/grp", 0o600),
    "non-owner chmod allowed")
  expectDenied(chownLit(user, "/p/w/new", 0'u64, 0'u64),
    "non-root chown allowed")
  expectDenied(utimeLit(user, "/p/w/grp", true, 1'u64, 2'u64),
    "non-owner utime allowed")
  if chmodLit(root, "/p/w/own", 0o1000'u64) != fsBadArgument:
    fail("invalid mode accepted")
  if chmodLit(user, "/p/w/new", 0o600) != fsOk:
    fail("owner chmod failed")
  var stMode: FsStat
  expectStatFields(root, "/p/w/new", stMode, 0o600'u32, 1000'u32,
    100'u32, 7)
  if chownLit(root, "/p/w/new", 0xFFFFFFFF'u64, 300'u64) != fsOk:
    fail("chown keep sentinel failed")
  var stOwner: FsStat
  expectStatFields(root, "/p/w/new", stOwner, 0o600'u32, 1000'u32,
    300'u32, 7)
  if chownLit(root, "/p/w/new", 0'u64, 0'u64) != fsOk:
    fail("root chown failed")
  if chmodLit(user, "/p/w/new", 0o600) != fsPermission:
    fail("old owner chmod after chown allowed")
  if chownLit(root, "/p/w/new", 1000'u64, 100'u64) != fsOk:
    fail("chown restore failed")

  # utime exact values, write/truncate mtime/ctime updates, atime stability.
  if utimeLit(user, "/p/w/new", true, 1234'u64, 5678'u64) != fsOk:
    fail("owner utime failed")
  var stTimes: FsStat
  expectStatFields(root, "/p/w/new", stTimes, 0o600'u32, 1000'u32,
    100'u32, 7)
  if stTimes.atime != 1234'u64 or stTimes.mtime != 5678'u64 or
      stTimes.ctime == 0'u64:
    fail("utime values mismatch")
  let ctimeBeforeWrite = stTimes.ctime
  if openLit(user, "/p/w/new", FsOpenWriteAccess, fd) != fsOk:
    fail("open owned file for write failed")
  if writeLit(user, fd, "Z") != fsOk or
      fsCloseForTask(user, fd) != fsOk:
    fail("write timestamp update failed")
  var stWrite: FsStat
  expectStatFields(root, "/p/w/new", stWrite, 0o600'u32, 1000'u32,
    100'u32, 7)
  if stWrite.atime != 1234'u64 or stWrite.mtime <= 5678'u64 or
      stWrite.ctime <= ctimeBeforeWrite:
    fail("write did not update mtime/ctime only")
  let mtimeAfterWrite = stWrite.mtime
  if openLit(user, "/p/w/new", FsOpenWriteAccess or FsOpenTruncate,
      fd) != fsOk:
    fail("truncate owned file failed")
  if fsCloseForTask(user, fd) != fsOk:
    fail("close truncate failed")
  var stTrunc: FsStat
  expectStatFields(root, "/p/w/new", stTrunc, 0o600'u32, 1000'u32,
    100'u32, 0)
  if stTrunc.atime != 1234'u64 or stTrunc.mtime < mtimeAfterWrite:
    fail("truncate timestamp update mismatch")
  if utimeLit(user, "/p/w/new", false, 0'u64, 0'u64) != fsOk:
    fail("utime now failed")
  var stNow: FsStat
  expectStatFields(root, "/p/w/new", stNow, 0o600'u32, 1000'u32,
    100'u32, 0)
  if stNow.atime == 1234'u64 or stNow.mtime == 5678'u64:
    fail("utime now did not update times")

  # Root bypasses permission checks.
  if openLit(root, "/p/w/none", 0'u64, fd) != fsOk:
    fail("root read bypass failed")
  discard fsCloseForTask(root, fd)
  if openLit(root, "/p/w/none", FsOpenWriteAccess, fd) != fsOk:
    fail("root write bypass failed")
  discard fsCloseForTask(root, fd)
  if mkdirLit(root, "/p/r/sub") != fsOk or
      rmdirLit(root, "/p/r/sub") != fsOk:
    fail("root directory bypass failed")

  # Archive synthetic metadata and read-only behavior.
  var ast: FsStat
  if statLit(root, "/data/hello.txt", ast) != fsOk or
      ast.mode != 0o555'u32 or ast.uid != 0'u32 or ast.gid != 0'u32 or
      ast.atime != 0'u64 or ast.mtime != 0'u64:
    fail("archive synthetic metadata mismatch")
  if openLit(user, "/data/hello.txt", 0'u64, fd) != fsOk:
    fail("archive read denied to non-root")
  discard fsCloseForTask(user, fd)
  if openLit(user, "/data/hello.txt", FsOpenWriteAccess, fd) != fsReadOnly:
    fail("archive write not EROFS")
  if chmodLit(user, "/data/hello.txt", 0o600) != fsReadOnly:
    fail("archive chmod not EROFS")
  if chmodLit(root, "/data/hello.txt", 0o600) != fsReadOnly:
    fail("root archive chmod not EROFS")
  if chownLit(root, "/data/hello.txt", 1'u64, 1'u64) != fsReadOnly:
    fail("root archive chown not EROFS")
  if utimeLit(root, "/data/hello.txt", true, 1'u64, 2'u64) != fsReadOnly:
    fail("root archive utime not EROFS")

  # Hardlink aliases share canonical metadata; symlink chmod/utime follow.
  if writeNewLit(user, "/p/w/h1", "linkdata") != fsOk or
      chownLit(root, "/p/w/h1", 1000'u64, 100'u64) != fsOk or
      chmodLit(user, "/p/w/h1", 0o640) != fsOk or
      linkLit(user, "/p/w/h1", "/p/w/h2") != fsOk:
    fail("hardlink metadata setup failed")
  var h1st, h2st: FsStat
  expectStatFields(root, "/p/w/h1", h1st, 0o640'u32, 1000'u32, 100'u32, 8)
  expectStatFields(root, "/p/w/h2", h2st, 0o640'u32, 1000'u32, 100'u32, 8)
  if h1st.atime != h2st.atime or h1st.mtime != h2st.mtime or
      h1st.ctime != h2st.ctime:
    fail("hardlink alias metadata differs")
  if chmodLit(user, "/p/w/h2", 0o600) != fsOk:
    fail("alias owner chmod failed")
  expectStatFields(root, "/p/w/h1", h1st, 0o600'u32, 1000'u32, 100'u32, 8)
  if utimeLit(user, "/p/w/h2", true, 4321'u64, 8765'u64) != fsOk:
    fail("alias utime failed")
  expectStatFields(root, "/p/w/h1", h1st, 0o600'u32, 1000'u32, 100'u32, 8)
  if h1st.atime != 4321'u64 or h1st.mtime != 8765'u64:
    fail("alias utime did not reach canonical")
  if symlinkLit(user, "h1", "/p/w/sym") != fsOk:
    fail("symlink metadata setup failed")
  var symSt: FsStat
  if lstatLit(root, "/p/w/sym", symSt) != fsOk or
      symSt.kind != fkSymlink or symSt.mode != 0o777'u32 or
      symSt.uid != 1000'u32 or symSt.gid != 100'u32 or
      symSt.size != 2'u64 or symSt.atime == 0'u64:
    fail("symlink metadata mismatch")
  if chmodLit(user, "/p/w/sym", 0o644) != fsOk:
    fail("chmod through symlink failed")
  expectStatFields(root, "/p/w/h1", h1st, 0o644'u32, 1000'u32, 100'u32, 8)
  if lstatLit(root, "/p/w/sym", symSt) != fsOk or
      symSt.mode != 0o777'u32:
    fail("chmod changed symlink own metadata")
  if utimeLit(user, "/p/w/sym", true, 1111'u64, 2222'u64) != fsOk:
    fail("utime through symlink failed")
  expectStatFields(root, "/p/w/h1", h1st, 0o644'u32, 1000'u32, 100'u32, 8)
  if h1st.atime != 1111'u64 or h1st.mtime != 2222'u64:
    fail("utime through symlink did not reach target")

  # Alias record metadata bytes stay zero in the on-disk entry table.
  var aliasPath: array[160, uint8]
  let aliasLen = litBuf(aliasPath, "/p/w/h2")
  var normBuf: array[MaxFsPathBuffer, uint8]
  # fs2FindPath takes canonical paths without the leading slash.
  for i in 0 ..< aliasLen - 1:
    normBuf[i] = aliasPath[i + 1]
  var aliasIdx = -1
  if fs2FindPath(addr normBuf[0], int(aliasLen - 1), aliasIdx) != f2Ok:
    fail("alias raw lookup failed")
  var entries: array[Fs2MaxEntries * Fs2EntrySize, uint8]
  fs2CopyEntriesForTest(addr entries[0])
  let base = aliasIdx * Fs2EntrySize
  for off in 80 ..< 128:
    if entries[base + off] != 0'u8:
      fail("hardlink alias metadata not zero on disk")

  # Cleanup model fixture; keep nonroot credentials for later probes.
  if unlinkLit(user, "/p/w/sym") != fsOk or
      unlinkLit(user, "/p/w/h2") != fsOk or
      unlinkLit(user, "/p/w/h1") != fsOk or
      unlinkLit(user, "/p/w/own") != fsOk or
      unlinkLit(root, "/p/w/grp") != fsOk or
      unlinkLit(root, "/p/w/oth") != fsOk or
      unlinkLit(root, "/p/w/none") != fsOk or
      unlinkLit(root, "/p/w/wo") != fsOk or
      unlinkLit(user, "/p/w/new") != fsOk or
      unlinkLit(root, "/p/r/f") != fsOk or
      unlinkLit(root, "/p/lock/f") != fsOk or
      rmdirLit(root, "/p/r") != fsOk or
      rmdirLit(root, "/p/lock") != fsOk or
      rmdirLit(root, "/p/w") != fsOk or
      rmdirLit(root, "/p") != fsOk:
    fail("permission fixture cleanup failed")

proc spawnPermProbe() =
  if not userModeInitialized():
    fail("user mode not initialized")
  let framesBefore = freeFrameCount()
  let userBefore = userAuditSnapshot()
  var spawnErr = 0'u64
  let id = spawnInitProcess("/bin/permprobe", spawnErr)
  if id == 0'u32:
    fail("could not spawn /bin/permprobe")
  var spins = 0
  var status = 0'u64
  while taskState(id) != tsDone:
    taskYield()
    inc spins
    if spins > 4_000_000:
      fail("permprobe did not finish")
  if not taskReap(id, status):
    fail("could not reap permprobe")
  let userAfter = userAuditSnapshot()
  if status != 0'u64:
    fail("permprobe exit status mismatch")
  if userAfter.chmods <= userBefore.chmods or
      userAfter.chowns <= userBefore.chowns or
      userAfter.utimes <= userBefore.utimes:
    fail("permprobe metadata audit did not advance")
  if userAfter.getuids <= userBefore.getuids or
      userAfter.getgids <= userBefore.getgids or
      userAfter.setuids <= userBefore.setuids or
      userAfter.setgids <= userBefore.setgids or
      userAfter.credentialErrors <= userBefore.credentialErrors:
    fail("permprobe credential audit did not advance")
  if userAfter.badUserCopies <= userBefore.badUserCopies:
    fail("permprobe EFAULT copies not observed")
  if userAfter.userFaults != userBefore.userFaults:
    fail("permprobe faulted")
  if taskCount() != 1:
    fail("task table not clean after permprobe")
  if freeFrameCount() != framesBefore:
    fail("permprobe leaked frames")
  if fsOpenHandleCount() != 0:
    fail("permprobe leaked descriptors")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after permprobe")
  if tssRsp0() != 0'u64:
    fail("TSS rsp0 not cleared after permprobe")

proc phase1() =
  let root = TaskId(0)
  fsResetCwdForTask(root)
  if fs2Audit().liveEntries != 0:
    fail("disk not blank at phase1 start")
  testCredentials()
  let auditBefore = fs2Audit()
  testPermissionMatrix()
  let auditAfter = fs2Audit()
  if auditAfter.chmods <= auditBefore.chmods or
      auditAfter.chowns <= auditBefore.chowns or
      auditAfter.utimes <= auditBefore.utimes:
    fail("model metadata audit did not advance")
  spawnPermProbe()

  if mkdirLit(root, "/persist") != fsOk or
      chownLit(root, "/persist", 1000'u64, 100'u64) != fsOk or
      chmodLit(root, "/persist", 0o750) != fsOk or
      writeNewLit(root, "/persist/file.txt", "persisted") != fsOk or
      chownLit(root, "/persist/file.txt", 1000'u64, 100'u64) != fsOk or
      chmodLit(root, "/persist/file.txt", 0o640) != fsOk or
      utimeLit(root, "/persist/file.txt", true, 111'u64, 222'u64) != fsOk or
      linkLit(root, "/persist/file.txt", "/persist/hard") != fsOk or
      symlinkLit(root, "file.txt", "/persist/sym") != fsOk:
    fail("persistent metadata setup failed")
  var pst: FsStat
  expectStatFields(root, "/persist/file.txt", pst, 0o640'u32, 1000'u32,
    100'u32, 9)
  if pst.atime != 111'u64 or pst.mtime != 222'u64:
    fail("persistent metadata values mismatch")
  taskSetCredentialsForTest(NonRootId, 0'u32, 0'u32)
  let audit = fs2Audit()
  if audit.liveEntries != 4:
    fail("phase1 live entry count mismatch")
  if audit.usedBlocks != 2'u64:
    fail("phase1 used block count mismatch")
  if fsOpenHandleCount() != 0:
    fail("phase1 leaked descriptors")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after phase1")
  discard serial.writeString("PERM: phase1 chmods=")
  writeU64(audit.chmods)
  discard serial.writeString(" chowns=")
  writeU64(audit.chowns)
  discard serial.writeString(" utimes=")
  writeU64(audit.utimes)
  discard serial.writeString(" live=4 blocks=2\n")
  discard serial.writeString("KATANA: PERM PHASE1 OK\n")
  katanaHalt()

proc phase2() =
  let root = TaskId(0)
  let user = NonRootId
  fsResetCwdForTask(root)
  taskSetCredentialsForTest(user, 1000'u32, 100'u32)
  var dirSt, fileSt, hardSt, linkSt: FsStat
  expectStatFields(root, "/persist", dirSt, 0o750'u32, 1000'u32, 100'u32, 0)
  expectStatFields(root, "/persist/file.txt", fileSt, 0o640'u32, 1000'u32,
    100'u32, 9)
  expectStatFields(root, "/persist/hard", hardSt, 0o640'u32, 1000'u32,
    100'u32, 9)
  if fileSt.atime != 111'u64 or fileSt.mtime != 222'u64 or
      hardSt.atime != 111'u64 or hardSt.mtime != 222'u64:
    fail("persisted timestamps mismatch")
  if fileSt.ctime == 0'u64 or hardSt.ctime != fileSt.ctime:
    fail("persisted hardlink ctime mismatch")
  if lstatLit(root, "/persist/sym", linkSt) != fsOk or
      linkSt.kind != fkSymlink or linkSt.mode != 0o777'u32 or
      linkSt.uid != 0'u32 or linkSt.gid != 0'u32 or linkSt.size != 8'u64:
    fail("persisted symlink metadata mismatch")

  # Persisted ownership permits the non-root owner to read the file.
  var fd = 0
  if openLit(user, "/persist/file.txt", 0'u64, fd) != fsOk:
    fail("persisted owner read denied")
  var buf: array[16, uint8]
  var got = 0'u64
  if fsReadForTask(user, fd, addr buf[0], 9'u64, got) != fsOk or
      got != 9'u64 or buf[0] != uint8(ord('p')):
    fail("persisted owner read content mismatch")
  discard fsCloseForTask(user, fd)

  # Post-remount metadata updates, including final host-checked state.
  if chmodLit(user, "/persist/file.txt", 0o600) != fsOk:
    fail("persisted owner chmod failed")
  expectStatFields(root, "/persist/hard", hardSt, 0o600'u32, 1000'u32,
    100'u32, 9)
  if chownLit(root, "/persist/file.txt", 4321'u64, 8765'u64) != fsOk or
      chmodLit(root, "/persist/file.txt", 0o640) != fsOk or
      utimeLit(root, "/persist/file.txt", true, 333'u64, 444'u64) != fsOk:
    fail("post-remount root metadata update failed")
  expectStatFields(root, "/persist/file.txt", fileSt, 0o640'u32,
    4321'u32, 8765'u32, 9)
  expectStatFields(root, "/persist/hard", hardSt, 0o640'u32, 4321'u32,
    8765'u32, 9)
  if fileSt.atime != 333'u64 or fileSt.mtime != 444'u64 or
      hardSt.atime != 333'u64 or hardSt.mtime != 444'u64:
    fail("post-remount timestamps mismatch")
  if openLit(user, "/persist/file.txt", 0'u64, fd) != fsPermission:
    fail("post-remount class permission mismatch")

  taskSetCredentialsForTest(user, 0'u32, 0'u32)
  let audit = fs2Audit()
  if audit.liveEntries != 4:
    fail("phase2 live entry count mismatch")
  if audit.usedBlocks != 2'u64:
    fail("phase2 used block count mismatch")
  if fsOpenHandleCount() != 0:
    fail("phase2 leaked descriptors")
  discard serial.writeString("PERM: phase2 chmods=")
  writeU64(audit.chmods)
  discard serial.writeString(" chowns=")
  writeU64(audit.chowns)
  discard serial.writeString(" utimes=")
  writeU64(audit.utimes)
  discard serial.writeString(" live=4 blocks=2\n")
  discard serial.writeString("KATANA: PERM OK\n")
  katanaHalt()

proc permTestVariant*(): int =
  when KatanaPermTest >= 0:
    KatanaPermTest
  else:
    -1

proc runPermTest*(which: int) =
  if which != 1:
    fail("bad perm test variant")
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
