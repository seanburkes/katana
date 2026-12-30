## KATFS2 block-cache self-test: pure model checks for LRU, dirty eviction,
## write-back, flush failure/retry, and stats; then a real KATFS2 VFS write/read
## cycle asserting cache audit counters and final image content.

import ./memory
import ./exceptions
import ./blockcache
import ./fs
import ./fs2
import ./usermode
import ./tasks
import ./serial

const
  KatanaCacheTest {.intdefine.} = -1
  FakeSectorCount = 64
  FileSize = 900
  FilePattern = "CACHE\n"

var
  fakeDisk: array[FakeSectorCount, array[BlockCacheSectorSize, uint8]]
  fakeReadCalls: uint64 = 0'u64
  fakeWriteCalls: uint64 = 0'u64
  fakeFailWriteSector: int64 = -1
  modelCache: BlockCache

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc fail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: CACHE FAIL: ")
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

proc fakeRead(ctx: pointer, sector: uint64, dst: ptr uint8): bool {.nimcall.} =
  discard ctx
  if sector >= uint64(FakeSectorCount) or dst.isNil:
    return false
  fakeReadCalls = fakeReadCalls + 1'u64
  let d = cast[ptr UncheckedArray[uint8]](dst)
  for i in 0 ..< BlockCacheSectorSize:
    d[i] = fakeDisk[int(sector)][i]
  true

proc fakeWrite(ctx: pointer, sector: uint64, src: ptr uint8): bool {.nimcall.} =
  discard ctx
  if sector >= uint64(FakeSectorCount) or src.isNil:
    return false
  if fakeFailWriteSector >= 0 and sector == uint64(fakeFailWriteSector):
    return false
  fakeWriteCalls = fakeWriteCalls + 1'u64
  let s = cast[ptr UncheckedArray[uint8]](src)
  for i in 0 ..< BlockCacheSectorSize:
    fakeDisk[int(sector)][i] = s[i]
  true

proc fillBuf(buf: var array[BlockCacheSectorSize, uint8], value: uint8) =
  for i in 0 ..< BlockCacheSectorSize:
    buf[i] = value

proc expectBuf(buf: var array[BlockCacheSectorSize, uint8], value: uint8,
    label: string) =
  for i in 0 ..< BlockCacheSectorSize:
    if buf[i] != value:
      discard serial.writeString("CACHE: bad data: ")
      discard serial.writeString(label)
      discard serial.writeString("\n")
      fail("cache data mismatch")

proc expectDiskSector(sector: int, value: uint8, label: string) =
  for i in 0 ..< BlockCacheSectorSize:
    if fakeDisk[sector][i] != value:
      discard serial.writeString("CACHE: bad backend: ")
      discard serial.writeString(label)
      discard serial.writeString("\n")
      fail("cache backend mismatch")

proc testModel() =
  for s in 0 ..< FakeSectorCount:
    for i in 0 ..< BlockCacheSectorSize:
      fakeDisk[s][i] = uint8(0xA0 + (s mod 16))
  fakeReadCalls = 0'u64
  fakeWriteCalls = 0'u64
  fakeFailWriteSector = -1
  cacheInit(modelCache, nil, fakeRead, fakeWrite)

  var buf: array[BlockCacheSectorSize, uint8]
  # Read miss then hit: backend read only once.
  fillBuf(buf, 0'u8)
  if not cacheRead(modelCache, 0'u64, addr buf[0]):
    fail("read miss failed")
  expectBuf(buf, uint8(0xA0), "read-miss")
  if not cacheRead(modelCache, 0'u64, addr buf[0]):
    fail("read hit failed")
  expectBuf(buf, uint8(0xA0), "read-hit")
  var st = cacheStats(modelCache)
  if st.hits != 1'u64 or st.misses != 1'u64 or fakeReadCalls != 1'u64:
    fail("read hit/miss stats mismatch")

  # LRU: fill 8 slots, touch sector 0, then insert sector 8; sector 1 is the
  # oldest and must be evicted while sector 0 stays cached.
  cacheReset(modelCache)
  fakeReadCalls = 0'u64
  fakeWriteCalls = 0'u64
  for s in 0'u64 ..< uint64(BlockCacheSlots):
    if not cacheRead(modelCache, s, addr buf[0]):
      fail("LRU fill failed")
  if not cacheRead(modelCache, 0'u64, addr buf[0]):
    fail("LRU touch failed")
  if not cacheRead(modelCache, 8'u64, addr buf[0]):
    fail("LRU insert failed")
  if not cacheRead(modelCache, 0'u64, addr buf[0]):
    fail("LRU evicted touched sector")
  if not cacheRead(modelCache, 1'u64, addr buf[0]):
    fail("LRU reload failed")
  st = cacheStats(modelCache)
  if st.hits != 2'u64 or st.misses != 10'u64 or
      st.evictions != 2'u64 or fakeReadCalls != 10'u64:
    fail("LRU stats mismatch")

  # Dirty eviction writes the victim to the backend before reuse.
  cacheReset(modelCache)
  fakeReadCalls = 0'u64
  fakeWriteCalls = 0'u64
  fillBuf(buf, 0'u8)
  for s in 10 .. 20:
    fakeDisk[s][0] = 0'u8
  fillBuf(buf, 0xAB'u8)
  if not cacheWrite(modelCache, 10'u64, addr buf[0]):
    fail("dirty write failed")
  if fakeWriteCalls != 0'u64:
    fail("write-back happened before eviction")
  for s in 11'u64 .. 18'u64:
    fillBuf(buf, uint8(0xB0 + int(s)))
    if not cacheWrite(modelCache, s, addr buf[0]):
      fail("dirty fill failed")
  expectDiskSector(10, 0xAB'u8, "dirty-evict")
  st = cacheStats(modelCache)
  if st.writebacks != 1'u64 or st.evictions != 1'u64 or
      fakeWriteCalls != 1'u64 or cacheDirtyCount(modelCache) != 8:
    fail("dirty eviction stats mismatch")
  if not cacheFlush(modelCache):
    fail("flush failed")
  for s in 11 .. 18:
    expectDiskSector(s, uint8(0xB0 + s), "flush")
  st = cacheStats(modelCache)
  if st.writebacks != 9'u64 or st.flushes != 1'u64 or
      fakeWriteCalls != 9'u64 or cacheDirtyCount(modelCache) != 0:
    fail("flush stats mismatch")

  # Failed flush leaves dirty state for retry.
  cacheReset(modelCache)
  fakeWriteCalls = 0'u64
  fillBuf(buf, 0x55'u8)
  if not cacheWrite(modelCache, 20'u64, addr buf[0]):
    fail("retry write 20 failed")
  fillBuf(buf, 0x66'u8)
  if not cacheWrite(modelCache, 21'u64, addr buf[0]):
    fail("retry write 21 failed")
  fakeFailWriteSector = 20
  if cacheFlush(modelCache):
    fail("flush succeeded despite write failure")
  if cacheDirtyCount(modelCache) != 2:
    fail("failed flush lost dirty state")
  fakeFailWriteSector = -1
  if not cacheFlush(modelCache):
    fail("flush retry failed")
  expectDiskSector(20, 0x55'u8, "retry-20")
  expectDiskSector(21, 0x66'u8, "retry-21")
  st = cacheStats(modelCache)
  if st.flushes != 1'u64 or st.writebacks != 2'u64 or
      cacheDirtyCount(modelCache) != 0:
    fail("retry flush stats mismatch")

  discard serial.writeString("CACHE: model ok\n")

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

proc fillFile(buf: var array[FileSize, uint8]) =
  for i in 0 ..< FileSize:
    buf[i] = uint8(ord(FilePattern[i mod FilePattern.len]))

proc readFileCheck(owner: TaskId, label: string) =
  var fd = 0
  if openLit(owner, "/cache/file", 0'u64, fd) != fsOk:
    fail(label)
  var buf: array[FileSize, uint8]
  var got = 0'u64
  if fsReadForTask(owner, fd, addr buf[0], uint64(FileSize), got) != fsOk or
      got != uint64(FileSize):
    fail(label)
  # Check bytes against the repeating pattern.
  for i in 0 ..< FileSize:
    if buf[i] != uint8(ord(FilePattern[i mod FilePattern.len])):
      fail(label)
  if fsCloseForTask(owner, fd) != fsOk:
    fail(label)

proc testVfs() =
  let owner = TaskId(0)
  fsResetCwdForTask(owner)
  let mountErr = fsMountWritable()
  if mountErr != fsOk:
    fail("writable mount failed")
  if not fs2Mounted():
    fail("KATFS2 not mounted")
  let framesBefore = freeFrameCount()
  let auditBefore = fs2Audit()
  if mkdirLit(owner, "/cache") != fsOk:
    fail("mkdir /cache failed")
  var fd = 0
  if openLit(owner, "/cache/file", FsOpenWriteAccess or FsOpenCreate or
      FsOpenTruncate, fd) != fsOk:
    fail("create /cache/file failed")
  var data: array[FileSize, uint8]
  fillFile(data)
  var wrote = 0'u64
  if fsWriteForTask(owner, fd, addr data[0], uint64(FileSize), wrote) != fsOk or
      wrote != uint64(FileSize):
    fail("write /cache/file failed")
  if fsCloseForTask(owner, fd) != fsOk:
    fail("close /cache/file failed")
  readFileCheck(owner, "first cached read failed")
  let auditMid = fs2Audit()
  readFileCheck(owner, "second cached read failed")
  let auditAfter = fs2Audit()
  if auditAfter.cacheHits <= auditMid.cacheHits or
      auditAfter.cacheHits <= auditBefore.cacheHits:
    fail("cached read did not hit")
  if auditAfter.cacheMisses <= auditBefore.cacheMisses or
      auditAfter.cacheWritebacks <= auditBefore.cacheWritebacks or
      auditAfter.cacheEvictions <= auditBefore.cacheEvictions or
      auditAfter.cacheFlushes <= auditBefore.cacheFlushes:
    fail("cache audit counters did not advance")
  if fsOpenHandleCount() != 0:
    fail("cache test leaked descriptors")
  if taskCount() != 1:
    fail("cache test left tasks behind")
  if freeFrameCount() != framesBefore:
    fail("cache test leaked frames")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt after cache test")
  if tssRsp0() != 0'u64:
    fail("TSS rsp0 not cleared after cache test")
  discard serial.writeString("CACHE: vfs ok\n")
  discard serial.writeString("CACHE: summary hits=")
  writeU64(auditAfter.cacheHits)
  discard serial.writeString(" misses=")
  writeU64(auditAfter.cacheMisses)
  discard serial.writeString(" writebacks=")
  writeU64(auditAfter.cacheWritebacks)
  discard serial.writeString(" evictions=")
  writeU64(auditAfter.cacheEvictions)
  discard serial.writeString(" flushes=")
  writeU64(auditAfter.cacheFlushes)
  discard serial.writeString("\n")
  discard serial.writeString("KATANA: CACHE OK\n")
  katanaHalt()

proc cacheTestVariant*(): int =
  when KatanaCacheTest >= 0:
    KatanaCacheTest
  else:
    -1

proc runCacheTest*() =
  if not userModeInitialized():
    fail("user mode not initialized")
  if not taskAllStackCanariesIntact():
    fail("stack canary corrupt before cache test")
  testModel()
  testVfs()
