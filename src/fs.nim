## Read-only initramfs and fixed-size VFS.
##
## The archive is an immutable byte image embedded in kernel rodata. Validation
## is a pure pass over the image: header, entry table, canonical paths, parent
## directories, and data ranges are checked before any lookup can succeed.
## Path resolution normalizes user paths (`.`, `..`, duplicate/trailing
## slashes) relative to the root and walks one directory component at a time.
## Open files live in a fixed per-task descriptor table; there is no heap and
## no writable storage in this milestone.

import ./scheduler
import ./serial

const
  MaxFsArchiveBytes* = 128'u64 * 1024'u64
  MaxFsEntries* = 32
  MaxFsPathChars* = 39
  MaxFsPathBuffer* = 40
  DirEntrySize* = 64
  StatSize* = 16
  MaxFdsPerTask* = 8
  FirstFileFd* = 3
  MaxOpenFilesPerTask* = MaxFdsPerTask - FirstFileFd
  MaxDirBatch* = 16
  MaxFsReadChunk* = 4096'u64
  TaskPathMaxInput = 192

  ArchiveHeaderSize = 32'u64
  ArchiveEntrySize = 64'u64
  ArchiveVersion = 1'u32
  EntryTypeFile = 1'u32
  EntryTypeDir = 2'u32

  EntryTypeOffset = 0'u64
  EntryPathLenOffset = 4'u64
  EntryDataOffsetOffset = 8'u64
  EntryDataLenOffset = 16'u64
  EntryPathOffset = 24'u64
  HeaderVersionOffset = 8'u64
  HeaderCountOffset = 12'u64
  HeaderTableOffset = 16'u64
  HeaderTotalSizeOffset = 24'u64

type
  FsError* = enum
    fsOk,
    fsInvalidArchive,
    fsBadMagic,
    fsBadVersion,
    fsBadEntryCount,
    fsBadTable,
    fsBadTotalSize,
    fsBadEntryType,
    fsBadPath,
    fsDuplicatePath,
    fsBadParent,
    fsBadDataRange,
    fsBadArgument,
    fsNotFound,
    fsNotDir,
    fsIsDir,
    fsBadHandle,
    fsNameTooLong,
    fsTooManyFiles

  FsKind* = enum
    fkFile,
    fkDir

  FsStat* = object
    kind*: FsKind
    size*: uint64

  OpenSlot = object
    inUse: bool
    owner: TaskId
    node: int
    offset: uint64

var
  katanaInitramfsStart {.importc: "katana_initramfs_start".}: uint8
  katanaInitramfsEnd {.importc: "katana_initramfs_end".}: uint8

  archiveBase: ptr uint8 = nil
  archiveLengthValue: uint64 = 0'u64
  entryCountValue: int = 0
  fsReadyValue = false
  openSlots: array[MaxTasks, array[MaxFdsPerTask, OpenSlot]]
  cwdPaths: array[MaxTasks, array[MaxFsPathBuffer, uint8]]
  cwdLens: array[MaxTasks, int]

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc bootFailFs*(err: FsError) {.noreturn.} =
  discard serial.writeString("KATANA: BOOT FAIL: ")
  case err
  of fsInvalidArchive: discard serial.writeString("invalid initramfs archive")
  of fsBadMagic: discard serial.writeString("initramfs bad magic")
  of fsBadVersion: discard serial.writeString("initramfs bad version")
  of fsBadEntryCount: discard serial.writeString("initramfs bad entry count")
  of fsBadTable: discard serial.writeString("initramfs bad entry table")
  of fsBadTotalSize: discard serial.writeString("initramfs bad total size")
  of fsBadEntryType: discard serial.writeString("initramfs bad entry type")
  of fsBadPath: discard serial.writeString("initramfs bad path")
  of fsDuplicatePath: discard serial.writeString("initramfs duplicate path")
  of fsBadParent: discard serial.writeString("initramfs bad parent directory")
  of fsBadDataRange: discard serial.writeString("initramfs bad data range")
  else: discard serial.writeString("filesystem initialization error")
  discard serial.writeString("\n")
  katanaHalt()

proc byteAt(base: ptr uint8, off: uint64): uint8 {.inline.} =
  cast[ptr UncheckedArray[uint8]](base)[int(off)]

proc rd32(base: ptr uint8, off: uint64): uint32 {.inline.} =
  uint32(byteAt(base, off)) or
    (uint32(byteAt(base, off + 1'u64)) shl 8) or
    (uint32(byteAt(base, off + 2'u64)) shl 16) or
    (uint32(byteAt(base, off + 3'u64)) shl 24)

proc rd64(base: ptr uint8, off: uint64): uint64 {.inline.} =
  uint64(rd32(base, off)) or (uint64(rd32(base, off + 4'u64)) shl 32)

proc entryOffset(index: int): uint64 {.inline.} =
  ArchiveHeaderSize + uint64(index) * ArchiveEntrySize

proc entryType(base: ptr uint8, index: int): uint32 {.inline.} =
  rd32(base, entryOffset(index) + EntryTypeOffset)

proc entryPathLen(base: ptr uint8, index: int): uint32 {.inline.} =
  rd32(base, entryOffset(index) + EntryPathLenOffset)

proc entryDataOffset(base: ptr uint8, index: int): uint64 {.inline.} =
  rd64(base, entryOffset(index) + EntryDataOffsetOffset)

proc entryDataLen(base: ptr uint8, index: int): uint64 {.inline.} =
  rd64(base, entryOffset(index) + EntryDataLenOffset)

proc entryPathByte(base: ptr uint8, index: int, pos: int): uint8 {.inline.} =
  byteAt(base, entryOffset(index) + EntryPathOffset + uint64(pos))

proc magicOk(base: ptr uint8): bool =
  const magic = [uint8(ord('K')), uint8(ord('A')), uint8(ord('T')),
    uint8(ord('F')), uint8(ord('S')), uint8(ord('1')), 0'u8, 0'u8]
  for i in 0 ..< magic.len:
    if byteAt(base, uint64(i)) != magic[i]:
      return false
  true

proc pathEquals(base: ptr uint8, a, b: int): bool =
  let alen = int(entryPathLen(base, a))
  let blen = int(entryPathLen(base, b))
  if alen != blen:
    return false
  for k in 0 ..< alen:
    if entryPathByte(base, a, k) != entryPathByte(base, b, k):
      return false
  true

proc entryPathEquals(base: ptr uint8, index: int, path: ptr uint8,
    pathLen: int): bool =
  if int(entryPathLen(base, index)) != pathLen:
    return false
  let p = cast[ptr UncheckedArray[uint8]](path)
  for k in 0 ..< pathLen:
    if entryPathByte(base, index, k) != p[k]:
      return false
  true

proc validateEntryPath(base: ptr uint8, index: int): FsError =
  let plen = int(entryPathLen(base, index))
  if plen <= 0 or plen > MaxFsPathChars:
    return fsBadPath
  if entryPathByte(base, index, plen) != 0'u8:
    return fsBadPath
  var compStart = 0
  var k = 0
  while k <= plen:
    let isSlash = if k < plen: entryPathByte(base, index, k) == uint8(ord('/'))
      else: true
    if k < plen:
      let c = entryPathByte(base, index, k)
      if c == 0'u8 or c < 0x21'u8 or c > 0x7E'u8:
        return fsBadPath
      if c == uint8(ord('/')):
        if k == compStart:
          return fsBadPath
        let clen = k - compStart
        if clen == 1 and entryPathByte(base, index, compStart) ==
            uint8(ord('.')):
          return fsBadPath
        if clen == 2 and
            entryPathByte(base, index, compStart) == uint8(ord('.')) and
            entryPathByte(base, index, compStart + 1) == uint8(ord('.')):
          return fsBadPath
        compStart = k + 1
    else:
      if isSlash and compStart == plen:
        return fsBadPath
      if k == plen and compStart < plen:
        let clen = plen - compStart
        if clen == 1 and entryPathByte(base, index, compStart) ==
            uint8(ord('.')):
          return fsBadPath
        if clen == 2 and
            entryPathByte(base, index, compStart) == uint8(ord('.')) and
            entryPathByte(base, index, compStart + 1) == uint8(ord('.')):
          return fsBadPath
    inc k
  fsOk

proc findEntryPath(base: ptr uint8, count: int, path: ptr uint8,
    pathLen: int): int =
  for i in 0 ..< count:
    if entryPathEquals(base, i, path, pathLen):
      return i
  -1

proc validateRaw(base: ptr uint8, length: uint64): FsError =
  if base.isNil or length < ArchiveHeaderSize or
      length > MaxFsArchiveBytes:
    return fsInvalidArchive
  if not magicOk(base):
    return fsBadMagic
  if rd32(base, HeaderVersionOffset) != ArchiveVersion:
    return fsBadVersion
  let count = int(rd32(base, HeaderCountOffset))
  if count < 0 or count > MaxFsEntries:
    return fsBadEntryCount
  if rd64(base, HeaderTableOffset) != ArchiveHeaderSize:
    return fsBadTable
  if rd64(base, HeaderTotalSizeOffset) != length:
    return fsBadTotalSize
  let tableEnd = ArchiveHeaderSize + uint64(count) * ArchiveEntrySize
  if tableEnd > length:
    return fsBadTable

  for i in 0 ..< count:
    let etype = entryType(base, i)
    if etype != EntryTypeFile and etype != EntryTypeDir:
      return fsBadEntryType
    let pathErr = validateEntryPath(base, i)
    if pathErr != fsOk:
      return pathErr
    for j in 0 ..< i:
      if pathEquals(base, i, j):
        return fsDuplicatePath
    let dataOff = entryDataOffset(base, i)
    let dataLen = entryDataLen(base, i)
    if dataOff < tableEnd or dataOff > length or
        dataLen > length - dataOff:
      return fsBadDataRange
    if etype == EntryTypeDir and dataLen != 0'u64:
      return fsBadDataRange

  for i in 0 ..< count:
    let plen = int(entryPathLen(base, i))
    var lastSlash = -1
    for k in 0 ..< plen:
      if entryPathByte(base, i, k) == uint8(ord('/')):
        lastSlash = k
    if lastSlash >= 0:
      var parentPath: array[MaxFsPathBuffer, uint8]
      for k in 0 ..< lastSlash:
        parentPath[k] = entryPathByte(base, i, k)
      parentPath[lastSlash] = 0'u8
      let parent = findEntryPath(base, count, addr parentPath[0], lastSlash)
      if parent < 0 or entryType(base, parent) != EntryTypeDir:
        return fsBadParent
  fsOk

proc fsValidateArchive*(image: ptr uint8, length: uint64): FsError =
  validateRaw(image, length)

proc fsInit*(): FsError =
  ## Validate and publish the embedded initramfs. A failed validation leaves
  ## the filesystem unready rather than partially accepting the archive.
  if fsReadyValue:
    return fsOk
  let start = addr katanaInitramfsStart
  let length = cast[uint64](addr katanaInitramfsEnd) -
    cast[uint64](addr katanaInitramfsStart)
  let err = validateRaw(start, length)
  if err != fsOk:
    return err
  for owner in 0 ..< int(MaxTasks):
    for fd in 0 ..< MaxFdsPerTask:
      openSlots[owner][fd] = OpenSlot()
    cwdLens[owner] = 0
    for k in 0 ..< MaxFsPathBuffer:
      cwdPaths[owner][k] = 0'u8
  archiveBase = start
  archiveLengthValue = length
  entryCountValue = int(rd32(start, HeaderCountOffset))
  fsReadyValue = true
  fsOk

proc fsReady*(): bool {.inline.} =
  fsReadyValue

proc fsArchiveBytes*(): uint64 {.inline.} =
  archiveLengthValue

proc fsEntryCount*(): int {.inline.} =
  entryCountValue

proc fsKindWire*(kind: FsKind): uint64 {.inline.} =
  if kind == fkFile: 1'u64 else: 2'u64

proc normalizePath(src: ptr uint8, srcLen: uint64,
    dst: var array[MaxFsPathBuffer, uint8], outLen: var int): FsError =
  outLen = 0
  if src.isNil or srcLen == 0'u64:
    return fsBadPath
  let s = cast[ptr UncheckedArray[uint8]](src)
  var dstLen = 0
  var i = 0'u64
  while i < srcLen:
    while i < srcLen and s[int(i)] == uint8(ord('/')):
      i = i + 1'u64
    if i >= srcLen:
      break
    let start = i
    while i < srcLen and s[int(i)] != uint8(ord('/')):
      if s[int(i)] == 0'u8:
        return fsBadPath
      i = i + 1'u64
    let clen = int(i - start)
    if clen == 1 and s[int(start)] == uint8(ord('.')):
      continue
    if clen == 2 and s[int(start)] == uint8(ord('.')) and
        s[int(start) + 1] == uint8(ord('.')):
      var p = dstLen
      while p > 0 and dst[p - 1] != uint8(ord('/')):
        dec p
      if p > 0:
        dstLen = p - 1
      else:
        dstLen = 0
      continue
    let prefix = if dstLen > 0: 1 else: 0
    if dstLen + prefix + clen > MaxFsPathChars:
      return fsNameTooLong
    if prefix == 1:
      dst[dstLen] = uint8(ord('/'))
      inc dstLen
    for k in 0 ..< clen:
      dst[dstLen + k] = s[int(start) + k]
    dstLen += clen
  dst[dstLen] = 0'u8
  outLen = dstLen
  fsOk

proc normalizeForTask(owner: TaskId, path: ptr uint8, pathLen: uint64,
    dst: var array[MaxFsPathBuffer, uint8], outLen: var int): FsError =
  outLen = 0
  if not fsReadyValue:
    return fsInvalidArchive
  if path.isNil or pathLen == 0'u64:
    return fsBadPath
  let s = cast[ptr UncheckedArray[uint8]](path)
  if s[0] == uint8(ord('/')):
    return normalizePath(path, pathLen, dst, outLen)
  let idx = int(owner)
  if idx < 0 or idx >= int(MaxTasks):
    return fsBadHandle
  let cwdLen = cwdLens[idx]
  var combined: array[TaskPathMaxInput, uint8]
  var total = 0
  if cwdLen > 0:
    for k in 0 ..< cwdLen:
      combined[total] = cwdPaths[idx][k]
      inc total
    combined[total] = uint8(ord('/'))
    inc total
  if pathLen > uint64(TaskPathMaxInput - total):
    return fsNameTooLong
  for k in 0 ..< int(pathLen):
    combined[total + k] = s[k]
  total += int(pathLen)
  normalizePath(addr combined[0], uint64(total), dst, outLen)

proc resolveNormalized(norm: var array[MaxFsPathBuffer, uint8],
    normLen: int, outNode: var int): FsError =
  outNode = -1
  if normLen == 0:
    return fsOk
  var pos = 0
  while pos < normLen:
    var stop = pos
    while stop < normLen and norm[stop] != uint8(ord('/')):
      inc stop
    let node = findEntryPath(archiveBase, entryCountValue, addr norm[0], stop)
    if node < 0:
      return fsNotFound
    if stop < normLen:
      if entryType(archiveBase, node) != EntryTypeDir:
        return fsNotDir
    else:
      outNode = node
      return fsOk
    pos = stop + 1
  fsNotFound

proc fsResolveBytes*(path: ptr uint8, pathLen: uint64,
    outNode: var int): FsError =
  ## Resolve a path relative to the archive root. `outNode` is -1 for the root
  ## directory, otherwise an archive entry index.
  outNode = -1
  if not fsReadyValue:
    return fsInvalidArchive
  if path.isNil or pathLen == 0'u64:
    return fsBadPath
  var norm: array[MaxFsPathBuffer, uint8]
  var normLen = 0
  let nerr = normalizePath(path, pathLen, norm, normLen)
  if nerr != fsOk:
    return nerr
  resolveNormalized(norm, normLen, outNode)

proc fsResolveForTask*(owner: TaskId, path: ptr uint8, pathLen: uint64,
    outNode: var int): FsError =
  ## Resolve a path against the task's working directory. Absolute paths start
  ## at the archive root; relative paths are joined to the task's cwd first.
  outNode = -1
  var norm: array[MaxFsPathBuffer, uint8]
  var normLen = 0
  let nerr = normalizeForTask(owner, path, pathLen, norm, normLen)
  if nerr != fsOk:
    return nerr
  resolveNormalized(norm, normLen, outNode)

proc fsNodeStat*(node: int, outStat: var FsStat): FsError

proc fsChdirForTask*(owner: TaskId, path: ptr uint8, pathLen: uint64): FsError =
  let idx = int(owner)
  if idx < 0 or idx >= int(MaxTasks):
    return fsBadHandle
  var norm: array[MaxFsPathBuffer, uint8]
  var normLen = 0
  let nerr = normalizeForTask(owner, path, pathLen, norm, normLen)
  if nerr != fsOk:
    return nerr
  var node = -1
  let rerr = resolveNormalized(norm, normLen, node)
  if rerr != fsOk:
    return rerr
  var stat: FsStat
  let serr = fsNodeStat(node, stat)
  if serr != fsOk:
    return serr
  if stat.kind != fkDir:
    return fsNotDir
  cwdLens[idx] = normLen
  for k in 0 ..< MaxFsPathBuffer:
    cwdPaths[idx][k] = if k < normLen: norm[k] else: 0'u8
  fsOk

proc fsGetCwdForTask*(owner: TaskId, dst: ptr uint8, dstSize: uint64,
    outLen: var uint64): FsError =
  outLen = 0'u64
  let idx = int(owner)
  if idx < 0 or idx >= int(MaxTasks) or not fsReadyValue:
    return fsBadHandle
  let cwdLen = cwdLens[idx]
  let displayLen = if cwdLen == 0: 1 else: cwdLen + 1
  let need = uint64(displayLen) + 1'u64
  if dst.isNil or dstSize < need:
    return fsBadArgument
  let d = cast[ptr UncheckedArray[uint8]](dst)
  d[0] = uint8(ord('/'))
  for k in 0 ..< cwdLen:
    d[1 + k] = cwdPaths[idx][k]
  d[displayLen] = 0'u8
  outLen = uint64(displayLen)
  fsOk

proc fsResetCwdForTask*(owner: TaskId) =
  let idx = int(owner)
  if idx < 0 or idx >= int(MaxTasks):
    return
  cwdLens[idx] = 0
  for k in 0 ..< MaxFsPathBuffer:
    cwdPaths[idx][k] = 0'u8

proc fsInheritCwdForTask*(child, parent: TaskId) =
  let ci = int(child)
  if ci < 0 or ci >= int(MaxTasks):
    return
  fsResetCwdForTask(child)
  let pi = int(parent)
  if pi < 0 or pi >= int(MaxTasks):
    return
  let plen = cwdLens[pi]
  cwdLens[ci] = plen
  for k in 0 ..< plen:
    cwdPaths[ci][k] = cwdPaths[pi][k]

proc fsNodeStat*(node: int, outStat: var FsStat): FsError =
  if not fsReadyValue:
    return fsInvalidArchive
  if node == -1:
    outStat.kind = fkDir
    outStat.size = 0'u64
    return fsOk
  if node < 0 or node >= entryCountValue:
    return fsNotFound
  if entryType(archiveBase, node) == EntryTypeDir:
    outStat.kind = fkDir
    outStat.size = 0'u64
  else:
    outStat.kind = fkFile
    outStat.size = entryDataLen(archiveBase, node)
  fsOk

proc fsNodeData*(node: int, outPtr: var ptr uint8,
    outLen: var uint64): FsError =
  if not fsReadyValue:
    return fsInvalidArchive
  if node < 0 or node >= entryCountValue:
    return fsNotFound
  if entryType(archiveBase, node) == EntryTypeDir:
    return fsIsDir
  outPtr = cast[ptr uint8](cast[uint64](archiveBase) +
    entryDataOffset(archiveBase, node))
  outLen = entryDataLen(archiveBase, node)
  fsOk

proc validSlot(owner: TaskId, fd: int): bool {.inline.} =
  owner < TaskId(MaxTasks) and fd >= FirstFileFd and fd < MaxFdsPerTask and
    openSlots[int(owner)][fd].inUse and
    openSlots[int(owner)][fd].owner == owner

proc fsOpenForTask*(owner: TaskId, path: ptr uint8, pathLen: uint64,
    outFd: var int): FsError =
  outFd = -1
  if owner >= TaskId(MaxTasks):
    return fsBadHandle
  var node = -1
  let err = fsResolveForTask(owner, path, pathLen, node)
  if err != fsOk:
    return err
  var slot = -1
  for fd in FirstFileFd ..< MaxFdsPerTask:
    if not openSlots[int(owner)][fd].inUse:
      slot = fd
      break
  if slot < 0:
    return fsTooManyFiles
  openSlots[int(owner)][slot] = OpenSlot(inUse: true, owner: owner,
    node: node, offset: 0'u64)
  outFd = slot
  fsOk

proc fsCloseForTask*(owner: TaskId, fd: int): FsError =
  if not validSlot(owner, fd):
    return fsBadHandle
  openSlots[int(owner)][fd] = OpenSlot()
  fsOk

proc fsReadForTask*(owner: TaskId, fd: int, dst: ptr uint8,
    maxLen: uint64, outN: var uint64): FsError =
  outN = 0'u64
  if not validSlot(owner, fd):
    return fsBadHandle
  let slot = addr openSlots[int(owner)][fd]
  if slot.node == -1 or entryType(archiveBase, slot.node) == EntryTypeDir:
    return fsIsDir
  let size = entryDataLen(archiveBase, slot.node)
  if slot.offset >= size:
    return fsOk
  var n = maxLen
  let available = size - slot.offset
  if n > available:
    n = available
  if n > MaxFsReadChunk:
    n = MaxFsReadChunk
  if n == 0'u64:
    return fsOk
  if dst.isNil:
    return fsBadArgument
  let src = cast[uint64](archiveBase) +
    entryDataOffset(archiveBase, slot.node) + slot.offset
  let s = cast[ptr UncheckedArray[uint8]](src)
  let d = cast[ptr UncheckedArray[uint8]](dst)
  var i = 0'u64
  while i < n:
    d[int(i)] = s[int(i)]
    i = i + 1'u64
  slot.offset = slot.offset + n
  outN = n
  fsOk

proc fsRollbackForTask*(owner: TaskId, fd: int, amount: uint64): FsError =
  ## Undo an offset advance when a staged user copy faults before completion.
  if not validSlot(owner, fd):
    return fsBadHandle
  let slot = addr openSlots[int(owner)][fd]
  if amount > slot.offset:
    return fsBadArgument
  slot.offset = slot.offset - amount
  fsOk

proc isDirectChild(dirNode, index: int): bool =
  let plen = int(entryPathLen(archiveBase, index))
  if dirNode == -1:
    for k in 0 ..< plen:
      if entryPathByte(archiveBase, index, k) == uint8(ord('/')):
        return false
    return true
  let parentLen = int(entryPathLen(archiveBase, dirNode))
  if plen <= parentLen + 1:
    return false
  for k in 0 ..< parentLen:
    if entryPathByte(archiveBase, index, k) !=
        entryPathByte(archiveBase, dirNode, k):
      return false
  if entryPathByte(archiveBase, index, parentLen) != uint8(ord('/')):
    return false
  for k in parentLen + 1 ..< plen:
    if entryPathByte(archiveBase, index, k) == uint8(ord('/')):
      return false
  true

proc put64Wire(dst: var array[DirEntrySize, uint8], off: int,
    value: uint64) =
  for b in 0 ..< 8:
    dst[off + b] = uint8((value shr (b * 8)) and 0xFF'u64)

proc fillDirEntry(dst: ptr uint8, index: int) =
  var wire: array[DirEntrySize, uint8]
  for i in 0 ..< DirEntrySize:
    wire[i] = 0'u8
  let plen = int(entryPathLen(archiveBase, index))
  var nameStart = 0
  for k in 0 ..< plen:
    if entryPathByte(archiveBase, index, k) == uint8(ord('/')):
      nameStart = k + 1
  let nameLen = plen - nameStart
  let kind = if entryType(archiveBase, index) == EntryTypeDir: 2'u64
    else: 1'u64
  put64Wire(wire, 0, kind)
  put64Wire(wire, 8, uint64(nameLen))
  for k in 0 ..< nameLen:
    wire[16 + k] = entryPathByte(archiveBase, index, nameStart + k)
  let d = cast[ptr UncheckedArray[uint8]](dst)
  for i in 0 ..< DirEntrySize:
    d[i] = wire[i]

proc fsGetDentsForTask*(owner: TaskId, fd: int, dst: ptr uint8,
    maxEntries: uint64, outCount: var uint64): FsError =
  outCount = 0'u64
  if not validSlot(owner, fd):
    return fsBadHandle
  let slot = addr openSlots[int(owner)][fd]
  if slot.node >= 0 and entryType(archiveBase, slot.node) != EntryTypeDir:
    return fsNotDir
  var limit = maxEntries
  if limit > uint64(MaxDirBatch):
    limit = uint64(MaxDirBatch)
  if limit == 0'u64:
    return fsOk
  if dst.isNil:
    return fsBadArgument
  var childPos = 0'u64
  var written = 0'u64
  for i in 0 ..< entryCountValue:
    if isDirectChild(slot.node, i):
      if childPos >= slot.offset and written < limit:
        let entryDst = cast[ptr uint8](cast[uint64](dst) +
          written * uint64(DirEntrySize))
        fillDirEntry(entryDst, i)
        written = written + 1'u64
      childPos = childPos + 1'u64
      if written == limit:
        break
  slot.offset = slot.offset + written
  outCount = written
  fsOk

proc fsCloseAllForTask*(owner: TaskId) =
  if owner >= TaskId(MaxTasks):
    return
  for fd in 0 ..< MaxFdsPerTask:
    openSlots[int(owner)][fd] = OpenSlot()

proc fsOpenHandleCount*(): int =
  var count = 0
  for owner in 0 ..< int(MaxTasks):
    for fd in 0 ..< MaxFdsPerTask:
      if openSlots[owner][fd].inUse:
        inc count
  count
