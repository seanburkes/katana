## Exec and writable-filesystem ELF self-test. Boot 1 copies the exec probe
## from the initramfs to a fresh KATFS2 disk, tests the file-backed loader and
## ring-3 SYS_SPAWN/SYS_EXEC paths, and leaves the probe plus its data file.
## Boot 2 (same binary, same data disk) verifies the persisted bytes and
## executes the probe again through both spawn and exec.

import ./memory
import ./paging
import ./exceptions
import ./elf
import ./fs
import ./fs2
import ./usermode
import ./tasks
import ./serial

const
  KatanaExecTest {.intdefine.} = -1
  CopyBufSize = 4096

var
  copyBuf: array[CopyBufSize, uint8]
  otherBuf: array[CopyBufSize, uint8]
  badHeader: array[64, uint8]

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: EXEC FAIL: ")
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

proc resolveStatic(owner: TaskId, s: static string, outNode: var int): FsError =
  var buf: array[128, uint8]
  let n = litBuf(buf, s)
  fsResolveForTask(owner, addr buf[0], n, outNode)

proc mkdirStatic(owner: TaskId, s: static string): FsError =
  var buf: array[128, uint8]
  let n = litBuf(buf, s)
  fsMkdirForTask(owner, addr buf[0], n)

proc unlinkStatic(owner: TaskId, s: static string): FsError =
  var buf: array[128, uint8]
  let n = litBuf(buf, s)
  fsUnlinkForTask(owner, addr buf[0], n)

proc chdirStatic(owner: TaskId, s: static string): FsError =
  var buf: array[128, uint8]
  let n = litBuf(buf, s)
  fsChdirForTask(owner, addr buf[0], n)

proc openStatic(owner: TaskId, s: static string, flags: uint64,
    outFd: var int): FsError =
  var buf: array[128, uint8]
  let n = litBuf(buf, s)
  fsOpenForTask(owner, addr buf[0], n, outFd, flags)

proc statStatic(owner: TaskId, s: static string, outStat: var FsStat): FsError =
  var node = -1
  let rerr = resolveStatic(owner, s, node)
  if rerr != fsOk:
    return rerr
  fsNodeStat(node, outStat)

proc copyFile(owner: TaskId, src, dst: static string) =
  var sfd = 0
  var dfd = 0
  if openStatic(owner, src, 0'u64, sfd) != fsOk:
    fail("copy source open failed")
  let oerr = openStatic(owner, dst,
    FsOpenWriteAccess or FsOpenCreate or FsOpenTruncate, dfd)
  if oerr != fsOk:
    discard fsCloseForTask(owner, sfd)
    fail("copy destination open failed")
  while true:
    var got = 0'u64
    if fsReadForTask(owner, sfd, addr copyBuf[0], uint64(CopyBufSize),
        got) != fsOk:
      fail("copy read failed")
    if got == 0'u64:
      break
    var wrote = 0'u64
    if fsWriteForTask(owner, dfd, addr copyBuf[0], got, wrote) != fsOk or
        wrote != got:
      fail("copy write failed")
  if fsCloseForTask(owner, dfd) != fsOk or
      fsCloseForTask(owner, sfd) != fsOk:
    fail("copy close failed")

proc filesEqual(owner: TaskId, a, b: static string): bool =
  var afd = 0
  var bfd = 0
  if openStatic(owner, a, 0'u64, afd) != fsOk:
    fail("compare first open failed")
  if openStatic(owner, b, 0'u64, bfd) != fsOk:
    discard fsCloseForTask(owner, afd)
    fail("compare second open failed")
  result = true
  while true:
    var an = 0'u64
    var bn = 0'u64
    if fsReadForTask(owner, afd, addr copyBuf[0], 512'u64, an) != fsOk or
        fsReadForTask(owner, bfd, addr otherBuf[0], 512'u64, bn) != fsOk:
      result = false
      break
    if an != bn:
      result = false
      break
    for i in 0 ..< int(an):
      if copyBuf[i] != otherBuf[i]:
        result = false
        break
    if not result:
      break
    if an == 0'u64:
      break
  if fsCloseForTask(owner, afd) != fsOk or
      fsCloseForTask(owner, bfd) != fsOk:
    fail("compare close failed")

proc writeFile(owner: TaskId, path: static string, src: ptr uint8,
    length: uint64) =
  var fd = 0
  if openStatic(owner, path,
      FsOpenWriteAccess or FsOpenCreate or FsOpenTruncate, fd) != fsOk:
    fail("writeFile open failed")
  var wrote = 0'u64
  if fsWriteForTask(owner, fd, src, length, wrote) != fsOk or wrote != length:
    fail("writeFile write failed")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("writeFile close failed")

proc makeBadElf(owner: TaskId) =
  for i in 0 ..< badHeader.len:
    badHeader[i] = uint8(ord('X'))
  writeFile(owner, "/work/bad.elf", addr badHeader[0],
    uint64(badHeader.len))

proc makeTruncatedElf(owner: TaskId) =
  var srcFd = 0
  if openStatic(owner, "/bin/execprobe", 0'u64, srcFd) != fsOk:
    fail("truncated source open failed")
  var got = 0'u64
  if fsReadForTask(owner, srcFd, addr copyBuf[0], 32'u64, got) != fsOk or
      got != 32'u64:
    fail("truncated source read failed")
  if fsCloseForTask(owner, srcFd) != fsOk:
    fail("truncated source close failed")
  writeFile(owner, "/work/trunc.elf", addr copyBuf[0], 32'u64)

proc makePaddedElf(owner: TaskId) =
  copyFile(owner, "/bin/execprobe", "/work/padded.elf")
  var fd = 0
  if openStatic(owner, "/work/padded.elf", FsOpenReadWriteAccess, fd) != fsOk:
    fail("padded open failed")
  var off = 0'u64
  if fsSeekForTask(owner, fd, 65535'i64, 0'u64, off) != fsOk or
      off != 65535'u64:
    fail("padded seek failed")
  var zero = 0'u8
  var wrote = 0'u64
  if fsWriteForTask(owner, fd, addr zero, 1'u64, wrote) != fsOk or
      wrote != 1'u64:
    fail("padded write failed")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("padded close failed")
  var st: FsStat
  if statStatic(owner, "/work/padded.elf", st) != fsOk or
      st.size != 65536'u64:
    fail("padded size mismatch")

proc dummyReader(ctx: pointer, offset: uint64, dst: ptr uint8,
    length: uint64): bool {.nimcall.} =
  discard ctx
  discard offset
  discard dst
  discard length
  false

proc compareNodeReads(owner: TaskId) =
  var aNode = -1
  var bNode = -1
  if resolveStatic(owner, "/work/execprobe", aNode) != fsOk or
      resolveStatic(owner, "/bin/execprobe", bNode) != fsOk:
    fail("readAt resolve failed")
  var st: FsStat
  if fsNodeStat(aNode, st) != fsOk or st.kind != fkFile:
    fail("readAt stat failed")
  var off = 0'u64
  while off < st.size:
    var want = 333'u64
    if want > st.size - off:
      want = st.size - off
    var an = 0'u64
    var bn = 0'u64
    if fsNodeReadAt(aNode, off, addr copyBuf[0], want, an) != fsOk or
        an != want:
      fail("readAt writable failed")
    if fsNodeReadAt(bNode, off, addr otherBuf[0], want, bn) != fsOk or
        bn != want:
      fail("readAt archive failed")
    for i in 0 ..< int(want):
      if copyBuf[i] != otherBuf[i]:
        fail("readAt content mismatch")
    off = off + want
  var tailN = 0'u64
  if fsNodeReadAt(aNode, st.size, addr copyBuf[0], 8'u64, tailN) != fsOk or
      tailN != 0'u64:
    fail("readAt EOF mismatch")

proc expectLoadOk(owner: TaskId, path: static string, label: string) =
  var buf: array[128, uint8]
  let n = litBuf(buf, path)
  var err = 0'u64
  var res = loadElfPathForTask(owner, addr buf[0], n, nil, 0, err)
  if err != 0'u64 or res.error != elfOk or res.aspace.rootPhys == 0'u64:
    fail(label)
  var aspace = res.aspace
  if destroyAddressSpace(aspace) != pgOk:
    fail("loader test address-space teardown failed")

proc expectLoadErr(owner: TaskId, path: static string, wantErr: uint64,
    label: string) =
  var buf: array[128, uint8]
  let n = litBuf(buf, path)
  var err = 0'u64
  var res = loadElfPathForTask(owner, addr buf[0], n, nil, 0, err)
  if err != wantErr:
    discard serial.writeString("EXEC: load err=")
    writeU64(err)
    discard serial.writeString(" want=")
    writeU64(wantErr)
    discard serial.writeString("\n")
    fail(label)
  if res.aspace.rootPhys != 0'u64:
    fail("failed load left an address space")

proc testLoaderModel(owner: TaskId) =
  let framesBefore = freeFrameCount()
  expectLoadOk(owner, "/work/execprobe", "writable ELF load failed")
  if freeFrameCount() != framesBefore:
    fail("writable load leaked frames")
  expectLoadOk(owner, "/bin/execprobe", "archive ELF load failed")
  expectLoadOk(owner, "/work/padded.elf", "padded 64KiB ELF load failed")
  if freeFrameCount() != framesBefore:
    fail("archive/padded load leaked frames")
  expectLoadErr(owner, "/work/bad.elf", SysErrInval,
    "malformed writable ELF not EINVAL")
  expectLoadErr(owner, "/work/trunc.elf", SysErrInval,
    "truncated writable ELF not EINVAL")
  expectLoadErr(owner, "/work", SysErrIsDir, "directory exec not EISDIR")
  expectLoadErr(owner, "/work/missing.elf", SysErrNoEnt,
    "missing exec not ENOENT")
  let big = loadElf64Reader(dummyReader, nil, MaxElfImageBytes + 1'u64,
    nil, 0)
  if big.error != elfTooLarge or big.aspace.rootPhys != 0'u64:
    fail("oversized reader image not rejected")
  if freeFrameCount() != framesBefore:
    fail("loader error paths leaked frames")

proc setArg(args: var array[MaxElfArgc, ElfArg], idx: int,
    s: static string) =
  if idx < 0 or idx >= MaxElfArgc or s.len > MaxElfArgLen:
    fail("bad test argument")
  args[idx].length = uint64(s.len)
  for i in 0 ..< s.len:
    args[idx].bytes[i] = uint8(ord(s[i]))

proc spawnChild(path: static string,
    args: var array[MaxElfArgc, ElfArg], argc: int): TaskId =
  var buf: array[128, uint8]
  let n = litBuf(buf, path)
  var err = 0'u64
  let id = spawnPathForTask(TaskId(0), addr buf[0], n,
    cast[ptr UncheckedArray[ElfArg]](addr args[0]), argc, err)
  if id == 0'u32:
    discard serial.writeString("EXEC: spawn err=")
    writeU64(err)
    discard serial.writeString("\n")
    fail("child spawn failed")
  id

proc waitAndReap(id: TaskId, label: string) =
  var spins = 0
  while taskState(id) != tsDone:
    taskYield()
    inc spins
    if spins > 2_000_000:
      fail(label)
  var status = 0'u64
  if not taskReap(id, status):
    fail("child reap failed")
  if status != 0'u64:
    discard serial.writeString("EXEC: child status=")
    writeU64(status)
    discard serial.writeString("\n")
    fail(label)

proc runPlainWritable() =
  var args: array[MaxElfArgc, ElfArg]
  setArg(args, 0, "plain")
  setArg(args, 1, "writable")
  let id = spawnChild("/work/execprobe", args, 2)
  waitAndReap(id, "plain writable child did not exit cleanly")

proc runUserSpawnWritable() =
  var args: array[MaxElfArgc, ElfArg]
  setArg(args, 0, "spawn")
  setArg(args, 1, "/work/execprobe")
  setArg(args, 2, "plain")
  setArg(args, 3, "spawned")
  let id = spawnChild("/work/execprobe", args, 4)
  waitAndReap(id, "SYS_SPAWN writable child did not exit cleanly")

proc runExecChain() =
  var args: array[MaxElfArgc, ElfArg]
  setArg(args, 0, "chain")
  setArg(args, 1, "/work/execprobe")
  let id = spawnChild("/bin/execprobe", args, 2)
  waitAndReap(id, "exec chain child did not exit cleanly")

proc checkExecData(owner: TaskId) =
  var fd = 0
  if openStatic(owner, "/work/execdata.txt", 0'u64, fd) != fsOk:
    fail("execdata open failed")
  var got = 0'u64
  if fsReadForTask(owner, fd, addr copyBuf[0], 16'u64, got) != fsOk or
      got != 8'u64:
    fail("execdata size mismatch")
  for i in 0 ..< 8:
    if copyBuf[i] != uint8(ord("EXECDATA"[i])):
      fail("execdata content mismatch")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("execdata close failed")

proc printSummary(phaseStr: static string, entries, usedBlocks, spawns, execs,
    execFaults, waits: uint64) =
  discard serial.writeString("EXEC: ")
  discard serial.writeString(phaseStr)
  discard serial.writeString(" entries=")
  writeU64(entries)
  discard serial.writeString(" usedBlocks=")
  writeU64(usedBlocks)
  discard serial.writeString(" spawns=")
  writeU64(spawns)
  discard serial.writeString(" execs=")
  writeU64(execs)
  discard serial.writeString(" execFaults=")
  writeU64(execFaults)
  discard serial.writeString(" waits=")
  writeU64(waits)
  discard serial.writeString("\n")

proc phase1(owner: TaskId) =
  let framesBefore = freeFrameCount()
  let userBefore = userAuditSnapshot()
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt before exec phase1")
  if mkdirStatic(owner, "/work") != fsOk:
    fail("mkdir /work failed")
  copyFile(owner, "/bin/execprobe", "/work/execprobe")
  if not filesEqual(owner, "/work/execprobe", "/bin/execprobe"):
    fail("copied execprobe does not match archive")
  makeBadElf(owner)
  makeTruncatedElf(owner)
  makePaddedElf(owner)
  compareNodeReads(owner)
  testLoaderModel(owner)
  if unlinkStatic(owner, "/work/padded.elf") != fsOk:
    fail("unlink padded.elf failed")

  runPlainWritable()
  runUserSpawnWritable()
  runExecChain()
  if unlinkStatic(owner, "/work/bad.elf") != fsOk or
      unlinkStatic(owner, "/work/trunc.elf") != fsOk:
    fail("cleanup temp ELF unlink failed")
  checkExecData(owner)

  let userAfter = userAuditSnapshot()
  let spawns = userAfter.spawns - userBefore.spawns
  let execs = userAfter.execs - userBefore.execs
  let execFaults = userAfter.execFaults - userBefore.execFaults
  let waits = userAfter.waits - userBefore.waits
  if spawns != 1'u64:
    fail("phase1 SYS_SPAWN audit mismatch")
  if execs != 1'u64:
    fail("phase1 SYS_EXEC audit mismatch")
  if execFaults != 6'u64:
    fail("phase1 SYS_EXEC failure audit mismatch")
  if waits != 1'u64:
    fail("phase1 SYS_WAIT audit mismatch")
  if taskCount() != 1:
    fail("phase1 left tasks behind")
  if fsOpenHandleCount() != 0:
    fail("phase1 leaked descriptors")
  if freeFrameCount() != framesBefore:
    fail("phase1 leaked frames")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after phase1")
  if tssRsp0() != 0'u64:
    fail("TSS rsp0 not cleared after phase1")
  if chdirStatic(owner, "/") != fsOk:
    fail("phase1 cwd reset failed")

  var st: FsStat
  if statStatic(owner, "/work/execprobe", st) != fsOk:
    fail("phase1 execprobe stat failed")
  let probeBlocks = (st.size + 511'u64) div 512'u64
  let audit = fs2Audit()
  if audit.liveEntries != 3:
    fail("phase1 live entry count mismatch")
  if audit.usedBlocks != probeBlocks + 1'u64:
    fail("phase1 block accounting mismatch")
  printSummary("phase1", uint64(audit.liveEntries), audit.usedBlocks, spawns,
    execs, execFaults, waits)
  discard serial.writeString("KATANA: EXEC PHASE1 OK\n")
  katanaHalt()

proc phase2(owner: TaskId) =
  let framesBefore = freeFrameCount()
  let userBefore = userAuditSnapshot()
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt before exec phase2")
  var st: FsStat
  if statStatic(owner, "/work/execprobe", st) != fsOk:
    fail("persisted execprobe missing")
  var archSt: FsStat
  if statStatic(owner, "/bin/execprobe", archSt) != fsOk or
      st.size != archSt.size:
    fail("persisted execprobe size mismatch")
  if not filesEqual(owner, "/work/execprobe", "/bin/execprobe"):
    fail("persisted execprobe bytes differ from archive")
  checkExecData(owner)
  compareNodeReads(owner)

  makeBadElf(owner)
  var args: array[MaxElfArgc, ElfArg]
  setArg(args, 0, "plain")
  setArg(args, 1, "persisted")
  let plainId = spawnChild("/work/execprobe", args, 2)
  waitAndReap(plainId, "persisted plain child did not exit cleanly")
  setArg(args, 0, "chain")
  setArg(args, 1, "/work/execprobe")
  let chainId = spawnChild("/bin/execprobe", args, 2)
  waitAndReap(chainId, "persisted exec chain did not exit cleanly")
  if unlinkStatic(owner, "/work/bad.elf") != fsOk:
    fail("phase2 bad.elf unlink failed")
  checkExecData(owner)

  let userAfter = userAuditSnapshot()
  let spawns = userAfter.spawns - userBefore.spawns
  let execs = userAfter.execs - userBefore.execs
  let execFaults = userAfter.execFaults - userBefore.execFaults
  let waits = userAfter.waits - userBefore.waits
  if spawns != 0'u64 or waits != 0'u64:
    fail("phase2 unexpected SYS_SPAWN/SYS_WAIT audit")
  if execs != 1'u64 or execFaults != 6'u64:
    fail("phase2 SYS_EXEC audit mismatch")
  if taskCount() != 1:
    fail("phase2 left tasks behind")
  if fsOpenHandleCount() != 0:
    fail("phase2 leaked descriptors")
  if freeFrameCount() != framesBefore:
    fail("phase2 leaked frames")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after phase2")
  if tssRsp0() != 0'u64:
    fail("TSS rsp0 not cleared after phase2")

  let probeBlocks = (st.size + 511'u64) div 512'u64
  let audit = fs2Audit()
  if audit.liveEntries != 3:
    fail("phase2 live entry count mismatch")
  if audit.usedBlocks != probeBlocks + 1'u64:
    fail("phase2 block accounting mismatch")
  printSummary("phase2", uint64(audit.liveEntries), audit.usedBlocks, spawns,
    execs, execFaults, waits)
  discard serial.writeString("KATANA: EXEC OK\n")
  katanaHalt()

proc execTestVariant*(): int =
  when KatanaExecTest >= 0:
    KatanaExecTest
  else:
    -1

proc runExecTest*(which: int) =
  if which != 1:
    fail("bad EXEC test variant")
  let mountErr = fsMountWritable()
  if mountErr != fsOk:
    fail("writable mount failed")
  if not fs2Mounted():
    fail("fs2Mounted false after mount")
  let owner = TaskId(0)
  fsResetCwdForTask(owner)
  var node = -1
  let rerr = resolveStatic(owner, "/work/execprobe", node)
  if rerr == fsOk:
    phase2(owner)
  elif rerr == fsNotFound:
    phase1(owner)
  else:
    fail("phase probe failed")
