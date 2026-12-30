## KATFS2 writable filesystem self-test. Boot 1 runs metadata validation,
## overlay/filesystem model tests, the ring-3 syscall probe, and creates
## persistent files before filling the entry table. Boot 2 (same binary, same
## data disk) verifies persistence and extends a persisted file after reboot.

import ./memory
import ./exceptions
import ./fs
import ./fs2
import ./usermode
import ./tasks
import ./serial

const
  KatanaFs2Test {.intdefine.} = -1
  EntOffset = 0
  EntPathLen = 4
  EntSize = 8
  EntExtentStart = 16
  EntExtentSectors = 24
  EntPath = 32
  EntLinkCount = 72
  EntLinkTarget = 76
  EntMode = 80
  EntPad1 = 82
  EntUid = 84
  EntGid = 88
  EntPad2 = 92
  EntAtime = 96
  EntMtime = 104
  EntCtime = 112
  EntReserved = 120

var
  superCopy: array[Fs2SectorSize, uint8]
  entriesCopy: array[Fs2MaxEntries * Fs2EntrySize, uint8]
  bitmapCopy: array[8192, uint8]
  childPathNum: array[16, uint8]
  dentBuf: array[MaxDirBatch * DirEntrySize, uint8]

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: FS2 FAIL: ")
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

proc openLit(owner: TaskId, s: static string, flags: uint64,
    outFd: var int): FsError =
  var buf: array[128, uint8]
  let n = litBuf(buf, s)
  fsOpenForTask(owner, addr buf[0], n, outFd, flags)

proc mkdirLit(owner: TaskId, s: static string): FsError =
  var buf: array[128, uint8]
  let n = litBuf(buf, s)
  fsMkdirForTask(owner, addr buf[0], n)

proc unlinkLit(owner: TaskId, s: static string): FsError =
  var buf: array[128, uint8]
  let n = litBuf(buf, s)
  fsUnlinkForTask(owner, addr buf[0], n)

proc chdirLit(owner: TaskId, s: static string): FsError =
  var buf: array[128, uint8]
  let n = litBuf(buf, s)
  fsChdirForTask(owner, addr buf[0], n)

proc writeLit(owner: TaskId, fd: int, s: static string): FsError =
  var buf: array[128, uint8]
  for i in 0 ..< s.len:
    buf[i] = uint8(ord(s[i]))
  var wrote = 0'u64
  let err = fsWriteForTask(owner, fd, addr buf[0], uint64(s.len), wrote)
  if err == fsOk and wrote != uint64(s.len):
    return fsIoError
  err

proc readLit(owner: TaskId, fd: int, expected: static string): FsError =
  var buf: array[256, uint8]
  var got = 0'u64
  let err = fsReadForTask(owner, fd, addr buf[0], uint64(expected.len), got)
  if err != fsOk:
    return err
  if got != uint64(expected.len):
    return fsIoError
  for i in 0 ..< expected.len:
    if buf[i] != uint8(ord(expected[i])):
      return fsIoError
  fsOk

proc put32(off: int, value: uint32) =
  for i in 0 ..< 4:
    entriesCopy[off + i] = uint8((value shr (i * 8)) and 0xFF'u32)

proc put64(off: int, value: uint64) =
  for i in 0 ..< 8:
    entriesCopy[off + i] = uint8((value shr (i * 8)) and 0xFF'u64)

proc put32At(index, off: int, value: uint32) =
  for i in 0 ..< 4:
    entriesCopy[index * Fs2EntrySize + off + i] =
      uint8((value shr (i * 8)) and 0xFF'u32)

proc clearEntryCopy(index: int) =
  for i in 0 ..< Fs2EntrySize:
    entriesCopy[index * Fs2EntrySize + i] = 0'u8

proc setEntryPath(index: int, path: static string) =
  let base = index * Fs2EntrySize
  put32(base + EntPathLen, uint32(path.len))
  for i in 0 ..< 40:
    entriesCopy[base + EntPath + i] = 0'u8
  for i in 0 ..< path.len:
    entriesCopy[base + EntPath + i] = uint8(ord(path[i]))

proc resetMetaCopy() =
  fs2CopySuperblockForTest(addr superCopy[0])
  fs2CopyEntriesForTest(addr entriesCopy[0])
  fs2CopyBitmapForTest(addr bitmapCopy[0])

proc expectMeta(err: Fs2Error, label: string) =
  let got = validateMetadataBytes(addr superCopy[0], addr entriesCopy[0],
    addr bitmapCopy[0])
  if got != err:
    discard serial.writeString("FS2: malformed ")
    discard serial.writeString(label)
    discard serial.writeString(" got=")
    writeU64(uint64(ord(got)))
    discard serial.writeString(" want=")
    writeU64(uint64(ord(err)))
    discard serial.writeString("\n")
    fail("metadata validation mismatch")

proc expectSuper(err: Fs2Error, label: string) =
  let got = validateSuperblockBytes(addr superCopy[0])
  if got != err:
    discard serial.writeString("FS2: malformed ")
    discard serial.writeString(label)
    discard serial.writeString("\n")
    fail("superblock validation mismatch")

proc testMalformed() =
  var cases = 0
  let auditBefore = fs2Audit()

  resetMetaCopy()
  expectMeta(f2Ok, "valid-blank")
  inc cases

  resetMetaCopy(); superCopy[0] = uint8(ord('X'))
  expectSuper(f2BadSuperblock, "magic"); inc cases

  resetMetaCopy()
  for i in 0 ..< 4:
    superCopy[8 + i] = uint8(2 + i)
  expectSuper(f2BadSuperblock, "version"); inc cases

  resetMetaCopy(); superCopy[13] = 0'u8
  expectSuper(f2BadGeometry, "sector-size"); inc cases

  resetMetaCopy(); superCopy[17] = 0'u8
  expectSuper(f2BadGeometry, "total-sectors"); inc cases

  resetMetaCopy(); superCopy[24] = 33'u8
  expectSuper(f2BadGeometry, "entry-capacity"); inc cases

  resetMetaCopy(); superCopy[80] = 1'u8
  expectSuper(f2BadSuperblock, "super-reserved"); inc cases

  resetMetaCopy(); superCopy[64] = superCopy[64] xor 1'u8
  expectSuper(f2BadGeometry, "journal-start"); inc cases

  resetMetaCopy(); superCopy[72] = superCopy[72] xor 1'u8
  expectSuper(f2BadGeometry, "journal-sectors"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  put32(EntPathLen, 1'u32)
  expectMeta(f2BadEntry, "free-nonzero"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  put32(EntOffset, 99'u32)
  expectMeta(f2BadEntry, "bad-kind"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  put32(EntOffset, 1'u32)
  expectMeta(f2BadPath, "empty-path"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  put32(EntOffset, 2'u32)
  setEntryPath(0, "a//b")
  expectMeta(f2BadPath, "double-slash"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  put32(EntOffset, 2'u32)
  setEntryPath(0, "../x")
  expectMeta(f2BadPath, "dotdot-component"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  put32(EntOffset, 2'u32)
  setEntryPath(0, "dir")
  put64(EntSize, 1'u64)
  expectMeta(f2BadExtent, "dir-size"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  put32(EntOffset, 1'u32)
  setEntryPath(0, "file")
  put32(EntLinkCount, 1'u32)
  put64(EntSize, 1'u64)
  expectMeta(f2BadExtent, "file-no-extent"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  put32(EntOffset, 1'u32)
  setEntryPath(0, "file")
  put32(EntLinkCount, 1'u32)
  put64(EntSize, 1'u64)
  put64(EntExtentStart, Fs2DataStartSector + Fs2DataSectors - 1'u64)
  put64(EntExtentSectors, 4'u64)
  expectMeta(f2BadExtent, "extent-range"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  put32(EntOffset, 1'u32)
  setEntryPath(0, "file")
  put32(EntLinkCount, 1'u32)
  put64(EntSize, 1'u64)
  put64(EntExtentStart, Fs2DataStartSector)
  put64(EntExtentSectors, 1'u64)
  expectMeta(f2BadBitmap, "bitmap-missing"); inc cases

  resetMetaCopy(); clearEntryCopy(0); clearEntryCopy(1)
  put32(EntOffset, 1'u32); setEntryPath(0, "a")
  put32(EntLinkCount, 1'u32)
  put64(EntSize, 1'u64)
  put64(EntExtentStart, Fs2DataStartSector)
  put64(EntExtentSectors, 1'u64)
  put32(Fs2EntrySize + EntOffset, 1'u32); setEntryPath(1, "b")
  put32At(1, EntLinkCount, 1'u32)
  put64(Fs2EntrySize + EntSize, 1'u64)
  put64(Fs2EntrySize + EntExtentStart, Fs2DataStartSector)
  put64(Fs2EntrySize + EntExtentSectors, 1'u64)
  bitmapCopy[0] = 1'u8
  expectMeta(f2Overlap, "extent-overlap"); inc cases

  resetMetaCopy(); clearEntryCopy(0); clearEntryCopy(1)
  put32(EntOffset, 2'u32); setEntryPath(0, "dup")
  put32(Fs2EntrySize + EntOffset, 2'u32); setEntryPath(1, "dup")
  expectMeta(f2DuplicatePath, "duplicate-path"); inc cases

  resetMetaCopy()
  let extraByte = int(Fs2DataSectors div 8'u64)
  let extraBit = int(Fs2DataSectors mod 8'u64)
  bitmapCopy[extraByte] = uint8(1'u32 shl extraBit)
  expectMeta(f2BadBitmap, "bitmap-padding"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  entriesCopy[EntReserved] = 1'u8
  expectMeta(f2BadEntry, "entry-reserved"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  put32(EntOffset, 2'u32)
  setEntryPath(0, "dir")
  put32At(0, EntMode, 0x200'u32)
  expectMeta(f2BadEntry, "entry-mode-high"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  put32(EntOffset, 2'u32)
  setEntryPath(0, "dir")
  entriesCopy[EntPad1] = 1'u8
  expectMeta(f2BadEntry, "entry-pad1"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  put32(EntOffset, 2'u32)
  setEntryPath(0, "dir")
  entriesCopy[EntPad2] = 1'u8
  expectMeta(f2BadEntry, "entry-pad2"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  put32(EntOffset, 2'u32)
  setEntryPath(0, "dir")
  put32At(0, EntUid, 1000'u32)
  put32At(0, EntGid, 100'u32)
  put64(EntAtime, 11'u64)
  put64(EntMtime, 22'u64)
  put64(EntCtime, 33'u64)
  expectMeta(f2Ok, "entry-metadata-valid"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  entriesCopy[EntMode] = 1'u8
  expectMeta(f2BadEntry, "free-entry-mode"); inc cases

  resetMetaCopy(); clearEntryCopy(0); clearEntryCopy(1)
  put32(EntOffset, 2'u32); setEntryPath(0, "dir")
  put32(Fs2EntrySize + EntOffset, 5'u32); setEntryPath(1, "hard")
  put32At(1, EntLinkTarget, 0'u32)
  put32At(1, EntMode, 0o644'u32)
  expectMeta(f2BadEntry, "hardlink-metadata-nonzero"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  put32(EntOffset, 1'u32)
  setEntryPath(0, "file")
  expectMeta(f2BadEntry, "file-link-count-zero"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  put32(EntOffset, 1'u32)
  setEntryPath(0, "file")
  put32(EntLinkCount, 2'u32)
  put64(EntSize, 1'u64)
  put64(EntExtentStart, Fs2DataStartSector)
  put64(EntExtentSectors, 1'u64)
  bitmapCopy[0] = 1'u8
  expectMeta(f2BadEntry, "file-link-count-mismatch"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  put32(EntOffset, 5'u32)
  setEntryPath(0, "hard")
  put32(EntLinkTarget, 99'u32)
  expectMeta(f2BadEntry, "hardlink-target-range"); inc cases

  resetMetaCopy(); clearEntryCopy(0); clearEntryCopy(1)
  put32(EntOffset, 2'u32); setEntryPath(0, "dir")
  put32(Fs2EntrySize + EntOffset, 5'u32); setEntryPath(1, "hard")
  put32At(1, EntLinkTarget, 0'u32)
  expectMeta(f2BadEntry, "hardlink-target-dir"); inc cases

  resetMetaCopy(); clearEntryCopy(0); clearEntryCopy(1)
  put32(EntOffset, 2'u32); setEntryPath(0, "dir")
  put32(Fs2EntrySize + EntOffset, 5'u32); setEntryPath(1, "hard")
  put32At(1, EntLinkTarget, 0'u32)
  put64(Fs2EntrySize + EntSize, 1'u64)
  expectMeta(f2BadEntry, "hardlink-size-nonzero"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  put32(EntOffset, 3'u32)
  setEntryPath(0, "gone")
  expectMeta(f2BadPath, "unlinked-with-path"); inc cases

  resetMetaCopy(); clearEntryCopy(0)
  put32(EntOffset, 3'u32)
  expectMeta(f2BadEntry, "unlinked-link-count-zero"); inc cases

  let auditAfter = fs2Audit()
  if auditAfter.liveEntries != auditBefore.liveEntries or
      auditAfter.usedBlocks != auditBefore.usedBlocks:
    fail("malformed validation changed mounted state")
  discard serial.writeString("FS2: malformed cases=")
  writeU64(uint64(cases))
  discard serial.writeString("\n")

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

proc spawnProbeAndWait(): uint64 =
  if not userModeInitialized():
    fail("user mode not initialized")
  let framesBefore = freeFrameCount()
  var spawnErr = 0'u64
  let id = spawnInitProcess("/bin/fs2probe", spawnErr)
  if id == 0'u32:
    fail("could not spawn /bin/fs2probe")
  var spins = 0
  while taskState(id) != tsDone:
    taskYield()
    inc spins
    if spins > 2_000_000:
      fail("fs2probe did not finish")
  if not taskReap(id, result):
    fail("could not reap fs2probe")
  if taskCount() != 1:
    fail("task table not clean after fs2probe")
  if freeFrameCount() != framesBefore:
    fail("fs2probe leaked frames")
  if fsOpenHandleCount() != 0:
    fail("fs2probe leaked descriptors")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after fs2probe")
  if tssRsp0() != 0'u64:
    fail("TSS rsp0 not cleared after fs2probe")

proc fillEntriesToCapacity() =
  let owner = TaskId(0)
  var created = 0
  var sawFull = false
  for i in 0 ..< 64:
    var n = 0
    childPathNum[n] = uint8(ord('/'))
    inc n
    childPathNum[n] = uint8(ord('e'))
    inc n
    childPathNum[n] = uint8(ord('x'))
    inc n
    var x = uint64(i)
    var digits: array[8, uint8]
    var dn = 0
    if x == 0'u64:
      digits[dn] = uint8(ord('0'))
      inc dn
    else:
      while x > 0'u64:
        digits[dn] = uint8(ord('0') + int(x mod 10'u64))
        inc dn
        x = x div 10'u64
    while dn > 0:
      dec dn
      childPathNum[n] = digits[dn]
      inc n
    let err = fsMkdirForTask(owner, addr childPathNum[0], uint64(n))
    if err == fsOk:
      inc created
    elif err == fsNoSpace:
      sawFull = true
      break
    else:
      fail("unexpected error filling entries")
  if not sawFull:
    fail("entry table did not reach ENOSPC")
  if fs2Audit().liveEntries != Fs2MaxEntries:
    fail("entry table full but live entries mismatch")
  var fd = 0
  if openLit(owner, "/overflow", FsOpenWriteAccess or FsOpenCreate,
      fd) != fsNoSpace:
    fail("overflow create not ENOSPC")
  discard serial.writeString("FS2: entry capacity created=")
  writeU64(uint64(created))
  discard serial.writeString("\n")

proc phase1() =
  let framesBefore = freeFrameCount()
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt before fs2 tests")
  let owner = TaskId(0)
  fsResetCwdForTask(owner)
  testMalformed()
  if fs2Audit().liveEntries != 0:
    fail("disk not blank at phase1 start")

  # Archive overlay read and write refusal.
  var fd = 0
  if openLit(owner, "/data/hello.txt", 0'u64, fd) != fsOk:
    fail("archive open read failed")
  if readLit(owner, fd, "KATANA initramfs\n") != fsOk:
    fail("archive read mismatch")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("archive close failed")
  if openLit(owner, "/data/hello.txt", FsOpenWriteAccess, fd) != fsReadOnly:
    fail("archive write open not EROFS")
  if unlinkLit(owner, "/data/hello.txt") != fsReadOnly:
    fail("archive unlink not EROFS")

  # mkdir + writable file create/write/seek/read/stat.
  if mkdirLit(owner, "/m1") != fsOk:
    fail("mkdir /m1 failed")
  if mkdirLit(owner, "/m1") != fsExists:
    fail("mkdir existing not EEXIST")
  if mkdirLit(owner, "/nope/dir") != fsNotFound:
    fail("mkdir missing parent not ENOENT")
  if openLit(owner, "/m1/a.txt",
      FsOpenReadWriteAccess or FsOpenCreate or FsOpenTruncate, fd) != fsOk:
    fail("create /m1/a.txt failed")
  if writeLit(owner, fd, "hello") != fsOk:
    fail("write a.txt failed")
  var newOff = 0'u64
  if fsSeekForTask(owner, fd, 0'i64, 2'u64, newOff) != fsOk or newOff != 5'u64:
    fail("seek end failed")
  if writeLit(owner, fd, "!") != fsOk:
    fail("append a.txt failed")
  if fsSeekForTask(owner, fd, 0'i64, 0'u64, newOff) != fsOk or newOff != 0'u64:
    fail("seek set failed")
  if readLit(owner, fd, "hello!") != fsOk:
    fail("read a.txt mismatch")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("close a.txt failed")
  var node = -999
  var st: FsStat
  var pathBuf: array[128, uint8]
  let plen = litBuf(pathBuf, "/m1/a.txt")
  if fsResolveForTask(owner, addr pathBuf[0], plen, node) != fsOk:
    fail("resolve a.txt failed")
  if fsNodeStat(node, st) != fsOk or st.kind != fkFile or st.size != 6'u64:
    fail("stat a.txt mismatch")

  # cwd relative resolution.
  if chdirLit(owner, "/m1") != fsOk:
    fail("chdir /m1 failed")
  if openLit(owner, "a.txt", 0'u64, fd) != fsOk:
    fail("relative open a.txt failed")
  if readLit(owner, fd, "hello!") != fsOk or fsCloseForTask(owner, fd) != fsOk:
    fail("relative read a.txt failed")
  if chdirLit(owner, "/") != fsOk:
    fail("chdir root failed")

  # Merged sorted directory listings.
  readDirCheck(owner, "/", [(2'u64, "bin"), (2'u64, "data"), (2'u64, "m1")])
  readDirCheck(owner, "/m1", [(1'u64, "a.txt")])
  readDirCheck(owner, "/data",
    [(1'u64, "empty"), (1'u64, "hello.txt"), (2'u64, "nested")])

  # Unlink while open keeps data alive until the last descriptor closes.
  let usedBefore = fs2Audit().usedBlocks
  var fdA = 0
  var fdB = 0
  if openLit(owner, "/m1/a.txt", FsOpenReadWriteAccess, fdA) != fsOk:
    fail("open fdA failed")
  if openLit(owner, "/m1/a.txt", 0'u64, fdB) != fsOk:
    fail("open fdB failed")
  if unlinkLit(owner, "/m1/a.txt") != fsOk:
    fail("unlink open file failed")
  if openLit(owner, "/m1/a.txt", 0'u64, fd) != fsNotFound:
    fail("unlinked name still opens")
  if fsSeekForTask(owner, fdA, 0'i64, 0'u64, newOff) != fsOk or
      readLit(owner, fdA, "hello!") != fsOk:
    fail("read through unlinked fdA failed")
  if fsSeekForTask(owner, fdA, 0'i64, 2'u64, newOff) != fsOk or
      newOff != 6'u64:
    fail("seek end unlinked fdA failed")
  if writeLit(owner, fdA, "?") != fsOk:
    fail("write through unlinked fdA failed")
  if fsSeekForTask(owner, fdB, 0'i64, 0'u64, newOff) != fsOk or
      readLit(owner, fdB, "hello!?") != fsOk:
    fail("read through unlinked fdB failed")
  if fsCloseForTask(owner, fdB) != fsOk:
    fail("close fdB failed")
  if fs2Audit().usedBlocks != usedBefore:
    fail("blocks freed before last unlink close")
  if fsCloseForTask(owner, fdA) != fsOk:
    fail("close fdA failed")
  if fs2Audit().usedBlocks != usedBefore - 1'u64:
    fail("unlinked blocks not freed on last close")

  # Truncate, sparse gap write, and seek errors.
  if openLit(owner, "/m1/t.txt",
      FsOpenWriteAccess or FsOpenCreate or FsOpenTruncate, fd) != fsOk:
    fail("create t.txt failed")
  var chunk: array[600, uint8]
  for i in 0 ..< chunk.len:
    chunk[i] = uint8(ord('T'))
  var wrote = 0'u64
  let emptyUsed = fs2Audit().usedBlocks
  if fsWriteForTask(owner, fd, addr chunk[0], uint64(chunk.len), wrote) != fsOk or
      wrote != 600'u64:
    fail("write t.txt 600 failed")
  if fs2Audit().usedBlocks != emptyUsed + 2'u64:
    fail("t.txt extent block count mismatch")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("close t.txt failed")
  if openLit(owner, "/m1/t.txt",
      FsOpenWriteAccess or FsOpenTruncate, fd) != fsOk:
    fail("truncate t.txt failed")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("close truncated t.txt failed")
  if fs2Audit().usedBlocks != emptyUsed:
    fail("truncate did not free extent")
  if openLit(owner, "/m1/g.txt",
      FsOpenReadWriteAccess or FsOpenCreate or FsOpenTruncate, fd) != fsOk:
    fail("create g.txt failed")
  if fsSeekForTask(owner, fd, 5'i64, 0'u64, newOff) != fsOk or newOff != 5'u64:
    fail("seek gap g.txt failed")
  if writeLit(owner, fd, "Z") != fsOk:
    fail("write gap g.txt failed")
  if fsSeekForTask(owner, fd, 0'i64, 0'u64, newOff) != fsOk:
    fail("seek read g.txt failed")
  var gapBuf: array[6, uint8]
  var got = 0'u64
  if fsReadForTask(owner, fd, addr gapBuf[0], 6'u64, got) != fsOk or
      got != 6'u64:
    fail("read gap g.txt failed")
  for i in 0 ..< 5:
    if gapBuf[i] != 0'u8:
      fail("sparse gap not zero-filled")
  if gapBuf[5] != uint8(ord('Z')):
    fail("gap payload mismatch")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("close g.txt failed")
  if unlinkLit(owner, "/m1/g.txt") != fsOk:
    fail("unlink g.txt failed")
  if fsSeekForTask(owner, fd, 0'i64, 0'u64, newOff) != fsBadHandle:
    fail("seek closed fd not EBADF")

  # Writable child under an initramfs directory, and directory errors.
  if mkdirLit(owner, "/data/newdir") != fsOk:
    fail("mkdir under archive dir failed")
  readDirCheck(owner, "/data",
    [(1'u64, "empty"), (1'u64, "hello.txt"), (2'u64, "nested"),
      (2'u64, "newdir")])
  if unlinkLit(owner, "/data/newdir") != fsIsDir:
    fail("unlink directory not EISDIR")
  if chdirLit(owner, "/data/newdir") != fsOk:
    fail("chdir newdir failed")
  readDirCheck(owner, ".", [])
  if chdirLit(owner, "/") != fsOk:
    fail("chdir root after newdir failed")

  # Persistence files survive reboot for phase2.
  var archiveBuf: array[32, uint8]
  if openLit(owner, "/data/hello.txt", 0'u64, fd) != fsOk:
    fail("open archive source failed")
  var nread = 0'u64
  if fsReadForTask(owner, fd, addr archiveBuf[0], 17'u64, nread) != fsOk or
      nread != 17'u64:
    fail("read archive source failed")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("close archive source failed")
  if mkdirLit(owner, "/persist") != fsOk:
    fail("mkdir /persist failed")
  if openLit(owner, "/persist/hello.txt",
      FsOpenReadWriteAccess or FsOpenCreate or FsOpenTruncate, fd) != fsOk:
    fail("create persist hello failed")
  var writeN = 0'u64
  if fsWriteForTask(owner, fd, addr archiveBuf[0], 17'u64, writeN) != fsOk or
      writeN != 17'u64:
    fail("write persist hello failed")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("close persist hello failed")
  if openLit(owner, "/persist/note.txt",
      FsOpenReadWriteAccess or FsOpenCreate or FsOpenTruncate, fd) != fsOk:
    fail("create persist note failed")
  if writeLit(owner, fd, "KATANA writable\n") != fsOk:
    fail("write persist note failed")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("close persist note failed")
  readDirCheck(owner, "/persist",
    [(1'u64, "hello.txt"), (1'u64, "note.txt")])

  # Ring-3 syscall probe.
  let probeStatus = spawnProbeAndWait()
  if probeStatus != 0'u64:
    discard serial.writeString("FS2: probe status=")
    writeU64(probeStatus)
    discard serial.writeString("\n")
    fail("fs2probe exit status mismatch")

  # Fill the entry table to verify metadata-capacity ENOSPC.
  fillEntriesToCapacity()

  let audit = fs2Audit()
  if audit.usedBlocks != 2'u64 or audit.freeBlocks != Fs2DataSectors - 2'u64:
    fail("phase1 block accounting mismatch")
  if audit.liveEntries != Fs2MaxEntries:
    fail("phase1 live entry count mismatch")
  if fsOpenHandleCount() != 0:
    fail("phase1 leaked descriptors")
  if freeFrameCount() != framesBefore:
    fail("phase1 leaked frames")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after phase1")
  if tssRsp0() != 0'u64:
    fail("TSS rsp0 not cleared after phase1")
  discard serial.writeString("FS2: phase1 entries=")
  writeU64(uint64(audit.liveEntries))
  discard serial.writeString(" usedBlocks=")
  writeU64(audit.usedBlocks)
  discard serial.writeString(" freeBlocks=")
  writeU64(audit.freeBlocks)
  discard serial.writeString(" creates=")
  writeU64(audit.creates)
  discard serial.writeString(" unlinks=")
  writeU64(audit.unlinks)
  discard serial.writeString(" writes=")
  writeU64(audit.writes)
  discard serial.writeString("\n")
  discard serial.writeString("KATANA: FS2 PHASE1 OK\n")
  katanaHalt()

proc phase2() =
  let owner = TaskId(0)
  fsResetCwdForTask(owner)
  var fd = 0
  var node = -999
  var st: FsStat
  var pathBuf: array[128, uint8]
  var plen = litBuf(pathBuf, "/persist/hello.txt")
  if fsResolveForTask(owner, addr pathBuf[0], plen, node) != fsOk:
    fail("persisted hello.txt missing")
  if fsNodeStat(node, st) != fsOk or st.kind != fkFile or st.size != 17'u64:
    fail("persisted hello.txt stat mismatch")
  if openLit(owner, "/persist/hello.txt", 0'u64, fd) != fsOk:
    fail("open persisted hello.txt failed")
  if readLit(owner, fd, "KATANA initramfs\n") != fsOk:
    fail("persisted hello.txt content mismatch")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("close persisted hello.txt failed")

  if openLit(owner, "/persist/note.txt", 0'u64, fd) != fsOk:
    fail("open persisted note.txt failed")
  if readLit(owner, fd, "KATANA writable\n") != fsOk:
    fail("persisted note.txt content mismatch")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("close persisted note.txt failed")
  readDirCheck(owner, "/persist",
    [(1'u64, "hello.txt"), (1'u64, "note.txt")])
  # No free entry slots remain; extend an existing persisted file instead.
  if openLit(owner, "/persist/note.txt", FsOpenReadWriteAccess, fd) != fsOk:
    fail("open persisted note for append failed")
  var newOff = 0'u64
  if fsSeekForTask(owner, fd, 0'i64, 2'u64, newOff) != fsOk or
      newOff != 16'u64:
    fail("seek persisted note end failed")
  if writeLit(owner, fd, "r2\n") != fsOk:
    fail("append persisted note failed")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("close appended note failed")
  if openLit(owner, "/persist/note.txt", 0'u64, fd) != fsOk:
    fail("reopen appended note failed")
  if readLit(owner, fd, "KATANA writable\nr2\n") != fsOk:
    fail("appended note content mismatch")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("close appended note read failed")

  var dirFd = 0
  if openLit(owner, "/persist", 0'u64, dirFd) != fsOk:
    fail("open persisted dir failed")
  if fsGetDentsForTask(owner, dirFd, addr dentBuf[0], 16'u64, newOff) != fsOk or
      newOff != 2'u64:
    fail("persisted dir listing count mismatch")
  expectDent(0, 1'u64, "hello.txt")
  expectDent(1, 1'u64, "note.txt")
  if fsCloseForTask(owner, dirFd) != fsOk:
    fail("close persisted dir failed")

  let audit = fs2Audit()
  if audit.liveEntries != Fs2MaxEntries:
    fail("phase2 live entries changed")
  if audit.usedBlocks != 2'u64 or audit.freeBlocks != Fs2DataSectors - 2'u64:
    fail("phase2 block accounting mismatch")
  if fsOpenHandleCount() != 0:
    fail("phase2 leaked descriptors")
  discard serial.writeString("FS2: phase2 entries=")
  writeU64(uint64(audit.liveEntries))
  discard serial.writeString(" usedBlocks=")
  writeU64(audit.usedBlocks)
  discard serial.writeString(" freeBlocks=")
  writeU64(audit.freeBlocks)
  discard serial.writeString(" reads=")
  writeU64(audit.reads)
  discard serial.writeString(" writes=")
  writeU64(audit.writes)
  discard serial.writeString("\n")
  discard serial.writeString("KATANA: FS2 OK\n")
  katanaHalt()

proc fs2TestVariant*(): int =
  when KatanaFs2Test >= 0:
    KatanaFs2Test
  else:
    -1

proc runFs2Test*(which: int) =
  if which != 1:
    fail("bad FS2 test variant")
  let mountErr = fsMountWritable()
  if mountErr != fsOk:
    fail("writable mount failed")
  if not fs2Mounted():
    fail("fs2Mounted false after mount")
  var probeBuf: array[128, uint8]
  let ppath = litBuf(probeBuf, "/persist")
  var node = -1
  let resolved = fsResolveForTask(TaskId(0), addr probeBuf[0], ppath, node)
  if resolved == fsOk:
    phase2()
  else:
    phase1()
