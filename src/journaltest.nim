## KATFS2 write-ahead journal and crash-recovery self-test. Four boots on the
## same disposable disk exercise normal journaled writes/multi-sector data,
## crash before commit, crash after commit before checkpoint, and crash during
## checkpoint recovery.

import ./memory
import ./exceptions
import ./fs
import ./fs2
import ./usermode
import ./tasks
import ./serial

const
  KatanaJournalTest {.intdefine.} = -1

var
  framesBeforeMount: uint64 = 0'u64

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: JOURNAL FAIL: ")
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

proc resolveLit(owner: TaskId, s: static string, outNode: var int): FsError =
  var buf: array[160, uint8]
  let n = litBuf(buf, s)
  fsResolveForTask(owner, addr buf[0], n, outNode)

proc mkdirLit(owner: TaskId, s: static string): FsError =
  var buf: array[160, uint8]
  let n = litBuf(buf, s)
  fsMkdirForTask(owner, addr buf[0], n)

proc unlinkLit(owner: TaskId, s: static string): FsError =
  var buf: array[160, uint8]
  let n = litBuf(buf, s)
  fsUnlinkForTask(owner, addr buf[0], n)

proc openLit(owner: TaskId, s: static string, flags: uint64,
    outFd: var int): FsError =
  var buf: array[160, uint8]
  let n = litBuf(buf, s)
  fsOpenForTask(owner, addr buf[0], n, outFd, flags)

proc writeNewLit(owner: TaskId, path, content: static string): FsError =
  var fd = 0
  let oerr = openLit(owner, path, FsOpenWriteAccess or FsOpenCreate or
    FsOpenTruncate, fd)
  if oerr != fsOk:
    return oerr
  var buf: array[256, uint8]
  for i in 0 ..< content.len:
    buf[i] = uint8(ord(content[i]))
  var wrote = 0'u64
  let werr = fsWriteForTask(owner, fd, addr buf[0], uint64(content.len),
    wrote)
  discard fsCloseForTask(owner, fd)
  if werr != fsOk:
    return werr
  if wrote != uint64(content.len):
    return fsIoError
  fsOk

proc readCheck(owner: TaskId, path, expected: static string): bool =
  var fd = 0
  if openLit(owner, path, 0'u64, fd) != fsOk:
    return false
  var buf: array[256, uint8]
  var got = 0'u64
  let err = fsReadForTask(owner, fd, addr buf[0], uint64(expected.len) + 1'u64,
    got)
  discard fsCloseForTask(owner, fd)
  if err != fsOk or got != uint64(expected.len):
    return false
  for i in 0 ..< expected.len:
    if buf[i] != uint8(ord(expected[i])):
      return false
  true

proc writeLargeAndVerify(owner: TaskId) =
  var fd = 0
  if openLit(owner, "/j/large", FsOpenWriteAccess or FsOpenCreate or
      FsOpenTruncate, fd) != fsOk:
    fail("large create failed")
  var data: array[1500, uint8]
  for i in 0 ..< data.len:
    data[i] = uint8((i * 37 + 11) and 0xFF)
  var wrote = 0'u64
  if fsWriteForTask(owner, fd, addr data[0], uint64(data.len), wrote) != fsOk or
      wrote != uint64(data.len):
    fail("large write failed")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("large close failed")
  if openLit(owner, "/j/large", 0'u64, fd) != fsOk:
    fail("large reopen failed")
  var got = 0'u64
  if fsReadForTask(owner, fd, addr data[0], uint64(data.len), got) != fsOk or
      got != uint64(data.len):
    fail("large read failed")
  for i in 0 ..< data.len:
    if data[i] != uint8((i * 37 + 11) and 0xFF):
      fail("large content mismatch")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("large read close failed")
  if unlinkLit(owner, "/j/large") != fsOk:
    fail("large unlink failed")

proc crashWriteExisting(owner: TaskId, path, content: static string,
    point: Fs2CrashPoint, countdown: int = 1) =
  var fd = 0
  if openLit(owner, path, FsOpenReadWriteAccess, fd) != fsOk:
    fail("crash open failed")
  var buf: array[64, uint8]
  for i in 0 ..< content.len:
    buf[i] = uint8(ord(content[i]))
  fs2SetCrashInjection(point, countdown)
  var wrote = 0'u64
  let err = fsWriteForTask(owner, fd, addr buf[0], uint64(content.len), wrote)
  if err == fsOk:
    fail("crash-injected write unexpectedly succeeded")

proc runPhase1() =
  let owner = TaskId(0)
  fsResetCwdForTask(owner)
  if not fs2JournalCleanForTest():
    fail("blank journal not clean")
  let auditStart = fs2Audit()
  if auditStart.journalCommits != 0'u64 or
      auditStart.journalReplays != 0'u64 or
      auditStart.journalErrors != 0'u64:
    fail("initial journal audit not zero")
  if mkdirLit(owner, "/j") != fsOk:
    fail("mkdir /j failed")
  if writeNewLit(owner, "/j/p1", "1\n") != fsOk:
    fail("write p1 failed")
  if writeNewLit(owner, "/j/seed", "seed\n") != fsOk:
    fail("write seed failed")
  writeLargeAndVerify(owner)
  if writeNewLit(owner, "/j/crashfile", "old\n") != fsOk:
    fail("write crashfile failed")
  let audit = fs2Audit()
  if audit.journalCommits <= auditStart.journalCommits or
      audit.journalErrors != 0'u64 or not fs2JournalCleanForTest():
    fail("normal journal commits not clean")
  if not readCheck(owner, "/j/seed", "seed\n") or
      not readCheck(owner, "/j/crashfile", "old\n"):
    fail("normal content mismatch")
  discard serial.writeString("JOURNAL: phase1 commits=")
  writeU64(audit.journalCommits)
  discard serial.writeString(" replays=0\n")
  crashWriteExisting(owner, "/j/crashfile", "new\n", cpBeforeCommit)
  if not fs2JournalCleanForTest():
    fail("before-commit crash left committed header")
  discard serial.writeString("KATANA: JOURNAL PHASE1 OK\n")
  katanaHalt()

proc runPhase2() =
  let owner = TaskId(0)
  fsResetCwdForTask(owner)
  let audit = fs2Audit()
  if audit.journalReplays != 0'u64 or
      audit.journalRecoveredSectors != 0'u64 or
      audit.journalErrors != 0'u64:
    fail("before-commit crash was replayed")
  if not fs2JournalCleanForTest():
    fail("journal dirty after before-commit mount")
  var node = -1
  if resolveLit(owner, "/j/p1", node) != fsOk or
      not readCheck(owner, "/j/seed", "seed\n") or
      not readCheck(owner, "/j/crashfile", "old\n"):
    fail("old state did not survive before-commit crash")
  if resolveLit(owner, "/j/large", node) == fsOk:
    fail("unlinked large file survived")
  if writeNewLit(owner, "/j/p2", "2\n") != fsOk:
    fail("write p2 failed")
  if writeNewLit(owner, "/j/afterbase", "base\n") != fsOk or
      not readCheck(owner, "/j/afterbase", "base\n"):
    fail("afterbase setup failed")
  discard serial.writeString("JOURNAL: phase2 replays=0 recovered=0\n")
  crashWriteExisting(owner, "/j/afterbase", "after\n", cpAfterCommit)
  discard serial.writeString("KATANA: JOURNAL PHASE2 OK\n")
  katanaHalt()

proc runPhase3() =
  let owner = TaskId(0)
  fsResetCwdForTask(owner)
  let audit = fs2Audit()
  if audit.journalReplays != 1'u64 or
      audit.journalRecoveredSectors == 0'u64 or
      audit.journalErrors != 0'u64:
    fail("after-commit journal was not replayed")
  if not fs2JournalCleanForTest():
    fail("journal not clean after after-commit recovery")
  var node = -1
  if resolveLit(owner, "/j/p1", node) != fsOk or
      resolveLit(owner, "/j/p2", node) != fsOk:
    fail("phase markers missing before phase3")
  if not readCheck(owner, "/j/crashfile", "old\n") or
      not readCheck(owner, "/j/afterbase", "after\n"):
    fail("after-commit recovery content mismatch")
  if writeNewLit(owner, "/j/p3", "3\n") != fsOk:
    fail("write p3 failed")
  if writeNewLit(owner, "/j/midbase", "base\n") != fsOk or
      not readCheck(owner, "/j/midbase", "base\n"):
    fail("midbase setup failed")
  discard serial.writeString("JOURNAL: phase3 replays=1 recovered=")
  writeU64(audit.journalRecoveredSectors)
  discard serial.writeString("\n")
  crashWriteExisting(owner, "/j/midbase", "mid!\n", cpMidCheckpoint, 1)
  discard serial.writeString("KATANA: JOURNAL PHASE3 OK\n")
  katanaHalt()

proc runPhase4() =
  let owner = TaskId(0)
  fsResetCwdForTask(owner)
  let audit = fs2Audit()
  if audit.journalReplays != 1'u64 or
      audit.journalRecoveredSectors == 0'u64 or
      audit.journalErrors != 0'u64:
    fail("mid-checkpoint journal was not replayed")
  if not fs2JournalCleanForTest():
    fail("journal not clean after mid-checkpoint recovery")
  var node = -1
  if resolveLit(owner, "/j/p1", node) != fsOk or
      resolveLit(owner, "/j/p2", node) != fsOk or
      resolveLit(owner, "/j/p3", node) != fsOk:
    fail("phase markers missing at final boot")
  if resolveLit(owner, "/j/large", node) == fsOk:
    fail("unlinked large file reappeared")
  if not readCheck(owner, "/j/p1", "1\n") or
      not readCheck(owner, "/j/p2", "2\n") or
      not readCheck(owner, "/j/p3", "3\n") or
      not readCheck(owner, "/j/seed", "seed\n") or
      not readCheck(owner, "/j/crashfile", "old\n") or
      not readCheck(owner, "/j/afterbase", "after\n") or
      not readCheck(owner, "/j/midbase", "mid!\n"):
    fail("final recovered content mismatch")
  let finalAudit = fs2Audit()
  if finalAudit.liveEntries != 8 or finalAudit.usedBlocks != 7'u64 or
      finalAudit.freeBlocks != Fs2DataSectors - 7'u64:
    fail("final block/entry accounting mismatch")
  if fsOpenHandleCount() != 0:
    fail("journal test leaked descriptors")
  if taskCount() != 1:
    fail("journal test left tasks behind")
  if freeFrameCount() != framesBeforeMount:
    fail("journal test leaked frames")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after journal test")
  if tssRsp0() != 0'u64:
    fail("TSS rsp0 not cleared after journal test")
  discard serial.writeString("JOURNAL: phase4 replays=1 recovered=")
  writeU64(audit.journalRecoveredSectors)
  discard serial.writeString(" live=8 used=7\n")
  discard serial.writeString("KATANA: JOURNAL OK\n")
  katanaHalt()

proc journalTestVariant*(): int =
  when KatanaJournalTest >= 0:
    KatanaJournalTest
  else:
    -1

proc runJournalTest*() =
  if not userModeInitialized():
    fail("user mode not initialized")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt before journal test")
  let mountErr = fsMountWritable()
  if mountErr != fsOk:
    fail("writable mount failed")
  if not fs2Mounted():
    fail("KATFS2 not mounted")
  framesBeforeMount = freeFrameCount()
  let owner = TaskId(0)
  var node = -1
  if resolveLit(owner, "/j/p3", node) == fsOk:
    runPhase4()
  elif resolveLit(owner, "/j/p2", node) == fsOk:
    runPhase3()
  elif resolveLit(owner, "/j/p1", node) == fsOk:
    runPhase2()
  else:
    runPhase1()
