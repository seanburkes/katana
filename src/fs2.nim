## KATFS2: fixed-capacity writable filesystem on the dedicated virtio-blk data
## disk. Metadata lives in a superblock, 32 fixed 128-byte path entries, and a
## block bitmap; file contents occupy contiguous extents in the data area. A
## fixed redo journal at the end of the disk records metadata and data sector
## writes so a crash can be recovered idempotently on the next mount.

import ./blockdev
import ./blockcache
import ./virtioblk
import ./timer

const
  Fs2SectorSize* = 512
  Fs2TotalSectors* = 32768'u64
  Fs2MaxEntries* = 32
  Fs2EntrySize* = 128
  Fs2MaxPathChars* = 39
  Fs2PathFieldSize* = 40
  Fs2MaxFileSectors* = 128'u64
  Fs2MaxFileBytes* = Fs2MaxFileSectors * Fs2SectorSize
  Fs2DataStartSector* = 17'u64
  Fs2JournalSectors* = 256'u64
  Fs2JournalStartSector* = Fs2TotalSectors - Fs2JournalSectors
  Fs2DataSectors* = Fs2JournalStartSector - Fs2DataStartSector

  EntriesStartSector = 1'u64
  EntriesSectors = 8'u64
  BitmapStartSector = 9'u64
  BitmapSectors = 8'u64
  BitmapBufSize = 8 * 512
  DataStartSector = Fs2DataStartSector
  DataSectors = Fs2DataSectors

  JournalHeaderSector = Fs2JournalStartSector
  JournalDescriptorStartSector = Fs2JournalStartSector + 1'u64
  JournalDescriptorSectors = 3'u64
  JournalPayloadStartSector = Fs2JournalStartSector + 4'u64
  JournalMaxEntries = int(JournalDescriptorSectors) * Fs2SectorSize div 8
  JournalVersion = 1'u32
  JournalHeaderMagicOffset = 0
  JournalHeaderVersionOffset = 8
  JournalHeaderCountOffset = 12
  JournalHeaderChecksumOffset = 16
  JournalHeaderReservedOffset = 24
  FnvOffsetBasis = 14695981039346656037'u64
  FnvPrime = 1099511628211'u64

  KindFree* = 0'u32
  KindFile* = 1'u32
  KindDir* = 2'u32
  KindUnlinked* = 3'u32
  KindSymlink* = 4'u32
  KindHardlink* = 5'u32
  Fs2MaxSymlinkBytes* = 127

  SuperVersionOffset = 8'u64
  SuperSectorSizeOffset = 12'u64
  SuperTotalSectorsOffset = 16'u64
  SuperEntryCapOffset = 24'u64
  SuperEntrySizeOffset = 28'u64
  SuperEntriesStartOffset = 32'u64
  SuperBitmapStartOffset = 40'u64
  SuperDataStartOffset = 48'u64
  SuperDataCountOffset = 56'u64
  SuperJournalStartOffset = 64'u64
  SuperJournalSectorsOffset = 72'u64

  EntKindOffset = 0
  EntPathLenOffset = 4
  EntSizeOffset = 8
  EntExtentStartOffset = 16
  EntExtentSectorsOffset = 24
  EntPathOffset = 32
  EntLinkCountOffset = 72
  EntLinkTargetOffset = 76
  EntModeOffset = 80
  EntPad1Offset = 82
  EntUidOffset = 84
  EntGidOffset = 88
  EntPad2Offset = 92
  EntAtimeOffset = 96
  EntMtimeOffset = 104
  EntCtimeOffset = 112
  EntReservedOffset = 120
  EntReservedSize = 8
  Fs2PermMask* = 0x1FF'u32

type
  Fs2Error* = enum
    f2Ok,
    f2NoDevice,
    f2InitFailed,
    f2NotMounted,
    f2IoError,
    f2BadSuperblock,
    f2BadGeometry,
    f2BadEntry,
    f2BadPath,
    f2DuplicatePath,
    f2NotEmpty,
    f2Busy,
    f2NameTooLong,
    f2InvalidRename,
    f2BadBitmap,
    f2BadExtent,
    f2Overlap,
    f2BadJournal,
    f2NotFound,
    f2Exists,
    f2IsDir,
    f2NotDir,
    f2ReadOnly,
    f2NoSpace,
    f2TooBig,
    f2BadHandle,
    f2FlushFailed

  Fs2Audit* = object
    reads*: uint64
    readCalls*: uint64
    writes*: uint64
    writeCalls*: uint64
    creates*: uint64
    unlinks*: uint64
    renames*: uint64
    rmdirs*: uint64
    symlinks*: uint64
    hardlinks*: uint64
    chmods*: uint64
    chowns*: uint64
    utimes*: uint64
    truncates*: uint64
    allocs*: uint64
    frees*: uint64
    flushes*: uint64
    journalCommits*: uint64
    journalReplays*: uint64
    journalRecoveredSectors*: uint64
    journalErrors*: uint64
    cacheHits*: uint64
    cacheMisses*: uint64
    cacheWritebacks*: uint64
    cacheEvictions*: uint64
    cacheFlushes*: uint64
    ioErrors*: uint64
    usedBlocks*: uint64
    freeBlocks*: uint64
    liveEntries*: int

  Fs2CrashPoint* = enum
    cpNone,
    cpBeforeCommit,
    cpAfterCommit,
    cpMidCheckpoint

var
  dataDev: VirtioBlkDevice
  sectorCache: BlockCache
  mountedValue = false
  superBuf: array[Fs2SectorSize, uint8]
  entryBuf: array[Fs2MaxEntries * Fs2EntrySize, uint8]
  bitmapBuf: array[BitmapBufSize, uint8]
  refs: array[Fs2MaxEntries, uint32]
  ioBuf: array[Fs2SectorSize, uint8]
  txnEntryBackup: array[Fs2MaxEntries * Fs2EntrySize, uint8]
  txnBitmapBackup: array[BitmapBufSize, uint8]
  txnUsedBlocksBackup: uint64 = 0'u64
  txnFreeCountBackup: uint64 = 0'u64
  journalHeaderBuf: array[Fs2SectorSize, uint8]
  journalDescBuf: array[int(JournalDescriptorSectors) * Fs2SectorSize, uint8]
  txnTargets: array[JournalMaxEntries, uint64]
  txnActive = false
  txnEntryCount = 0
  crashPointValue = cpNone
  crashCountdownValue = 1

  readBytesValue {.volatile.}: uint64 = 0
  readCallsValue {.volatile.}: uint64 = 0
  writeBytesValue {.volatile.}: uint64 = 0
  writeCallsValue {.volatile.}: uint64 = 0
  createCountValue {.volatile.}: uint64 = 0
  unlinkCountValue {.volatile.}: uint64 = 0
  renameCountValue {.volatile.}: uint64 = 0
  rmdirCountValue {.volatile.}: uint64 = 0
  symlinkCountValue {.volatile.}: uint64 = 0
  hardlinkCountValue {.volatile.}: uint64 = 0
  chmodCountValue {.volatile.}: uint64 = 0
  chownCountValue {.volatile.}: uint64 = 0
  utimeCountValue {.volatile.}: uint64 = 0
  truncateCountValue {.volatile.}: uint64 = 0
  allocCountValue {.volatile.}: uint64 = 0
  freeCountValue {.volatile.}: uint64 = 0
  flushCountValue {.volatile.}: uint64 = 0
  journalCommitCountValue {.volatile.}: uint64 = 0
  journalReplayCountValue {.volatile.}: uint64 = 0
  journalRecoveredSectorCountValue {.volatile.}: uint64 = 0
  journalErrorCountValue {.volatile.}: uint64 = 0
  ioErrorCountValue {.volatile.}: uint64 = 0
  usedBlocksValue {.volatile.}: uint64 = 0

proc cacheReadBackend(ctx: pointer, sector: uint64,
    dst: ptr uint8): bool {.nimcall.} =
  discard ctx
  blockdevReadSector(dataDev, sector, dst) == bdOk

proc cacheWriteBackend(ctx: pointer, sector: uint64,
    src: ptr uint8): bool {.nimcall.} =
  discard ctx
  blockdevWriteSector(dataDev, sector, src) == bdOk

proc cacheReadSector(dev: var VirtioBlkDevice, sector: uint64,
    buf: pointer): BlockDevError =
  discard dev
  if cacheRead(sectorCache, sector, cast[ptr uint8](buf)):
    bdOk
  else:
    bdIoFailed

proc cacheWriteSector(dev: var VirtioBlkDevice, sector: uint64,
    buf: pointer): BlockDevError =
  discard dev
  if cacheWrite(sectorCache, sector, cast[ptr uint8](buf)):
    bdOk
  else:
    bdIoFailed

proc byteAt(buf: ptr uint8, off: int): uint8 {.inline.} =
  cast[ptr UncheckedArray[uint8]](buf)[off]

proc setByteAt(buf: ptr uint8, off: int, value: uint8) {.inline.} =
  cast[ptr UncheckedArray[uint8]](buf)[off] = value

proc rd16(buf: ptr uint8, off: uint64): uint16 {.inline.} =
  uint16(byteAt(buf, int(off))) or
    (uint16(byteAt(buf, int(off + 1'u64))) shl 8)

proc wr16(buf: ptr uint8, off: uint64, value: uint16) =
  setByteAt(buf, int(off), uint8(value and 0xFF'u16))
  setByteAt(buf, int(off) + 1, uint8((value shr 8) and 0xFF'u16))

proc rd32(buf: ptr uint8, off: uint64): uint32 {.inline.} =
  uint32(byteAt(buf, int(off))) or
    (uint32(byteAt(buf, int(off + 1'u64))) shl 8) or
    (uint32(byteAt(buf, int(off + 2'u64))) shl 16) or
    (uint32(byteAt(buf, int(off + 3'u64))) shl 24)

proc rd64(buf: ptr uint8, off: uint64): uint64 {.inline.} =
  uint64(rd32(buf, off)) or (uint64(rd32(buf, off + 4'u64)) shl 32)

proc wr32(buf: ptr uint8, off: uint64, value: uint32) =
  for i in 0 ..< 4:
    setByteAt(buf, int(off) + i, uint8((value shr (i * 8)) and 0xFF'u32))

proc wr64(buf: ptr uint8, off: uint64, value: uint64) =
  for i in 0 ..< 8:
    setByteAt(buf, int(off) + i, uint8((value shr (i * 8)) and 0xFF'u64))

proc entryPtr(index: int): ptr uint8 {.inline.} =
  cast[ptr uint8](addr entryBuf[index * Fs2EntrySize])

proc entryKindRaw(index: int): uint32 {.inline.} =
  rd32(entryPtr(index), EntKindOffset)

proc entryPathLenRaw(index: int): int {.inline.} =
  int(rd32(entryPtr(index), EntPathLenOffset))

proc entrySizeRaw(index: int): uint64 {.inline.} =
  rd64(entryPtr(index), EntSizeOffset)

proc entryExtentStartRaw(index: int): uint64 {.inline.} =
  rd64(entryPtr(index), EntExtentStartOffset)

proc entryExtentSectorsRaw(index: int): uint64 {.inline.} =
  rd64(entryPtr(index), EntExtentSectorsOffset)

proc entryPathByteRaw(index: int, pos: int): uint8 {.inline.} =
  byteAt(entryPtr(index), EntPathOffset + pos)

proc entryLinkCountRaw(index: int): uint32 {.inline.} =
  rd32(entryPtr(index), EntLinkCountOffset)

proc entryLinkTargetRaw(index: int): uint32 {.inline.} =
  rd32(entryPtr(index), EntLinkTargetOffset)

proc entryModeRaw(index: int): uint16 {.inline.} =
  rd16(entryPtr(index), EntModeOffset)

proc entryUidRaw(index: int): uint32 {.inline.} =
  rd32(entryPtr(index), EntUidOffset)

proc entryGidRaw(index: int): uint32 {.inline.} =
  rd32(entryPtr(index), EntGidOffset)

proc entryAtimeRaw(index: int): uint64 {.inline.} =
  rd64(entryPtr(index), EntAtimeOffset)

proc entryMtimeRaw(index: int): uint64 {.inline.} =
  rd64(entryPtr(index), EntMtimeOffset)

proc entryCtimeRaw(index: int): uint64 {.inline.} =
  rd64(entryPtr(index), EntCtimeOffset)

proc setEntryMode(index: int, value: uint16) {.inline.} =
  wr16(entryPtr(index), EntModeOffset, value)

proc setEntryUid(index: int, value: uint32) {.inline.} =
  wr32(entryPtr(index), EntUidOffset, value)

proc setEntryGid(index: int, value: uint32) {.inline.} =
  wr32(entryPtr(index), EntGidOffset, value)

proc setEntryAtime(index: int, value: uint64) {.inline.} =
  wr64(entryPtr(index), EntAtimeOffset, value)

proc setEntryMtime(index: int, value: uint64) {.inline.} =
  wr64(entryPtr(index), EntMtimeOffset, value)

proc setEntryCtime(index: int, value: uint64) {.inline.} =
  wr64(entryPtr(index), EntCtimeOffset, value)

proc nowNs(): uint64 {.inline.} =
  timer.uptimeNs()

proc setEntryMeta(index: int, mode, uid, gid: uint32, timestamp: uint64) =
  setEntryMode(index, uint16(mode))
  setEntryUid(index, uid)
  setEntryGid(index, gid)
  setEntryAtime(index, timestamp)
  setEntryMtime(index, timestamp)
  setEntryCtime(index, timestamp)

proc setEntryPathLen(index: int, value: uint32) {.inline.} =
  wr32(entryPtr(index), EntPathLenOffset, value)

proc setEntryLinkCount(index: int, value: uint32) {.inline.} =
  wr32(entryPtr(index), EntLinkCountOffset, value)

proc setEntryLinkTarget(index: int, value: uint32) {.inline.} =
  wr32(entryPtr(index), EntLinkTargetOffset, value)

proc setEntrySize(index: int, value: uint64) {.inline.} =
  wr64(entryPtr(index), EntSizeOffset, value)

proc setEntryExtent(index: int, start, sectors: uint64) =
  wr64(entryPtr(index), EntExtentStartOffset, start)
  wr64(entryPtr(index), EntExtentSectorsOffset, sectors)

proc zeroEntry(index: int) =
  let p = entryPtr(index)
  for i in 0 ..< Fs2EntrySize:
    setByteAt(p, i, 0'u8)

proc setEntryPath(index: int, path: ptr uint8, pathLen: int) =
  setEntryPathLen(index, uint32(pathLen))
  let e = entryPtr(index)
  for k in 0 ..< Fs2PathFieldSize:
    setByteAt(e, EntPathOffset + k, 0'u8)
  for k in 0 ..< pathLen:
    setByteAt(e, EntPathOffset + k, byteAt(path, k))

proc isPathKind(kind: uint32): bool {.inline.} =
  kind == KindFile or kind == KindDir or kind == KindSymlink or
    kind == KindHardlink

proc entryPathEquals(index: int, path: ptr uint8, pathLen: int): bool =
  if not isPathKind(entryKindRaw(index)) or path.isNil or pathLen <= 0:
    return false
  if entryPathLenRaw(index) != pathLen:
    return false
  for k in 0 ..< pathLen:
    if entryPathByteRaw(index, k) != byteAt(path, k):
      return false
  true

proc pathHasChildPrefix(path: ptr uint8, pathLen: int,
    prefix: ptr uint8, prefixLen: int): bool =
  if path.isNil or prefix.isNil or pathLen <= prefixLen:
    return false
  if byteAt(path, prefixLen) != uint8(ord('/')):
    return false
  for k in 0 ..< prefixLen:
    if byteAt(path, k) != byteAt(prefix, k):
      return false
  true

proc entryPathUnderDir(index: int, dirPath: ptr uint8, dirLen: int): bool =
  if not isPathKind(entryKindRaw(index)):
    return false
  let plen = entryPathLenRaw(index)
  if plen <= dirLen:
    return false
  if entryPathByteRaw(index, dirLen) != uint8(ord('/')):
    return false
  for k in 0 ..< dirLen:
    if entryPathByteRaw(index, k) != byteAt(dirPath, k):
      return false
  true

proc pathHasDescendant(path: ptr uint8, pathLen: int): bool =
  for i in 0 ..< Fs2MaxEntries:
    if not isPathKind(entryKindRaw(i)):
      continue
    let plen = entryPathLenRaw(i)
    if plen <= pathLen:
      continue
    if entryPathByteRaw(i, pathLen) != uint8(ord('/')):
      continue
    var same = true
    for k in 0 ..< pathLen:
      if entryPathByteRaw(i, k) != byteAt(path, k):
        same = false
        break
    if same:
      return true
  false

proc backupMetadataState() =
  for i in 0 ..< entryBuf.len:
    txnEntryBackup[i] = entryBuf[i]
  for i in 0 ..< bitmapBuf.len:
    txnBitmapBackup[i] = bitmapBuf[i]
  txnUsedBlocksBackup = usedBlocksValue
  txnFreeCountBackup = freeCountValue

proc restoreMetadataState() =
  for i in 0 ..< entryBuf.len:
    entryBuf[i] = txnEntryBackup[i]
  for i in 0 ..< bitmapBuf.len:
    bitmapBuf[i] = txnBitmapBackup[i]
  usedBlocksValue = txnUsedBlocksBackup
  freeCountValue = txnFreeCountBackup

proc bitmapBit(index: uint64): bool {.inline.} =
  let byteIdx = int(index div 8'u64)
  let bit = int(index mod 8'u64)
  (bitmapBuf[byteIdx] and uint8(1'u32 shl bit)) != 0'u8

proc setBitmapBit(index: uint64, value: bool) {.inline.} =
  let byteIdx = int(index div 8'u64)
  let bit = int(index mod 8'u64)
  let mask = uint8(1'u32 shl bit)
  if value:
    bitmapBuf[byteIdx] = bitmapBuf[byteIdx] or mask
  else:
    bitmapBuf[byteIdx] = bitmapBuf[byteIdx] and not mask

proc pathIsCanonical(buf: ptr uint8, pathLen: int): bool =
  if pathLen <= 0 or pathLen > Fs2MaxPathChars:
    return false
  var compStart = 0
  for k in 0 .. pathLen:
    let atEnd = k == pathLen
    let c = if atEnd: uint8(ord('/')) else: byteAt(buf, k)
    if c == uint8(ord('/')):
      if k == compStart:
        return false
      let clen = k - compStart
      if clen == 1 and byteAt(buf, compStart) == uint8(ord('.')):
        return false
      if clen == 2 and byteAt(buf, compStart) == uint8(ord('.')) and
          byteAt(buf, compStart + 1) == uint8(ord('.')):
        return false
      compStart = k + 1
    elif c == 0'u8 or c < 0x21'u8 or c > 0x7E'u8:
      return false
  true

proc validateSuperblockBytes*(buf: ptr uint8): Fs2Error =
  const magic = [uint8(ord('K')), uint8(ord('A')), uint8(ord('T')),
    uint8(ord('F')), uint8(ord('S')), uint8(ord('2')), 0'u8, 0'u8]
  if buf.isNil:
    return f2BadSuperblock
  for i in 0 ..< magic.len:
    if byteAt(buf, i) != magic[i]:
      return f2BadSuperblock
  if rd32(buf, SuperVersionOffset) != 2'u32:
    return f2BadSuperblock
  if rd32(buf, SuperSectorSizeOffset) != uint32(Fs2SectorSize):
    return f2BadGeometry
  if rd32(buf, SuperEntryCapOffset) != uint32(Fs2MaxEntries) or
      rd32(buf, SuperEntrySizeOffset) != uint32(Fs2EntrySize):
    return f2BadGeometry
  if rd64(buf, SuperTotalSectorsOffset) != Fs2TotalSectors:
    return f2BadGeometry
  if rd64(buf, SuperEntriesStartOffset) != EntriesStartSector or
      rd64(buf, SuperBitmapStartOffset) != BitmapStartSector or
      rd64(buf, SuperDataStartOffset) != DataStartSector or
      rd64(buf, SuperDataCountOffset) != DataSectors or
      rd64(buf, SuperJournalStartOffset) != Fs2JournalStartSector or
      rd64(buf, SuperJournalSectorsOffset) != Fs2JournalSectors:
    return f2BadGeometry
  for i in 80 ..< Fs2SectorSize:
    if byteAt(buf, i) != 0'u8:
      return f2BadSuperblock
  f2Ok

proc validateMetadataBytes*(superBytes, entriesBytes,
    bitmapBytesPtr: ptr uint8): Fs2Error =
  let serr = validateSuperblockBytes(superBytes)
  if serr != f2Ok:
    return serr
  if entriesBytes.isNil or bitmapBytesPtr.isNil:
    return f2BadEntry
  var ranges: array[Fs2MaxEntries, tuple[start, stop: uint64]]
  var rangeCount = 0
  var expectedBitmap: array[BitmapBufSize, uint8]
  for i in 0 ..< expectedBitmap.len:
    expectedBitmap[i] = 0'u8
  var linkRefs: array[Fs2MaxEntries, uint32]
  for i in 0 ..< Fs2MaxEntries:
    linkRefs[i] = 0'u32

  for i in 0 ..< Fs2MaxEntries:
    let e = cast[ptr uint8](cast[uint64](entriesBytes) +
      uint64(i * Fs2EntrySize))
    let kind = rd32(e, EntKindOffset)
    let plen = int(rd32(e, EntPathLenOffset))
    let size = rd64(e, EntSizeOffset)
    let extStart = rd64(e, EntExtentStartOffset)
    let extSectors = rd64(e, EntExtentSectorsOffset)
    let linkCount = rd32(e, EntLinkCountOffset)
    let linkTarget = rd32(e, EntLinkTargetOffset)
    let mode = rd16(e, EntModeOffset)
    let uid = rd32(e, EntUidOffset)
    let gid = rd32(e, EntGidOffset)
    let atime = rd64(e, EntAtimeOffset)
    let mtime = rd64(e, EntMtimeOffset)
    let ctime = rd64(e, EntCtimeOffset)
    if rd16(e, EntPad1Offset) != 0'u16 or
        rd32(e, EntPad2Offset) != 0'u32:
      return f2BadEntry
    for r in EntReservedOffset ..< EntReservedOffset + EntReservedSize:
      if byteAt(e, r) != 0'u8:
        return f2BadEntry
    if (uint32(mode) and not Fs2PermMask) != 0'u32:
      return f2BadEntry
    if kind == KindFree:
      if plen != 0 or size != 0'u64 or extStart != 0'u64 or
          extSectors != 0'u64 or linkCount != 0'u32 or
          linkTarget != 0'u32 or mode != 0'u16 or uid != 0'u32 or
          gid != 0'u32 or atime != 0'u64 or mtime != 0'u64 or
          ctime != 0'u64:
        return f2BadEntry
      for k in 0 ..< Fs2PathFieldSize:
        if byteAt(e, EntPathOffset + k) != 0'u8:
          return f2BadEntry
      continue
    if kind != KindFile and kind != KindDir and kind != KindSymlink and
        kind != KindHardlink and kind != KindUnlinked:
      return f2BadEntry
    if kind == KindUnlinked:
      if plen != 0:
        return f2BadPath
      for k in 0 ..< Fs2PathFieldSize:
        if byteAt(e, EntPathOffset + k) != 0'u8:
          return f2BadPath
    else:
      if plen <= 0 or plen > Fs2MaxPathChars or plen >= Fs2PathFieldSize:
        return f2BadPath
      let pathPtr = cast[ptr uint8](cast[uint64](e) + uint64(EntPathOffset))
      if not pathIsCanonical(pathPtr, plen):
        return f2BadPath
      for k in plen ..< Fs2PathFieldSize:
        if byteAt(e, EntPathOffset + k) != 0'u8:
          return f2BadPath
      for j in 0 ..< i:
        let e2 = cast[ptr uint8](cast[uint64](entriesBytes) +
          uint64(j * Fs2EntrySize))
        let kind2 = rd32(e2, EntKindOffset)
        if not isPathKind(kind2):
          continue
        let plen2 = int(rd32(e2, EntPathLenOffset))
        if plen2 != plen:
          continue
        var same = true
        for k in 0 ..< plen:
          if byteAt(e, EntPathOffset + k) != byteAt(e2, EntPathOffset + k):
            same = false
            break
        if same:
          return f2DuplicatePath
    if kind == KindDir:
      if size != 0'u64 or extStart != 0'u64 or extSectors != 0'u64:
        return f2BadExtent
      if linkCount != 0'u32 or linkTarget != 0'u32:
        return f2BadEntry
    elif kind == KindHardlink:
      if size != 0'u64 or extStart != 0'u64 or extSectors != 0'u64 or
          linkCount != 0'u32 or mode != 0'u16 or uid != 0'u32 or
          gid != 0'u32 or atime != 0'u64 or mtime != 0'u64 or
          ctime != 0'u64:
        return f2BadEntry
      if int(linkTarget) >= Fs2MaxEntries:
        return f2BadEntry
      let target = cast[ptr uint8](cast[uint64](entriesBytes) +
        uint64(int(linkTarget) * Fs2EntrySize))
      let targetKind = rd32(target, EntKindOffset)
      if targetKind != KindFile and targetKind != KindUnlinked:
        return f2BadEntry
    else:
      if linkTarget != 0'u32:
        return f2BadEntry
      if kind == KindSymlink:
        if linkCount != 0'u32:
          return f2BadEntry
        if size == 0'u64 or size > uint64(Fs2MaxSymlinkBytes) or
            extSectors != 1'u64:
          return f2BadExtent
      else:
        if linkCount == 0'u32 or linkCount > uint32(Fs2MaxEntries):
          return f2BadEntry
      if size > Fs2MaxFileBytes or extSectors > Fs2MaxFileSectors:
        return f2BadExtent
      if size > extSectors * Fs2SectorSize:
        return f2BadExtent
      if extSectors == 0'u64:
        if size != 0'u64 or extStart != 0'u64:
          return f2BadExtent
      else:
        if extStart < DataStartSector or
            extStart + extSectors > Fs2JournalStartSector:
          return f2BadExtent
        for s in 0'u64 ..< extSectors:
          let dataIdx = extStart + s - DataStartSector
          let byteIdx = int(dataIdx div 8'u64)
          let bit = int(dataIdx mod 8'u64)
          expectedBitmap[byteIdx] = expectedBitmap[byteIdx] or
            uint8(1'u32 shl bit)
        ranges[rangeCount] = (extStart, extStart + extSectors)
        inc rangeCount

  for i in 0 ..< Fs2MaxEntries:
    let e = cast[ptr uint8](cast[uint64](entriesBytes) +
      uint64(i * Fs2EntrySize))
    let kind = rd32(e, EntKindOffset)
    if kind == KindFile:
      linkRefs[i] = linkRefs[i] + 1'u32
    elif kind == KindHardlink:
      let target = int(rd32(e, EntLinkTargetOffset))
      if target >= 0 and target < Fs2MaxEntries:
        linkRefs[target] = linkRefs[target] + 1'u32
  for i in 0 ..< Fs2MaxEntries:
    let e = cast[ptr uint8](cast[uint64](entriesBytes) +
      uint64(i * Fs2EntrySize))
    let kind = rd32(e, EntKindOffset)
    if kind == KindFile or kind == KindUnlinked:
      if linkRefs[i] != rd32(e, EntLinkCountOffset):
        return f2BadEntry

  for i in 0 ..< rangeCount:
    for j in 0 ..< i:
      let a = ranges[i]
      let b = ranges[j]
      if a.start < b.stop and b.start < a.stop:
        return f2Overlap

  for i in 0 ..< BitmapBufSize:
    if byteAt(bitmapBytesPtr, i) != expectedBitmap[i]:
      return f2BadBitmap
  f2Ok

const JournalMagicBytes = [uint8(ord('K')), uint8(ord('A')),
  uint8(ord('T')), uint8(ord('J')), uint8(ord('R')), uint8(ord('N')),
  uint8(ord('L')), uint8(ord('1'))]

proc flushDevice(): Fs2Error =
  if not cacheFlush(sectorCache):
    ioErrorCountValue = ioErrorCountValue + 1'u64
    return f2IoError
  if blockdevFlush(dataDev) != bdOk:
    ioErrorCountValue = ioErrorCountValue + 1'u64
    return f2FlushFailed
  flushCountValue = flushCountValue + 1'u64
  f2Ok

proc clearJournalHeaderSector(): Fs2Error =
  for i in 0 ..< Fs2SectorSize:
    ioBuf[i] = 0'u8
  if cacheWriteSector(dataDev, JournalHeaderSector, addr ioBuf[0]) != bdOk:
    ioErrorCountValue = ioErrorCountValue + 1'u64
    return f2IoError
  f2Ok

proc writeJournalHeader(count: int, checksum: uint64): Fs2Error =
  for i in 0 ..< Fs2SectorSize:
    ioBuf[i] = 0'u8
  for i in 0 ..< JournalMagicBytes.len:
    ioBuf[JournalHeaderMagicOffset + i] = JournalMagicBytes[i]
  wr32(addr ioBuf[0], JournalHeaderVersionOffset, JournalVersion)
  wr32(addr ioBuf[0], JournalHeaderCountOffset, uint32(count))
  wr64(addr ioBuf[0], JournalHeaderChecksumOffset, checksum)
  if cacheWriteSector(dataDev, JournalHeaderSector, addr ioBuf[0]) != bdOk:
    ioErrorCountValue = ioErrorCountValue + 1'u64
    return f2IoError
  f2Ok

proc journalHeaderIsZero(buf: ptr uint8): bool =
  for i in 0 ..< Fs2SectorSize:
    if byteAt(buf, i) != 0'u8:
      return false
  true

proc journalHeaderMagicOk(buf: ptr uint8): bool =
  for i in 0 ..< JournalMagicBytes.len:
    if byteAt(buf, JournalHeaderMagicOffset + i) != JournalMagicBytes[i]:
      return false
  true

proc checksumByte(h: uint64, b: uint8): uint64 {.inline.} =
  cast[uint64](cast[int64](h xor uint64(b)) *% cast[int64](FnvPrime))

proc abortJournalTxn() =
  txnActive = false
  txnEntryCount = 0

proc txnWriteSector(target: uint64, src: ptr uint8): Fs2Error =
  if target == 0'u64 or target >= Fs2JournalStartSector:
    journalErrorCountValue = journalErrorCountValue + 1'u64
    return f2BadJournal
  if not txnActive:
    txnActive = true
    txnEntryCount = 0
  var slot = -1
  for i in 0 ..< txnEntryCount:
    if txnTargets[i] == target:
      slot = i
      break
  if slot < 0:
    if txnEntryCount >= JournalMaxEntries:
      abortJournalTxn()
      return f2IoError
    slot = txnEntryCount
    txnTargets[slot] = target
    inc txnEntryCount
  if cacheWriteSector(dataDev, JournalPayloadStartSector + uint64(slot),
      src) != bdOk:
    ioErrorCountValue = ioErrorCountValue + 1'u64
    abortJournalTxn()
    return f2IoError
  f2Ok

proc txnReadSector(target: uint64, dst: ptr uint8): Fs2Error =
  if txnActive:
    for i in 0 ..< txnEntryCount:
      if txnTargets[i] == target:
        if cacheReadSector(dataDev, JournalPayloadStartSector + uint64(i),
            dst) != bdOk:
          ioErrorCountValue = ioErrorCountValue + 1'u64
          return f2IoError
        return f2Ok
  if cacheReadSector(dataDev, target, dst) != bdOk:
    ioErrorCountValue = ioErrorCountValue + 1'u64
    return f2IoError
  f2Ok

proc journalChecksum(count: int, outChecksum: var uint64): Fs2Error =
  var h = FnvOffsetBasis
  for i in 0 ..< count:
    let target = txnTargets[i]
    for b in 0 ..< 8:
      h = checksumByte(h, uint8((target shr (b * 8)) and 0xFF'u64))
    if cacheReadSector(dataDev, JournalPayloadStartSector + uint64(i),
        addr ioBuf[0]) != bdOk:
      ioErrorCountValue = ioErrorCountValue + 1'u64
      return f2IoError
    for b in 0 ..< Fs2SectorSize:
      h = checksumByte(h, ioBuf[b])
  outChecksum = h
  f2Ok

proc commitJournalTxn(): Fs2Error =
  if not txnActive or txnEntryCount == 0:
    abortJournalTxn()
    return f2Ok
  let count = txnEntryCount
  for i in 0 ..< journalDescBuf.len:
    journalDescBuf[i] = 0'u8
  for i in 0 ..< count:
    wr64(addr journalDescBuf[0], uint64(i * 8), txnTargets[i])
  for s in 0'u64 ..< JournalDescriptorSectors:
    if cacheWriteSector(dataDev, JournalDescriptorStartSector + s,
        addr journalDescBuf[int(s) * Fs2SectorSize]) != bdOk:
      ioErrorCountValue = ioErrorCountValue + 1'u64
      abortJournalTxn()
      return f2IoError
  var checksum = 0'u64
  let cerr = journalChecksum(count, checksum)
  if cerr != f2Ok:
    abortJournalTxn()
    return cerr
  let ferr = flushDevice()
  if ferr != f2Ok:
    abortJournalTxn()
    return ferr
  if crashPointValue == cpBeforeCommit:
    crashPointValue = cpNone
    abortJournalTxn()
    return f2IoError
  let herr = writeJournalHeader(count, checksum)
  if herr != f2Ok:
    abortJournalTxn()
    return herr
  let hf = flushDevice()
  if hf != f2Ok:
    abortJournalTxn()
    mountedValue = false
    return hf
  if crashPointValue == cpAfterCommit:
    crashPointValue = cpNone
    abortJournalTxn()
    mountedValue = false
    return f2IoError
  for i in 0 ..< count:
    if cacheReadSector(dataDev, JournalPayloadStartSector + uint64(i),
        addr ioBuf[0]) != bdOk:
      ioErrorCountValue = ioErrorCountValue + 1'u64
      abortJournalTxn()
      mountedValue = false
      return f2IoError
    if cacheWriteSector(dataDev, txnTargets[i], addr ioBuf[0]) != bdOk:
      ioErrorCountValue = ioErrorCountValue + 1'u64
      abortJournalTxn()
      mountedValue = false
      return f2IoError
    if crashPointValue == cpMidCheckpoint and i + 1 >= crashCountdownValue:
      crashPointValue = cpNone
      abortJournalTxn()
      mountedValue = false
      return f2IoError
  let cf = flushDevice()
  if cf != f2Ok:
    abortJournalTxn()
    mountedValue = false
    return cf
  let clr = clearJournalHeaderSector()
  if clr != f2Ok:
    abortJournalTxn()
    mountedValue = false
    return clr
  let finalFlush = flushDevice()
  if finalFlush != f2Ok:
    abortJournalTxn()
    mountedValue = false
    return finalFlush
  abortJournalTxn()
  journalCommitCountValue = journalCommitCountValue + 1'u64
  f2Ok

proc persistMetadata(): Fs2Error =
  for s in 0'u64 ..< EntriesSectors:
    let err = txnWriteSector(EntriesStartSector + s,
      addr entryBuf[int(s) * Fs2SectorSize])
    if err != f2Ok:
      return err
  for s in 0'u64 ..< BitmapSectors:
    let err = txnWriteSector(BitmapStartSector + s,
      addr bitmapBuf[int(s) * Fs2SectorSize])
    if err != f2Ok:
      return err
  commitJournalTxn()

proc fs2SetCrashInjection*(point: Fs2CrashPoint, countdown: int = 1) =
  ## Test-only crash injection before commit, after commit, or after writing
  ## `countdown` checkpoint sectors.
  crashPointValue = point
  crashCountdownValue = if countdown < 1: 1 else: countdown

proc recoverJournal(): Fs2Error =
  if cacheReadSector(dataDev, JournalHeaderSector,
      addr journalHeaderBuf[0]) != bdOk:
    ioErrorCountValue = ioErrorCountValue + 1'u64
    return f2IoError
  if journalHeaderIsZero(addr journalHeaderBuf[0]):
    return f2Ok
  if not journalHeaderMagicOk(addr journalHeaderBuf[0]):
    # Torn/uncommitted header: targets were never checkpointed; clear it.
    let clr = clearJournalHeaderSector()
    if clr != f2Ok:
      return clr
    return flushDevice()
  if rd32(addr journalHeaderBuf[0], JournalHeaderVersionOffset) !=
      JournalVersion:
    journalErrorCountValue = journalErrorCountValue + 1'u64
    return f2BadJournal
  let count = int(rd32(addr journalHeaderBuf[0], JournalHeaderCountOffset))
  if count <= 0 or count > JournalMaxEntries:
    journalErrorCountValue = journalErrorCountValue + 1'u64
    return f2BadJournal
  for i in JournalHeaderReservedOffset ..< Fs2SectorSize:
    if journalHeaderBuf[i] != 0'u8:
      journalErrorCountValue = journalErrorCountValue + 1'u64
      return f2BadJournal
  for s in 0'u64 ..< JournalDescriptorSectors:
    if cacheReadSector(dataDev, JournalDescriptorStartSector + s,
        addr journalDescBuf[int(s) * Fs2SectorSize]) != bdOk:
      ioErrorCountValue = ioErrorCountValue + 1'u64
      return f2IoError
  for i in 0 ..< count:
    let target = rd64(addr journalDescBuf[0], uint64(i * 8))
    if target == 0'u64 or target >= Fs2JournalStartSector:
      journalErrorCountValue = journalErrorCountValue + 1'u64
      return f2BadJournal
    for j in 0 ..< i:
      if txnTargets[j] == target:
        journalErrorCountValue = journalErrorCountValue + 1'u64
        return f2BadJournal
    txnTargets[i] = target
  var h = FnvOffsetBasis
  for i in 0 ..< count:
    let target = txnTargets[i]
    for b in 0 ..< 8:
      h = checksumByte(h, uint8((target shr (b * 8)) and 0xFF'u64))
    if cacheReadSector(dataDev, JournalPayloadStartSector + uint64(i),
        addr ioBuf[0]) != bdOk:
      ioErrorCountValue = ioErrorCountValue + 1'u64
      return f2IoError
    for b in 0 ..< Fs2SectorSize:
      h = checksumByte(h, ioBuf[b])
  if h != rd64(addr journalHeaderBuf[0], JournalHeaderChecksumOffset):
    journalErrorCountValue = journalErrorCountValue + 1'u64
    return f2BadJournal
  for i in 0 ..< count:
    if cacheReadSector(dataDev, JournalPayloadStartSector + uint64(i),
        addr ioBuf[0]) != bdOk:
      ioErrorCountValue = ioErrorCountValue + 1'u64
      return f2IoError
    if cacheWriteSector(dataDev, txnTargets[i], addr ioBuf[0]) != bdOk:
      ioErrorCountValue = ioErrorCountValue + 1'u64
      return f2IoError
  let ferr = flushDevice()
  if ferr != f2Ok:
    return ferr
  let clr = clearJournalHeaderSector()
  if clr != f2Ok:
    return clr
  let finalFlush = flushDevice()
  if finalFlush != f2Ok:
    return finalFlush
  journalReplayCountValue = journalReplayCountValue + 1'u64
  journalRecoveredSectorCountValue =
    journalRecoveredSectorCountValue + uint64(count)
  abortJournalTxn()
  f2Ok

proc fs2JournalCleanForTest*(): bool =
  if cacheReadSector(dataDev, JournalHeaderSector,
      addr journalHeaderBuf[0]) != bdOk:
    return false
  journalHeaderIsZero(addr journalHeaderBuf[0])

proc loadSectors(start: uint64, count: uint64, dst: pointer): Fs2Error =
  let d = cast[ptr UncheckedArray[uint8]](dst)
  for s in 0'u64 ..< count:
    for k in 0 ..< Fs2SectorSize:
      ioBuf[k] = 0'u8
    if cacheReadSector(dataDev, start + s, addr ioBuf[0]) != bdOk:
      ioErrorCountValue = ioErrorCountValue + 1'u64
      return f2IoError
    for k in 0 ..< Fs2SectorSize:
      d[int(s) * Fs2SectorSize + k] = ioBuf[k]
  f2Ok

proc fs2Mount*(): Fs2Error =
  if mountedValue:
    return f2Ok
  let derr = blockdevDiscoverDataDisk(dataDev)
  if derr == bdNoDataDisk or derr == bdPciFailed:
    return f2NoDevice
  if derr != bdOk:
    return f2InitFailed
  cacheInit(sectorCache, nil, cacheReadBackend, cacheWriteBackend)
  var err = loadSectors(0'u64, 1'u64, addr superBuf[0])
  if err != f2Ok:
    return err
  let serr = validateSuperblockBytes(addr superBuf[0])
  if serr != f2Ok:
    return serr
  let jerr = recoverJournal()
  if jerr != f2Ok:
    return jerr
  err = loadSectors(EntriesStartSector, EntriesSectors, addr entryBuf[0])
  if err != f2Ok:
    return err
  err = loadSectors(BitmapStartSector, BitmapSectors, addr bitmapBuf[0])
  if err != f2Ok:
    return err
  let verr = validateMetadataBytes(addr superBuf[0], addr entryBuf[0],
    addr bitmapBuf[0])
  if verr != f2Ok:
    return verr
  for i in 0 ..< Fs2MaxEntries:
    refs[i] = 0'u32
  usedBlocksValue = 0'u64
  for i in 0'u64 ..< DataSectors:
    if bitmapBit(i):
      usedBlocksValue = usedBlocksValue + 1'u64
  mountedValue = true
  f2Ok

proc fs2Mounted*(): bool {.inline.} =
  mountedValue

proc fs2EntryKind*(index: int): uint32 =
  if index < 0 or index >= Fs2MaxEntries:
    return KindFree
  entryKindRaw(index)

proc fs2EntryIsLive*(index: int): bool =
  if index < 0 or index >= Fs2MaxEntries:
    return false
  isPathKind(entryKindRaw(index))

proc fs2EntryPathLen*(index: int): int =
  if not fs2EntryIsLive(index):
    return 0
  entryPathLenRaw(index)

proc fs2EntryPathByte*(index: int, pos: int): uint8 =
  if not fs2EntryIsLive(index) or pos < 0 or pos >= entryPathLenRaw(index):
    return 0'u8
  entryPathByteRaw(index, pos)

proc fs2DataIndex*(index: int): int =
  ## Return the slot that owns data for a file, alias, or opened unlinked
  ## file; directories and symlinks have no shared data slot.
  if index < 0 or index >= Fs2MaxEntries:
    return -1
  let k = entryKindRaw(index)
  if k == KindHardlink:
    let target = int(entryLinkTargetRaw(index))
    if target >= 0 and target < Fs2MaxEntries:
      let tk = entryKindRaw(target)
      if tk == KindFile or tk == KindUnlinked:
        return target
    return -1
  if k == KindFile or k == KindUnlinked:
    return index
  -1

proc fs2EntrySize*(index: int): uint64 =
  if index < 0 or index >= Fs2MaxEntries:
    return 0'u64
  let k = entryKindRaw(index)
  if k == KindHardlink:
    let idx = fs2DataIndex(index)
    if idx >= 0:
      return entrySizeRaw(idx)
    return 0'u64
  if k == KindFile or k == KindUnlinked or k == KindSymlink:
    return entrySizeRaw(index)
  if k == KindDir:
    return 0'u64
  0'u64

proc fs2EntryIsDir*(index: int): bool =
  index >= 0 and index < Fs2MaxEntries and entryKindRaw(index) == KindDir

proc fs2EntryIsSymlink*(index: int): bool =
  index >= 0 and index < Fs2MaxEntries and entryKindRaw(index) == KindSymlink

proc fs2EntryIsHardlink*(index: int): bool =
  index >= 0 and index < Fs2MaxEntries and entryKindRaw(index) == KindHardlink

proc fs2EntryIsFile*(index: int): bool =
  if index < 0 or index >= Fs2MaxEntries:
    return false
  let k = entryKindRaw(index)
  k == KindFile or k == KindHardlink

proc fs2EntryLinkCount*(index: int): uint32 =
  let idx = fs2DataIndex(index)
  if idx < 0:
    return 0'u32
  entryLinkCountRaw(idx)

proc fs2MetaIndex*(index: int): int =
  ## Return the slot that owns mode/owner/timestamp metadata for an entry.
  ## Hardlink aliases share the canonical data slot's metadata.
  if index < 0 or index >= Fs2MaxEntries:
    return -1
  let k = entryKindRaw(index)
  if k == KindFree:
    return -1
  if k == KindHardlink:
    return fs2DataIndex(index)
  index

proc fs2EntryMode*(index: int): uint32 =
  let idx = fs2MetaIndex(index)
  if idx < 0:
    return 0'u32
  uint32(entryModeRaw(idx))

proc fs2EntryUid*(index: int): uint32 =
  let idx = fs2MetaIndex(index)
  if idx < 0:
    return 0'u32
  entryUidRaw(idx)

proc fs2EntryGid*(index: int): uint32 =
  let idx = fs2MetaIndex(index)
  if idx < 0:
    return 0'u32
  entryGidRaw(idx)

proc fs2EntryAtime*(index: int): uint64 =
  let idx = fs2MetaIndex(index)
  if idx < 0:
    return 0'u64
  entryAtimeRaw(idx)

proc fs2EntryMtime*(index: int): uint64 =
  let idx = fs2MetaIndex(index)
  if idx < 0:
    return 0'u64
  entryMtimeRaw(idx)

proc fs2EntryCtime*(index: int): uint64 =
  let idx = fs2MetaIndex(index)
  if idx < 0:
    return 0'u64
  entryCtimeRaw(idx)

proc fs2FindPath*(path: ptr uint8, pathLen: int, outIdx: var int): Fs2Error =
  outIdx = -1
  if not mountedValue:
    return f2NotMounted
  if path.isNil or pathLen <= 0 or pathLen > Fs2MaxPathChars:
    return f2BadPath
  for i in 0 ..< Fs2MaxEntries:
    if not isPathKind(entryKindRaw(i)):
      continue
    if entryPathLenRaw(i) != pathLen:
      continue
    var same = true
    for p in 0 ..< pathLen:
      if entryPathByteRaw(i, p) != byteAt(path, p):
        same = false
        break
    if same:
      outIdx = i
      return f2Ok
  f2NotFound

proc findFreeExtent(count: uint64, outStart: var uint64): bool =
  if count == 0'u64:
    outStart = 0'u64
    return true
  var run = 0'u64
  var start = 0'u64
  for i in 0'u64 ..< DataSectors:
    if not bitmapBit(i):
      if run == 0'u64:
        start = i
      run = run + 1'u64
      if run == count:
        outStart = DataStartSector + start
        return true
    else:
      run = 0'u64
  false

proc setExtentUsed(start, sectors: uint64, used: bool) =
  if sectors == 0'u64:
    return
  for s in 0'u64 ..< sectors:
    let idx = start + s - DataStartSector
    setBitmapBit(idx, used)
    if used:
      usedBlocksValue = usedBlocksValue + 1'u64
    else:
      usedBlocksValue = usedBlocksValue - 1'u64

proc writeZeroSectors(start, count: uint64): Fs2Error =
  if count == 0'u64:
    return f2Ok
  for i in 0 ..< Fs2SectorSize:
    ioBuf[i] = 0'u8
  for s in 0'u64 ..< count:
    if txnWriteSector(start + s, addr ioBuf[0]) != f2Ok:
      return f2IoError
  f2Ok

proc copySector(src, dst: uint64): Fs2Error =
  if txnReadSector(src, addr ioBuf[0]) != f2Ok:
    return f2IoError
  if txnWriteSector(dst, addr ioBuf[0]) != f2Ok:
    return f2IoError
  f2Ok

proc growEntryExtent(index: int, newSectors: uint64): Fs2Error =
  let oldStart = entryExtentStartRaw(index)
  let oldSectors = entryExtentSectorsRaw(index)
  if newSectors <= oldSectors:
    return f2Ok
  var newStart = 0'u64
  if not findFreeExtent(newSectors, newStart):
    return f2NoSpace
  # Mark new extent first so a failure leaves the old mapping intact.
  for s in 0'u64 ..< newSectors:
    let idx = newStart + s - DataStartSector
    if bitmapBit(idx):
      return f2IoError
  setExtentUsed(newStart, newSectors, true)
  for s in 0'u64 ..< oldSectors:
    let err = copySector(oldStart + s, newStart + s)
    if err != f2Ok:
      setExtentUsed(newStart, newSectors, false)
      return err
  var err = writeZeroSectors(newStart + oldSectors, newSectors - oldSectors)
  if err != f2Ok:
    setExtentUsed(newStart, newSectors, false)
    return err
  setExtentUsed(oldStart, oldSectors, false)
  setEntryExtent(index, newStart, newSectors)
  allocCountValue = allocCountValue + 1'u64
  if oldSectors > 0'u64:
    freeCountValue = freeCountValue + 1'u64
  f2Ok

proc freeEntryExtent(index: int): Fs2Error =
  let start = entryExtentStartRaw(index)
  let sectors = entryExtentSectorsRaw(index)
  if sectors > 0'u64:
    setExtentUsed(start, sectors, false)
    freeCountValue = freeCountValue + 1'u64
    setEntryExtent(index, 0'u64, 0'u64)
  f2Ok

proc fs2CreateEntryWithMeta*(path: ptr uint8, pathLen: int, kind: uint32,
    mode, uid, gid: uint32, outIdx: var int): Fs2Error =
  outIdx = -1
  if not mountedValue:
    return f2NotMounted
  if kind != KindFile and kind != KindDir:
    return f2BadEntry
  if (mode and not Fs2PermMask) != 0'u32:
    return f2BadEntry
  if path.isNil or not pathIsCanonical(path, pathLen):
    return f2BadPath
  var existing = -1
  if fs2FindPath(path, pathLen, existing) == f2Ok:
    return f2Exists
  var slot = -1
  for i in 0 ..< Fs2MaxEntries:
    if entryKindRaw(i) == KindFree:
      slot = i
      break
  if slot < 0:
    return f2NoSpace
  backupMetadataState()
  zeroEntry(slot)
  let e = entryPtr(slot)
  wr32(e, EntKindOffset, kind)
  setEntryPathLen(slot, uint32(pathLen))
  for k in 0 ..< pathLen:
    setByteAt(e, EntPathOffset + k, byteAt(path, k))
  setEntrySize(slot, 0'u64)
  setEntryExtent(slot, 0'u64, 0'u64)
  setEntryMeta(slot, mode, uid, gid, nowNs())
  if kind == KindFile:
    setEntryLinkCount(slot, 1'u32)
  let err = persistMetadata()
  if err != f2Ok:
    restoreMetadataState()
    return err
  outIdx = slot
  createCountValue = createCountValue + 1'u64
  f2Ok

proc fs2CreateEntry*(path: ptr uint8, pathLen: int, kind: uint32,
    outIdx: var int): Fs2Error =
  let mode = if kind == KindDir: 0o755'u32 else: 0o644'u32
  fs2CreateEntryWithMeta(path, pathLen, kind, mode, 0'u32, 0'u32, outIdx)

proc fs2RetainEntry*(index: int) =
  if index < 0 or index >= Fs2MaxEntries:
    return
  let k = entryKindRaw(index)
  if k == KindHardlink:
    let idx = fs2DataIndex(index)
    if idx >= 0:
      refs[idx] = refs[idx] + 1'u32
  elif k != KindFree:
    refs[index] = refs[index] + 1'u32

proc zeroFileRange(index: int, startOff, endOff: uint64): Fs2Error =
  var off = startOff
  while off < endOff:
    let sectorOff = off div uint64(Fs2SectorSize)
    let inSec = int(off mod uint64(Fs2SectorSize))
    let chunk = min(endOff - off, uint64(Fs2SectorSize - inSec))
    let sec = entryExtentStartRaw(index) + sectorOff
    if txnReadSector(sec, addr ioBuf[0]) != f2Ok:
      return f2IoError
    for k in 0 ..< int(chunk):
      ioBuf[inSec + k] = 0'u8
    if txnWriteSector(sec, addr ioBuf[0]) != f2Ok:
      return f2IoError
    off = off + chunk
  f2Ok

proc fs2WriteEntry*(index: int, offset: uint64, src: ptr uint8,
    length: uint64, outN: var uint64): Fs2Error =
  outN = 0'u64
  if not mountedValue:
    return f2NotMounted
  let idx = fs2DataIndex(index)
  if idx < 0:
    return f2BadHandle
  let k = entryKindRaw(idx)
  if k == KindDir:
    return f2IsDir
  if k != KindFile and k != KindUnlinked:
    return f2BadHandle
  if length == 0'u64:
    return f2Ok
  if src.isNil:
    return f2BadHandle
  if offset > Fs2MaxFileBytes or length > Fs2MaxFileBytes - offset:
    return f2TooBig
  let endOff = offset + length
  let oldSize = entrySizeRaw(idx)
  backupMetadataState()
  let neededSectors = (endOff + uint64(Fs2SectorSize) - 1'u64) div
    uint64(Fs2SectorSize)
  if neededSectors > entryExtentSectorsRaw(idx):
    let err = growEntryExtent(idx, neededSectors)
    if err != f2Ok:
      restoreMetadataState()
      return err
  if offset > oldSize:
    let zerr = zeroFileRange(idx, oldSize, offset)
    if zerr != f2Ok:
      restoreMetadataState()
      return zerr
  var written = 0'u64
  while written < length:
    let fileOff = offset + written
    let sectorOff = fileOff div uint64(Fs2SectorSize)
    let inSec = int(fileOff mod uint64(Fs2SectorSize))
    let chunk = min(length - written, uint64(Fs2SectorSize - inSec))
    let sec = entryExtentStartRaw(idx) + sectorOff
    if txnReadSector(sec, addr ioBuf[0]) != f2Ok:
      restoreMetadataState()
      return f2IoError
    for b in 0 ..< int(chunk):
      ioBuf[inSec + b] = byteAt(src, int(written) + b)
    if txnWriteSector(sec, addr ioBuf[0]) != f2Ok:
      restoreMetadataState()
      return f2IoError
    written = written + chunk
  if endOff > entrySizeRaw(idx):
    setEntrySize(idx, endOff)
  let writeTs = nowNs()
  setEntryMtime(idx, writeTs)
  setEntryCtime(idx, writeTs)
  let perr = persistMetadata()
  if perr != f2Ok:
    restoreMetadataState()
    return perr
  writeBytesValue = writeBytesValue + length
  writeCallsValue = writeCallsValue + 1'u64
  outN = length
  f2Ok

proc fs2ReadEntry*(index: int, offset: uint64, dst: ptr uint8,
    maxLen: uint64, outN: var uint64): Fs2Error =
  outN = 0'u64
  if not mountedValue:
    return f2NotMounted
  let idx = fs2DataIndex(index)
  if idx < 0:
    return f2BadHandle
  let k = entryKindRaw(idx)
  if k == KindDir:
    return f2IsDir
  if k != KindFile and k != KindUnlinked:
    return f2BadHandle
  let size = entrySizeRaw(idx)
  if offset >= size:
    readCallsValue = readCallsValue + 1'u64
    return f2Ok
  var n = maxLen
  if n > size - offset:
    n = size - offset
  if n == 0'u64:
    readCallsValue = readCallsValue + 1'u64
    return f2Ok
  if dst.isNil:
    return f2BadHandle
  var copied = 0'u64
  while copied < n:
    let fileOff = offset + copied
    let sectorOff = fileOff div uint64(Fs2SectorSize)
    let inSec = int(fileOff mod uint64(Fs2SectorSize))
    let chunk = min(n - copied, uint64(Fs2SectorSize - inSec))
    let sec = entryExtentStartRaw(idx) + sectorOff
    if cacheReadSector(dataDev, sec, addr ioBuf[0]) != bdOk:
      ioErrorCountValue = ioErrorCountValue + 1'u64
      return f2IoError
    for b in 0 ..< int(chunk):
      setByteAt(dst, int(copied) + b, ioBuf[inSec + b])
    copied = copied + chunk
  readBytesValue = readBytesValue + n
  readCallsValue = readCallsValue + 1'u64
  outN = n
  f2Ok

proc fs2TruncateEntry*(index: int): Fs2Error =
  if not mountedValue:
    return f2NotMounted
  let idx = fs2DataIndex(index)
  if idx < 0:
    return f2BadHandle
  let k = entryKindRaw(idx)
  if k == KindDir:
    return f2IsDir
  if k != KindFile and k != KindUnlinked:
    return f2BadHandle
  backupMetadataState()
  discard freeEntryExtent(idx)
  setEntrySize(idx, 0'u64)
  let truncTs = nowNs()
  setEntryMtime(idx, truncTs)
  setEntryCtime(idx, truncTs)
  let err = persistMetadata()
  if err != f2Ok:
    restoreMetadataState()
    return err
  truncateCountValue = truncateCountValue + 1'u64
  f2Ok

proc fs2CreateHardlink*(srcIndex: int, path: ptr uint8, pathLen: int,
    outIdx: var int): Fs2Error =
  outIdx = -1
  if not mountedValue:
    return f2NotMounted
  if path.isNil or not pathIsCanonical(path, pathLen):
    return f2BadPath
  if srcIndex < 0 or srcIndex >= Fs2MaxEntries:
    return f2BadHandle
  let srcKind = entryKindRaw(srcIndex)
  if srcKind != KindFile and srcKind != KindHardlink:
    return f2BadHandle
  let canonical = fs2DataIndex(srcIndex)
  if canonical < 0:
    return f2BadHandle
  let canonicalKind = entryKindRaw(canonical)
  if canonicalKind != KindFile and canonicalKind != KindUnlinked:
    return f2BadHandle
  var existing = -1
  if fs2FindPath(path, pathLen, existing) == f2Ok:
    return f2Exists
  var slot = -1
  for i in 0 ..< Fs2MaxEntries:
    if entryKindRaw(i) == KindFree:
      slot = i
      break
  if slot < 0:
    return f2NoSpace
  let links = entryLinkCountRaw(canonical)
  if links >= uint32(Fs2MaxEntries):
    return f2NoSpace
  backupMetadataState()
  zeroEntry(slot)
  wr32(entryPtr(slot), EntKindOffset, KindHardlink)
  setEntryPath(slot, path, pathLen)
  setEntryLinkCount(slot, 0'u32)
  setEntryLinkTarget(slot, uint32(canonical))
  setEntryLinkCount(canonical, links + 1'u32)
  setEntryCtime(canonical, nowNs())
  let perr = persistMetadata()
  if perr != f2Ok:
    restoreMetadataState()
    return perr
  outIdx = slot
  hardlinkCountValue = hardlinkCountValue + 1'u64
  f2Ok

proc removePathEntryInMemory(index: int): Fs2Error =
  let k = entryKindRaw(index)
  if k == KindDir:
    return f2IsDir
  if k == KindHardlink:
    let canonical = fs2DataIndex(index)
    if canonical < 0:
      return f2BadHandle
    let links = entryLinkCountRaw(canonical)
    if links == 0'u32:
      return f2BadHandle
    let remaining = links - 1'u32
    if remaining == 0'u32 and refs[canonical] == 0'u32:
      discard freeEntryExtent(canonical)
      zeroEntry(canonical)
    else:
      setEntryLinkCount(canonical, remaining)
      setEntryCtime(canonical, nowNs())
    zeroEntry(index)
    return f2Ok
  if k == KindFile:
    let links = entryLinkCountRaw(index)
    if links == 0'u32:
      return f2BadHandle
    let remaining = links - 1'u32
    if remaining == 0'u32 and refs[index] == 0'u32:
      discard freeEntryExtent(index)
      zeroEntry(index)
    else:
      wr32(entryPtr(index), EntKindOffset, KindUnlinked)
      setEntryLinkCount(index, remaining)
      setEntryPathLen(index, 0'u32)
      for i in 0 ..< Fs2PathFieldSize:
        setByteAt(entryPtr(index), EntPathOffset + i, 0'u8)
      setEntryCtime(index, nowNs())
    return f2Ok
  if k == KindSymlink:
    if refs[index] > 0'u32:
      wr32(entryPtr(index), EntKindOffset, KindUnlinked)
      setEntryPathLen(index, 0'u32)
      setEntryLinkCount(index, 0'u32)
      for i in 0 ..< Fs2PathFieldSize:
        setByteAt(entryPtr(index), EntPathOffset + i, 0'u8)
      setEntryCtime(index, nowNs())
    else:
      discard freeEntryExtent(index)
      zeroEntry(index)
    return f2Ok
  f2BadHandle

proc fs2UnlinkEntry*(index: int): Fs2Error =
  if not mountedValue:
    return f2NotMounted
  if index < 0 or index >= Fs2MaxEntries:
    return f2BadHandle
  backupMetadataState()
  let err = removePathEntryInMemory(index)
  if err != f2Ok:
    restoreMetadataState()
    return err
  let perr = persistMetadata()
  if perr != f2Ok:
    restoreMetadataState()
    return perr
  unlinkCountValue = unlinkCountValue + 1'u64
  f2Ok

proc fs2RenamePath*(oldPath: ptr uint8, oldLen: int,
    newPath: ptr uint8, newLen: int): Fs2Error =
  ## Rename a live writable file, alias, symlink, or directory. File
  ## destinations are replaced atomically (preserving open descriptors through
  ## KindUnlinked); directory destinations must be empty and not open. All
  ## descendant paths of a moved directory are rewritten before one metadata
  ## persist, and in-memory entries/bitmap roll back if the persist fails.
  if not mountedValue:
    return f2NotMounted
  if oldPath.isNil or newPath.isNil or
      not pathIsCanonical(oldPath, oldLen) or
      not pathIsCanonical(newPath, newLen):
    return f2BadPath
  var oldIdx = -1
  let ferr = fs2FindPath(oldPath, oldLen, oldIdx)
  if ferr != f2Ok:
    return ferr
  if entryPathEquals(oldIdx, newPath, newLen):
    return f2Ok
  let oldKind = entryKindRaw(oldIdx)
  let oldIsDir = oldKind == KindDir
  if oldKind != KindFile and oldKind != KindDir and
      oldKind != KindSymlink and oldKind != KindHardlink:
    return f2BadHandle
  var newIdx = -1
  let nerr = fs2FindPath(newPath, newLen, newIdx)
  if nerr != f2Ok and nerr != f2NotFound:
    return nerr
  if nerr == f2Ok and newIdx == oldIdx:
    return f2Ok
  if newIdx >= 0 and not oldIsDir:
    let newKindCheck = entryKindRaw(newIdx)
    if newKindCheck != KindDir and
        fs2DataIndex(oldIdx) >= 0 and
        fs2DataIndex(oldIdx) == fs2DataIndex(newIdx):
      return f2Ok
  if oldIsDir and pathHasChildPrefix(newPath, newLen, oldPath, oldLen):
    return f2InvalidRename
  if newIdx >= 0:
    let newKind = entryKindRaw(newIdx)
    if oldIsDir:
      if newKind != KindDir:
        return f2NotDir
      if pathHasDescendant(newPath, newLen):
        return f2NotEmpty
      if refs[newIdx] > 0'u32:
        return f2Busy
    else:
      if newKind == KindDir:
        return f2IsDir
      if newKind != KindFile and newKind != KindSymlink and
          newKind != KindHardlink:
        return f2BadHandle

  if oldIsDir:
    # Validate target lengths and collisions for every descendant before
    # mutating anything.
    var candidate: array[Fs2PathFieldSize, uint8]
    for i in 0 ..< Fs2MaxEntries:
      if i == oldIdx or i == newIdx:
        continue
      if not entryPathUnderDir(i, oldPath, oldLen):
        continue
      let plen = entryPathLenRaw(i)
      let suffixLen = plen - oldLen
      let newChildLen = newLen + suffixLen
      if newChildLen > Fs2MaxPathChars:
        return f2NameTooLong
      for k in 0 ..< newLen:
        candidate[k] = byteAt(newPath, k)
      for k in oldLen ..< plen:
        candidate[newLen + k - oldLen] = entryPathByteRaw(i, k)
      for j in 0 ..< Fs2MaxEntries:
        if j == oldIdx or j == newIdx or j == i:
          continue
        if not isPathKind(entryKindRaw(j)):
          continue
        if entryPathUnderDir(j, oldPath, oldLen):
          continue
        if entryPathEquals(j, addr candidate[0], newChildLen):
          return f2Exists

  backupMetadataState()
  if newIdx >= 0:
    if entryKindRaw(newIdx) == KindDir:
      zeroEntry(newIdx)
    else:
      let rerr = removePathEntryInMemory(newIdx)
      if rerr != f2Ok:
        restoreMetadataState()
        return rerr
  if oldIsDir:
    for i in 0 ..< Fs2MaxEntries:
      if i == oldIdx:
        setEntryPath(i, newPath, newLen)
      elif entryPathUnderDir(i, oldPath, oldLen):
        let plen = entryPathLenRaw(i)
        var rewritten: array[Fs2PathFieldSize, uint8]
        for k in 0 ..< newLen:
          rewritten[k] = byteAt(newPath, k)
        var outLen = newLen
        for k in oldLen ..< plen:
          rewritten[outLen] = entryPathByteRaw(i, k)
          inc outLen
        setEntryPath(i, addr rewritten[0], outLen)
  else:
    setEntryPath(oldIdx, newPath, newLen)
  let movedMeta = fs2MetaIndex(oldIdx)
  if movedMeta >= 0:
    setEntryCtime(movedMeta, nowNs())
  let perr = persistMetadata()
  if perr != f2Ok:
    restoreMetadataState()
    return perr
  renameCountValue = renameCountValue + 1'u64
  f2Ok

proc fs2RemoveDirEntry*(index: int): Fs2Error =
  if not mountedValue:
    return f2NotMounted
  if index < 0 or index >= Fs2MaxEntries:
    return f2BadHandle
  let k = entryKindRaw(index)
  if k == KindFile or k == KindUnlinked or k == KindSymlink or
      k == KindHardlink:
    return f2NotDir
  if k != KindDir:
    return f2BadHandle
  if refs[index] > 0'u32:
    return f2Busy
  let plen = entryPathLenRaw(index)
  var pathBuf: array[Fs2PathFieldSize, uint8]
  for p in 0 ..< plen:
    pathBuf[p] = entryPathByteRaw(index, p)
  if pathHasDescendant(addr pathBuf[0], plen):
    return f2NotEmpty
  var oldEntry: array[Fs2EntrySize, uint8]
  for k2 in 0 ..< Fs2EntrySize:
    oldEntry[k2] = byteAt(entryPtr(index), k2)
  zeroEntry(index)
  let perr = persistMetadata()
  if perr != f2Ok:
    for k2 in 0 ..< Fs2EntrySize:
      setByteAt(entryPtr(index), k2, oldEntry[k2])
    return perr
  rmdirCountValue = rmdirCountValue + 1'u64
  f2Ok

proc fs2CreateSymlink*(path: ptr uint8, pathLen: int,
    target: ptr uint8, targetLen: int, outIdx: var int,
    mode: uint32 = 0o777'u32, uid: uint32 = 0'u32,
    gid: uint32 = 0'u32): Fs2Error =
  outIdx = -1
  if not mountedValue:
    return f2NotMounted
  if (mode and not Fs2PermMask) != 0'u32:
    return f2BadEntry
  if path.isNil or not pathIsCanonical(path, pathLen):
    return f2BadPath
  if target.isNil or targetLen <= 0:
    return f2BadPath
  if targetLen > Fs2MaxSymlinkBytes:
    return f2NameTooLong
  for k in 0 ..< targetLen:
    if byteAt(target, k) == 0'u8:
      return f2BadPath
  var existing = -1
  if fs2FindPath(path, pathLen, existing) == f2Ok:
    return f2Exists
  var slot = -1
  for i in 0 ..< Fs2MaxEntries:
    if entryKindRaw(i) == KindFree:
      slot = i
      break
  if slot < 0:
    return f2NoSpace
  var start = 0'u64
  if not findFreeExtent(1'u64, start):
    return f2NoSpace
  backupMetadataState()
  zeroEntry(slot)
  setEntryPath(slot, path, pathLen)
  wr32(entryPtr(slot), EntKindOffset, KindSymlink)
  setEntrySize(slot, uint64(targetLen))
  setEntryExtent(slot, start, 1'u64)
  setEntryMeta(slot, mode, uid, gid, nowNs())
  for i in 0 ..< Fs2SectorSize:
    ioBuf[i] = 0'u8
  for k in 0 ..< targetLen:
    ioBuf[k] = byteAt(target, k)
  if txnWriteSector(start, addr ioBuf[0]) != f2Ok:
    restoreMetadataState()
    return f2IoError
  setExtentUsed(start, 1'u64, true)
  let perr = persistMetadata()
  if perr != f2Ok:
    restoreMetadataState()
    return perr
  outIdx = slot
  createCountValue = createCountValue + 1'u64
  allocCountValue = allocCountValue + 1'u64
  symlinkCountValue = symlinkCountValue + 1'u64
  f2Ok

proc fs2ReadSymlink*(index: int, dst: ptr uint8, maxLen: uint64,
    outLen: var uint64): Fs2Error =
  outLen = 0'u64
  if not mountedValue:
    return f2NotMounted
  if index < 0 or index >= Fs2MaxEntries:
    return f2BadHandle
  if entryKindRaw(index) != KindSymlink:
    return f2BadHandle
  let size = entrySizeRaw(index)
  if maxLen == 0'u64:
    return f2Ok
  if dst.isNil:
    return f2BadHandle
  let start = entryExtentStartRaw(index)
  if cacheReadSector(dataDev, start, addr ioBuf[0]) != bdOk:
    ioErrorCountValue = ioErrorCountValue + 1'u64
    return f2IoError
  var n = maxLen
  if n > size:
    n = size
  for k in 0 ..< int(n):
    setByteAt(dst, k, ioBuf[k])
  outLen = n
  f2Ok

proc fs2ReleaseEntry*(index: int): Fs2Error =
  if not mountedValue or index < 0 or index >= Fs2MaxEntries:
    return f2Ok
  var idx = index
  if entryKindRaw(index) == KindHardlink:
    idx = fs2DataIndex(index)
    if idx < 0:
      return f2Ok
  if refs[idx] == 0'u32:
    return f2Ok
  refs[idx] = refs[idx] - 1'u32
  if refs[idx] == 0'u32 and entryKindRaw(idx) == KindUnlinked and
      entryLinkCountRaw(idx) == 0'u32:
    backupMetadataState()
    discard freeEntryExtent(idx)
    zeroEntry(idx)
    let perr = persistMetadata()
    if perr != f2Ok:
      restoreMetadataState()
      return perr
  f2Ok

proc fs2SetMode*(index: int, mode: uint32): Fs2Error =
  if not mountedValue:
    return f2NotMounted
  if (mode and not Fs2PermMask) != 0'u32:
    return f2BadEntry
  let idx = fs2MetaIndex(index)
  if idx < 0:
    return f2BadHandle
  backupMetadataState()
  setEntryMode(idx, uint16(mode))
  setEntryCtime(idx, nowNs())
  let err = persistMetadata()
  if err != f2Ok:
    restoreMetadataState()
    return err
  chmodCountValue = chmodCountValue + 1'u64
  f2Ok

proc fs2SetOwner*(index: int, uid, gid: uint32): Fs2Error =
  if not mountedValue:
    return f2NotMounted
  let idx = fs2MetaIndex(index)
  if idx < 0:
    return f2BadHandle
  backupMetadataState()
  setEntryUid(idx, uid)
  setEntryGid(idx, gid)
  setEntryCtime(idx, nowNs())
  let err = persistMetadata()
  if err != f2Ok:
    restoreMetadataState()
    return err
  chownCountValue = chownCountValue + 1'u64
  f2Ok

proc fs2SetTimes*(index: int, atime, mtime: uint64): Fs2Error =
  if not mountedValue:
    return f2NotMounted
  let idx = fs2MetaIndex(index)
  if idx < 0:
    return f2BadHandle
  backupMetadataState()
  setEntryAtime(idx, atime)
  setEntryMtime(idx, mtime)
  setEntryCtime(idx, nowNs())
  let err = persistMetadata()
  if err != f2Ok:
    restoreMetadataState()
    return err
  utimeCountValue = utimeCountValue + 1'u64
  f2Ok

proc fs2Audit*(): Fs2Audit =
  result.reads = readBytesValue
  result.readCalls = readCallsValue
  result.writes = writeBytesValue
  result.writeCalls = writeCallsValue
  result.creates = createCountValue
  result.unlinks = unlinkCountValue
  result.renames = renameCountValue
  result.rmdirs = rmdirCountValue
  result.symlinks = symlinkCountValue
  result.hardlinks = hardlinkCountValue
  result.chmods = chmodCountValue
  result.chowns = chownCountValue
  result.utimes = utimeCountValue
  result.truncates = truncateCountValue
  result.allocs = allocCountValue
  result.frees = freeCountValue
  result.flushes = flushCountValue
  result.journalCommits = journalCommitCountValue
  result.journalReplays = journalReplayCountValue
  result.journalRecoveredSectors = journalRecoveredSectorCountValue
  result.journalErrors = journalErrorCountValue
  let cache = cacheStats(sectorCache)
  result.cacheHits = cache.hits
  result.cacheMisses = cache.misses
  result.cacheWritebacks = cache.writebacks
  result.cacheEvictions = cache.evictions
  result.cacheFlushes = cache.flushes
  result.ioErrors = ioErrorCountValue
  result.usedBlocks = usedBlocksValue
  result.freeBlocks = DataSectors - usedBlocksValue
  result.liveEntries = 0
  for i in 0 ..< Fs2MaxEntries:
    if fs2EntryIsLive(i):
      inc result.liveEntries

proc fs2CopySuperblockForTest*(dst: ptr uint8) =
  for i in 0 ..< Fs2SectorSize:
    setByteAt(dst, i, superBuf[i])

proc fs2CopyEntriesForTest*(dst: ptr uint8) =
  for i in 0 ..< Fs2MaxEntries * Fs2EntrySize:
    setByteAt(dst, i, entryBuf[i])

proc fs2CopyBitmapForTest*(dst: ptr uint8) =
  for i in 0 ..< BitmapBufSize:
    setByteAt(dst, i, bitmapBuf[i])

proc fs2EntryDataStartSectorForTest*(index: int): uint64 =
  if index < 0 or index >= Fs2MaxEntries:
    return 0'u64
  entryExtentStartRaw(index)

proc fs2EntryDataSectorsForTest*(index: int): uint64 =
  if index < 0 or index >= Fs2MaxEntries:
    return 0'u64
  entryExtentSectorsRaw(index)
