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
import ./exceptions
import ./serial
import ./fs2
import ./tasks
import ./tty
import ./timer

const
  MaxFsArchiveBytes* = 512'u64 * 1024'u64
  FsOpenWriteAccess* = 1'u64
  FsOpenReadWriteAccess* = 2'u64
  FsOpenAccessMask* = 3'u64
  FsOpenCreate* = 4'u64
  FsOpenTruncate* = 8'u64
  FsOpenCloexec* = 16'u64
  FsOpenNonblock* = 32'u64
  FcntlDupFd* = 0'u64
  FcntlGetFd* = 1'u64
  FcntlSetFd* = 2'u64
  FcntlGetFl* = 3'u64
  FcntlSetFl* = 4'u64
  FcntlDupFdCloexec* = 5'u64
  FdFlagCloexec* = 1'u64
  MaxPipes* = 8
  PipeBufferSize* = 1024
  MaxFsSeekOffset* = 262144'u64
  MaxMergedChildren = 64
  MaxFsEntries* = 32
  MaxFsPathChars* = 39
  MaxFsPathBuffer* = 40
  DirEntrySize* = 64
  StatSize* = 64
  FsPermExec* = 1'u32
  FsPermWrite* = 2'u32
  FsPermRead* = 4'u32
  FsPermWriteSearch* = FsPermWrite or FsPermExec
  FsChownKeep* = 0xFFFFFFFF'u64
  MaxSymlinkExpansions = 8
  MaxResolveWork = 2048
  MaxFdsPerTask* = 8
  FirstFileFd* = 3 # first fd normally used by files after default 0/1/2
  MaxOpenFilesPerTask* = MaxFdsPerTask
  MaxOpenFilesSystem* = MaxTasks * MaxFdsPerTask
  MaxDirBatch* = 16
  MaxFsReadChunk* = 4096'u64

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
    fsTooManyFiles,
    fsExists,
    fsNotEmpty,
    fsBusy,
    fsNoSpace,
    fsReadOnly,
    fsFileTooBig,
    fsPermission,
    fsIoError,
    fsNoDataDisk,
    fsBadWritable,
    fsWouldBlock,
    fsBrokenPipe,
    fsLoop

  FsKind* = enum
    fkFile,
    fkDir,
    fkSymlink

  FsStat* = object
    kind*: FsKind
    size*: uint64
    mode*: uint32
    uid*: uint32
    gid*: uint32
    atime*: uint64
    mtime*: uint64
    ctime*: uint64

  FsFdKind* = enum
    fdkInvalid,
    fdkFile,
    fdkTerminal,
    fdkPipe

  OpenSlot = object
    inUse: bool
    desc: int
    flags: uint64

  DescriptorKind = enum
    dkFile,
    dkTerminal,
    dkPipe

  OpenDescription = object
    inUse: bool
    kind: DescriptorKind
    node: int
    offset: uint64
    access: uint8
    refs: uint32
    pipe: int
    pipeWrite: bool
    nonblock: bool

  Pipe = object
    inUse: bool
    buffer: array[PipeBufferSize, uint8]
    head: uint32
    tail: uint32
    count: uint32
    readClosed: bool
    writeClosed: bool
    waitChannel: uint32

var
  katanaInitramfsStart {.importc: "katana_initramfs_start".}: uint8
  katanaInitramfsEnd {.importc: "katana_initramfs_end".}: uint8

  archiveBase: ptr uint8 = nil
  archiveLengthValue: uint64 = 0'u64
  entryCountValue: int = 0
  fsReadyValue = false
  openSlots: array[MaxTasks, array[MaxFdsPerTask, OpenSlot]]
  descriptions: array[MaxOpenFilesSystem, OpenDescription]
  pipes: array[MaxPipes, Pipe]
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
  of fsNoDataDisk: discard serial.writeString("no KATFS2 data disk")
  of fsBadWritable: discard serial.writeString("invalid KATFS2 data disk")
  of fsIoError: discard serial.writeString("KATFS2 I/O error")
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

proc fsCloseAllForTask*(owner: TaskId)
proc fsInitDefaultFdsForTask*(owner: TaskId): bool
proc fsForkForTask*(child, parent: TaskId): bool
proc fsInheritCwdForTask*(child, parent: TaskId)
proc fsResetCwdForTask*(owner: TaskId)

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
      openSlots[owner][fd] = OpenSlot(inUse: false, desc: -1, flags: 0'u64)
    cwdLens[owner] = 0
    for k in 0 ..< MaxFsPathBuffer:
      cwdPaths[owner][k] = 0'u8
  for i in 0 ..< MaxOpenFilesSystem:
    descriptions[i] = OpenDescription(inUse: false, kind: dkFile, node: 0,
      offset: 0'u64, access: 0'u8, refs: 0'u32, pipe: -1,
      pipeWrite: false, nonblock: false)
  for i in 0 ..< MaxPipes:
    pipes[i] = Pipe()
  archiveBase = start
  archiveLengthValue = length
  entryCountValue = int(rd32(start, HeaderCountOffset))
  fsReadyValue = true
  setTaskFsHooks(fsCloseAllForTask, fsInheritCwdForTask, fsResetCwdForTask,
    fsInitDefaultFdsForTask, fsForkForTask)
  fsOk

proc fsReady*(): bool {.inline.} =
  fsReadyValue

proc fsArchiveBytes*(): uint64 {.inline.} =
  archiveLengthValue

proc fsEntryCount*(): int {.inline.} =
  entryCountValue

proc fsKindWire*(kind: FsKind): uint64 {.inline.} =
  case kind
  of fkFile: 1'u64
  of fkDir: 2'u64
  of fkSymlink: 3'u64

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

proc fs2ToFsError(err: Fs2Error): FsError =
  case err
  of f2Ok: fsOk
  of f2NotFound: fsNotFound
  of f2Exists: fsExists
  of f2NotEmpty: fsNotEmpty
  of f2Busy: fsBusy
  of f2NameTooLong: fsNameTooLong
  of f2InvalidRename: fsBadArgument
  of f2IsDir: fsIsDir
  of f2NotDir: fsNotDir
  of f2ReadOnly: fsReadOnly
  of f2NoSpace: fsNoSpace
  of f2TooBig: fsFileTooBig
  of f2BadHandle: fsBadHandle
  of f2BadPath: fsBadPath
  of f2NoDevice, f2InitFailed: fsNoDataDisk
  of f2IoError, f2FlushFailed: fsIoError
  of f2BadSuperblock, f2BadGeometry, f2BadEntry, f2DuplicatePath,
      f2BadBitmap, f2BadExtent, f2Overlap, f2BadJournal: fsBadWritable
  else: fsBadArgument

proc writableNode(index: int): int {.inline.} =
  -2 - index

proc isWritableNode(node: int): bool {.inline.} =
  node <= -2

proc writableIndex(node: int): int {.inline.} =
  -2 - node

proc nodeIsDir(node: int): bool =
  if node == -1:
    return true
  if isWritableNode(node):
    return fs2EntryIsDir(writableIndex(node))
  node >= 0 and node < entryCountValue and
    entryType(archiveBase, node) == EntryTypeDir

proc nodePathLen(node: int): int =
  if isWritableNode(node):
    fs2EntryPathLen(writableIndex(node))
  elif node >= 0 and node < entryCountValue:
    int(entryPathLen(archiveBase, node))
  else:
    0

proc nodePathByte(node: int, pos: int): uint8 =
  if isWritableNode(node):
    fs2EntryPathByte(writableIndex(node), pos)
  elif node >= 0 and node < entryCountValue:
    entryPathByte(archiveBase, node, pos)
  else:
    0'u8

proc nodeSize(node: int): uint64 =
  if isWritableNode(node):
    fs2EntrySize(writableIndex(node))
  elif node >= 0 and node < entryCountValue and
      entryType(archiveBase, node) == EntryTypeFile:
    entryDataLen(archiveBase, node)
  else:
    0'u64

proc nodeIsSymlink(node: int): bool =
  isWritableNode(node) and fs2EntryIsSymlink(writableIndex(node))

proc nodeReadSymlink(node: int, dst: ptr uint8, maxLen: uint64,
    outLen: var uint64): FsError =
  outLen = 0'u64
  if not isWritableNode(node) or not nodeIsSymlink(node):
    return fsBadArgument
  let err = fs2ReadSymlink(writableIndex(node), dst, maxLen, outLen)
  if err != f2Ok:
    return fs2ToFsError(err)
  fsOk

proc lookupExactOverlay(path: ptr uint8, pathLen: int,
    outNode: var int): FsError =
  outNode = -1
  if pathLen == 0:
    return fsOk
  if fs2Mounted():
    var widx = -1
    let ferr = fs2FindPath(path, pathLen, widx)
    if ferr == f2Ok:
      outNode = writableNode(widx)
      return fsOk
    if ferr != f2NotFound:
      return fs2ToFsError(ferr)
  let aidx = findEntryPath(archiveBase, entryCountValue, path, pathLen)
  if aidx >= 0:
    outNode = aidx
    return fsOk
  fsNotFound

proc nodeMeta(node: int, outMode: var uint32, outUid,
    outGid: var uint32): bool =
  if node == -1:
    outMode = 0o755'u32
    outUid = 0'u32
    outGid = 0'u32
    return true
  if isWritableNode(node):
    let idx = writableIndex(node)
    if idx < 0 or idx >= Fs2MaxEntries or
        fs2EntryKind(idx) == KindFree:
      return false
    outMode = fs2EntryMode(idx)
    outUid = fs2EntryUid(idx)
    outGid = fs2EntryGid(idx)
    return true
  if node >= 0 and node < entryCountValue:
    outMode = 0o555'u32
    outUid = 0'u32
    outGid = 0'u32
    return true
  false

proc nodeAccessForIds(node: int, uid, gid: uint32, need: uint32): FsError =
  if uid == 0'u32:
    return fsOk
  var mode = 0'u32
  var owner = 0'u32
  var group = 0'u32
  if not nodeMeta(node, mode, owner, group):
    return fsNotFound
  var bits = 0'u32
  if owner == uid:
    bits = (mode shr 6) and 7'u32
  elif group == gid:
    bits = (mode shr 3) and 7'u32
  else:
    bits = mode and 7'u32
  if (bits and need) != need:
    return fsPermission
  fsOk

proc fsNodeAccessForTask*(owner: TaskId, node: int, need: uint32): FsError =
  nodeAccessForIds(node, taskUid(owner), taskGid(owner), need)

proc checkParentAccessForTask(owner: TaskId, path: ptr uint8, pathLen: int,
    need: uint32): FsError =
  if path.isNil or pathLen <= 0:
    return fsBadPath
  var slash = pathLen - 1
  while slash >= 0:
    if byteAt(path, uint64(slash)) == uint8(ord('/')):
      break
    dec slash
  let parentLen = if slash >= 0: slash else: 0
  var parentNode = -1
  let perr = lookupExactOverlay(path, parentLen, parentNode)
  if perr != fsOk:
    return perr
  if not nodeIsDir(parentNode):
    return fsNotDir
  nodeAccessForIds(parentNode, taskUid(owner), taskGid(owner), need)

proc checkParentWritableForTask(owner: TaskId, path: ptr uint8,
    pathLen: int): FsError =
  checkParentAccessForTask(owner, path, pathLen, FsPermWriteSearch)

proc copyResolvedNorm(src: var array[MaxFsPathBuffer, uint8], srcLen: int,
    dst: var array[MaxFsPathBuffer, uint8], dstLen: var int) {.inline.} =
  dstLen = srcLen
  for k in 0 ..< srcLen:
    dst[k] = src[k]
  for k in srcLen ..< MaxFsPathBuffer:
    dst[k] = 0'u8

proc resolvePathForTask(owner: TaskId, path: ptr uint8, pathLen: uint64,
    followFinal, allowMissing: bool, outNode: var int,
    outMissing: var bool, outNorm: var array[MaxFsPathBuffer, uint8],
    outNormLen: var int): FsError =
  outNode = -1
  outMissing = false
  outNormLen = 0
  if not fsReadyValue:
    return fsInvalidArchive
  if path.isNil or pathLen == 0'u64:
    return fsBadPath
  if pathLen > uint64(MaxResolveWork):
    return fsNameTooLong
  let s = cast[ptr UncheckedArray[uint8]](path)
  for i in 0 ..< int(pathLen):
    if s[i] == 0'u8:
      return fsBadPath
  var resolved: array[MaxFsPathBuffer, uint8]
  var resolvedLen = 0
  if s[0] == uint8(ord('/')):
    resolvedLen = 0
  else:
    let idx = int(owner)
    if idx < 0 or idx >= int(MaxTasks):
      return fsBadHandle
    resolvedLen = cwdLens[idx]
    for k in 0 ..< resolvedLen:
      resolved[k] = cwdPaths[idx][k]
  var work: array[MaxResolveWork, uint8]
  var workPos = 0
  var workLen = int(pathLen)
  for i in 0 ..< workLen:
    work[i] = s[i]
  var expansions = 0
  while true:
    while workPos < workLen and work[workPos] == uint8(ord('/')):
      inc workPos
    if workPos >= workLen:
      var node = -1
      let lerr = lookupExactOverlay(addr resolved[0], resolvedLen, node)
      if lerr != fsOk:
        return lerr
      outNode = node
      copyResolvedNorm(resolved, resolvedLen, outNorm, outNormLen)
      return fsOk
    var searchDir = -1
    let serr = lookupExactOverlay(addr resolved[0], resolvedLen, searchDir)
    if serr != fsOk:
      return serr
    if not nodeIsDir(searchDir):
      return fsNotDir
    let dirAccess = nodeAccessForIds(searchDir, taskUid(owner),
      taskGid(owner), FsPermExec)
    if dirAccess != fsOk:
      return dirAccess
    let compStart = workPos
    while workPos < workLen and work[workPos] != uint8(ord('/')):
      inc workPos
    let compEnd = workPos
    let compLen = compEnd - compStart
    var trailingSlash = false
    if workPos < workLen and work[workPos] == uint8(ord('/')):
      trailingSlash = true
      while workPos < workLen and work[workPos] == uint8(ord('/')):
        inc workPos
    let more = workPos < workLen
    if compLen == 1 and work[compStart] == uint8(ord('.')):
      continue
    if compLen == 2 and work[compStart] == uint8(ord('.')) and
        work[compStart + 1] == uint8(ord('.')):
      if resolvedLen > 0:
        var p = resolvedLen
        while p > 0 and resolved[p - 1] != uint8(ord('/')):
          dec p
        if p > 0:
          resolvedLen = p - 1
        else:
          resolvedLen = 0
      continue
    let oldResolvedLen = resolvedLen
    if resolvedLen > 0:
      if resolvedLen + 1 + compLen > MaxFsPathChars:
        return fsNameTooLong
      resolved[resolvedLen] = uint8(ord('/'))
      inc resolvedLen
    else:
      if compLen > MaxFsPathChars:
        return fsNameTooLong
    for k in 0 ..< compLen:
      resolved[resolvedLen + k] = work[compStart + k]
    resolvedLen += compLen
    var node = -1
    let lerr = lookupExactOverlay(addr resolved[0], resolvedLen, node)
    if lerr == fsNotFound:
      if more or trailingSlash:
        return fsNotFound
      if allowMissing:
        outMissing = true
        outNode = -1
        copyResolvedNorm(resolved, resolvedLen, outNorm, outNormLen)
        return fsOk
      return fsNotFound
    elif lerr != fsOk:
      return lerr
    let finalComponent = not more
    if nodeIsSymlink(node):
      if finalComponent and not followFinal and not trailingSlash:
        outNode = node
        copyResolvedNorm(resolved, resolvedLen, outNorm, outNormLen)
        return fsOk
      inc expansions
      if expansions > MaxSymlinkExpansions:
        return fsLoop
      var target: array[Fs2MaxSymlinkBytes, uint8]
      var targetLen = 0'u64
      let terr = nodeReadSymlink(node, addr target[0],
        uint64(Fs2MaxSymlinkBytes), targetLen)
      if terr != fsOk:
        return terr
      if targetLen == 0'u64:
        return fsBadArgument
      let tlen = int(targetLen)
      if target[0] == uint8(ord('/')):
        resolvedLen = 0
      else:
        resolvedLen = oldResolvedLen
      let oldRemLen = workLen - workPos
      for k in 0 ..< oldRemLen:
        work[k] = work[workPos + k]
      let sepLen = if oldRemLen > 0 or trailingSlash: 1 else: 0
      let addLen = tlen + sepLen
      if addLen + oldRemLen > work.len:
        return fsNameTooLong
      var idx = oldRemLen - 1
      while idx >= 0:
        work[idx + addLen] = work[idx]
        dec idx
      for k in 0 ..< tlen:
        work[k] = target[k]
      if sepLen == 1:
        work[tlen] = uint8(ord('/'))
      workLen = addLen + oldRemLen
      workPos = 0
      continue
    if finalComponent:
      if trailingSlash and not nodeIsDir(node):
        return fsNotDir
      outNode = node
      copyResolvedNorm(resolved, resolvedLen, outNorm, outNormLen)
      return fsOk
    if not nodeIsDir(node):
      return fsNotDir
  fsNotFound

proc resolveOverlayNormalized(norm: var array[MaxFsPathBuffer, uint8],
    normLen: int, outNode: var int): FsError =
  outNode = -1
  if not fsReadyValue:
    return fsInvalidArchive
  if normLen == 0:
    return fsOk
  var pos = 0
  while pos < normLen:
    var stop = pos
    while stop < normLen and norm[stop] != uint8(ord('/')):
      inc stop
    var node = -1
    var found = false
    if fs2Mounted():
      var widx = -1
      let ferr = fs2FindPath(addr norm[0], stop, widx)
      if ferr == f2Ok:
        node = writableNode(widx)
        found = true
      elif ferr != f2NotFound:
        return fs2ToFsError(ferr)
    if not found:
      let aidx = findEntryPath(archiveBase, entryCountValue, addr norm[0],
        stop)
      if aidx >= 0:
        node = aidx
        found = true
    if not found:
      return fsNotFound
    if stop < normLen:
      if not nodeIsDir(node):
        return fsNotDir
    else:
      outNode = node
      return fsOk
    pos = stop + 1
  fsNotFound

proc fsResolveForTask*(owner: TaskId, path: ptr uint8, pathLen: uint64,
    outNode: var int): FsError =
  ## Resolve a path against the task's working directory over the writable
  ## overlay and initramfs fallback, following symlinks including the final
  ## component.
  outNode = -1
  var norm: array[MaxFsPathBuffer, uint8]
  var normLen = 0
  var missing = false
  resolvePathForTask(owner, path, pathLen, true, false, outNode, missing,
    norm, normLen)

proc fsMountWritable*(): FsError =
  if not fsReadyValue:
    return fsInvalidArchive
  if fs2Mounted():
    return fsOk
  let err = fs2Mount()
  if err != f2Ok:
    return fs2ToFsError(err)
  var temp: array[MaxFsPathBuffer, uint8]
  for i in 0 ..< Fs2MaxEntries:
    if not fs2EntryIsLive(i):
      continue
    let plen = fs2EntryPathLen(i)
    var lastSlash = -1
    for k in 0 ..< plen:
      temp[k] = fs2EntryPathByte(i, k)
      if temp[k] == uint8(ord('/')):
        lastSlash = k
    if lastSlash >= 0:
      var pnode = -1
      let rerr = resolveOverlayNormalized(temp, lastSlash, pnode)
      if rerr != fsOk or not nodeIsDir(pnode):
        return fsBadWritable
  fsOk

proc fsNodeStat*(node: int, outStat: var FsStat): FsError

proc fsChdirForTask*(owner: TaskId, path: ptr uint8, pathLen: uint64): FsError =
  let idx = int(owner)
  if idx < 0 or idx >= int(MaxTasks):
    return fsBadHandle
  var norm: array[MaxFsPathBuffer, uint8]
  var normLen = 0
  var node = -1
  var missing = false
  let rerr = resolvePathForTask(owner, path, pathLen, true, false,
    node, missing, norm, normLen)
  if rerr != fsOk:
    return rerr
  var stat: FsStat
  let serr = fsNodeStat(node, stat)
  if serr != fsOk:
    return serr
  if stat.kind != fkDir:
    return fsNotDir
  let accessErr = nodeAccessForIds(node, taskUid(owner), taskGid(owner),
    FsPermExec)
  if accessErr != fsOk:
    return accessErr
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
  outStat = FsStat()
  if node == -1:
    outStat.kind = fkDir
    outStat.size = 0'u64
    outStat.mode = 0o755'u32
    return fsOk
  if isWritableNode(node):
    let idx = writableIndex(node)
    if idx < 0 or idx >= Fs2MaxEntries:
      return fsNotFound
    let kind = fs2EntryKind(idx)
    if kind == KindFree or kind == KindUnlinked:
      return fsNotFound
    if kind == KindDir:
      outStat.kind = fkDir
      outStat.size = 0'u64
    elif kind == KindSymlink:
      outStat.kind = fkSymlink
      outStat.size = fs2EntrySize(idx)
    else:
      outStat.kind = fkFile
      outStat.size = fs2EntrySize(idx)
    outStat.mode = fs2EntryMode(idx)
    outStat.uid = fs2EntryUid(idx)
    outStat.gid = fs2EntryGid(idx)
    outStat.atime = fs2EntryAtime(idx)
    outStat.mtime = fs2EntryMtime(idx)
    outStat.ctime = fs2EntryCtime(idx)
    return fsOk
  if node < 0 or node >= entryCountValue:
    return fsNotFound
  if entryType(archiveBase, node) == EntryTypeDir:
    outStat.kind = fkDir
    outStat.size = 0'u64
  else:
    outStat.kind = fkFile
    outStat.size = entryDataLen(archiveBase, node)
  outStat.mode = 0o555'u32
  fsOk

proc fsNodeData*(node: int, outPtr: var ptr uint8,
    outLen: var uint64): FsError =
  if not fsReadyValue:
    return fsInvalidArchive
  if isWritableNode(node) or node == -1:
    return fsBadArgument
  if node < 0 or node >= entryCountValue:
    return fsNotFound
  if entryType(archiveBase, node) == EntryTypeDir:
    return fsIsDir
  outPtr = cast[ptr uint8](cast[uint64](archiveBase) +
    entryDataOffset(archiveBase, node))
  outLen = entryDataLen(archiveBase, node)
  fsOk

proc fsNodeReadAt*(node: int, offset: uint64, dst: ptr uint8,
    maxLen: uint64, outN: var uint64): FsError =
  ## Read up to `maxLen` bytes from any VFS file node at `offset`, without
  ## requiring the whole file to be contiguous in kernel memory. Archive files
  ## copy directly from the embedded image; writable files stream sectors
  ## through `fs2ReadEntry`.
  outN = 0'u64
  if not fsReadyValue:
    return fsInvalidArchive
  if node == -1:
    return fsIsDir
  if isWritableNode(node):
    let idx = writableIndex(node)
    if idx < 0 or idx >= Fs2MaxEntries:
      return fsNotFound
    let kind = fs2EntryKind(idx)
    if kind == KindDir:
      return fsIsDir
    if kind != KindFile and kind != KindUnlinked and kind != KindHardlink:
      return fsNotFound
    let err = fs2ReadEntry(idx, offset, dst, maxLen, outN)
    if err != f2Ok:
      return fs2ToFsError(err)
    return fsOk
  if node < 0 or node >= entryCountValue:
    return fsNotFound
  if entryType(archiveBase, node) == EntryTypeDir:
    return fsIsDir
  let size = entryDataLen(archiveBase, node)
  if offset >= size or maxLen == 0'u64:
    return fsOk
  var n = maxLen
  if n > size - offset:
    n = size - offset
  if dst.isNil:
    return fsBadArgument
  let src = cast[uint64](archiveBase) + entryDataOffset(archiveBase, node) +
    offset
  let s = cast[ptr UncheckedArray[uint8]](src)
  let d = cast[ptr UncheckedArray[uint8]](dst)
  var i = 0'u64
  while i < n:
    d[int(i)] = s[int(i)]
    i = i + 1'u64
  outN = n
  fsOk

proc descForSlot(owner: TaskId, fd: int): ptr OpenDescription =
  if owner >= TaskId(MaxTasks) or fd < 0 or fd >= MaxFdsPerTask:
    return nil
  let slot = addr openSlots[int(owner)][fd]
  if not slot.inUse:
    return nil
  let di = slot.desc
  if di < 0 or di >= MaxOpenFilesSystem or not descriptions[di].inUse:
    return nil
  addr descriptions[di]

proc validSlot(owner: TaskId, fd: int): bool {.inline.} =
  not descForSlot(owner, fd).isNil

proc freeSlotFrom(owner: TaskId, startFd: int): int =
  var fd = startFd
  if fd < 0:
    fd = 0
  while fd < MaxFdsPerTask:
    if not openSlots[int(owner)][fd].inUse:
      return fd
    inc fd
  -1

proc freeSlotFor(owner: TaskId): int =
  freeSlotFrom(owner, 0)

proc freeDescriptionIndex(): int =
  for i in 0 ..< MaxOpenFilesSystem:
    if not descriptions[i].inUse:
      return i
  -1

proc retainDescription(index: int): bool =
  if index < 0 or index >= MaxOpenFilesSystem or
      not descriptions[index].inUse:
    return false
  if descriptions[index].refs == high(uint32):
    return false
  descriptions[index].refs = descriptions[index].refs + 1'u32
  true

proc clearDescription(index: int) =
  if index < 0 or index >= MaxOpenFilesSystem:
    return
  descriptions[index] = OpenDescription(inUse: false, kind: dkFile,
    node: 0, offset: 0'u64, access: 0'u8, refs: 0'u32, pipe: -1,
    pipeWrite: false, nonblock: false)

proc pipeWaitChannel(pipeIndex: int): pointer {.inline.} =
  cast[pointer](addr pipes[pipeIndex].waitChannel)

proc wakePipeWaiters(channel: pointer) =
  var guard = irqLock()
  let woke = taskWakeAll(channel)
  if woke > 0'u64:
    taskRequestTrapSchedule()
  irqUnlock(guard)

proc releasePipeEndpoint(pipeIndex: int, writeEnd: bool) =
  if pipeIndex < 0 or pipeIndex >= MaxPipes or
      not pipes[pipeIndex].inUse:
    return
  let p = addr pipes[pipeIndex]
  if writeEnd:
    p.writeClosed = true
  else:
    p.readClosed = true
  let channel = pipeWaitChannel(pipeIndex)
  if p.readClosed and p.writeClosed:
    p[] = Pipe()
  wakePipeWaiters(channel)

proc releaseDescription(index: int): FsError =
  if index < 0 or index >= MaxOpenFilesSystem or
      not descriptions[index].inUse:
    return fsBadHandle
  let d = addr descriptions[index]
  if d.refs > 1'u32:
    d.refs = d.refs - 1'u32
    return fsOk
  if d.kind == dkFile:
    let node = d.node
    clearDescription(index)
    if isWritableNode(node):
      let err = fs2ReleaseEntry(writableIndex(node))
      if err != f2Ok:
        return fs2ToFsError(err)
    return fsOk
  if d.kind == dkPipe:
    let pipeIndex = d.pipe
    let writeEnd = d.pipeWrite
    clearDescription(index)
    releasePipeEndpoint(pipeIndex, writeEnd)
    return fsOk
  clearDescription(index)
  fsOk

proc fsInitDefaultFdsForTask*(owner: TaskId): bool =
  ## Give a freshly spawned user task the default terminal descriptors:
  ## fd 0 readable, fd 1/2 writable. The slot table must be empty so a failed
  ## initialization cannot disturb another task's descriptors.
  if owner >= TaskId(MaxTasks):
    return false
  let ownerIndex = int(owner)
  for fd in 0 ..< MaxFdsPerTask:
    if openSlots[ownerIndex][fd].inUse:
      return false
  var descs: array[3, int]
  for i in 0 ..< 3:
    let di = freeDescriptionIndex()
    if di < 0:
      for j in 0 ..< i:
        openSlots[ownerIndex][j] = OpenSlot(inUse: false, desc: -1,
          flags: 0'u64)
        clearDescription(descs[j])
      return false
    descs[i] = di
    let access = if i == 0: tty.TtyAccessRead else: tty.TtyAccessWrite
    descriptions[di] = OpenDescription(inUse: true, kind: dkTerminal,
      node: -1, offset: 0'u64, access: access, refs: 1'u32, pipe: -1,
      pipeWrite: false, nonblock: false)
    openSlots[ownerIndex][i] = OpenSlot(inUse: true, desc: di, flags: 0'u64)
  true

proc fsFdInfoForTask*(owner: TaskId, fd: int, outKind: var FsFdKind,
    outAccess: var uint8): bool =
  outKind = fdkInvalid
  outAccess = 0'u8
  let d = descForSlot(owner, fd)
  if d.isNil:
    return false
  case d.kind
  of dkTerminal:
    outKind = fdkTerminal
  of dkFile:
    outKind = fdkFile
  of dkPipe:
    outKind = fdkPipe
  outAccess = d.access
  true

proc fsOpenForTask*(owner: TaskId, path: ptr uint8, pathLen: uint64,
    outFd: var int, flags: uint64 = 0'u64): FsError =
  outFd = -1
  if owner >= TaskId(MaxTasks):
    return fsBadHandle
  let access = flags and FsOpenAccessMask
  if access == 3'u64 or
      (flags and not (FsOpenAccessMask or FsOpenCreate or
        FsOpenTruncate or FsOpenCloexec or FsOpenNonblock)) != 0'u64:
    return fsBadArgument
  if (flags and FsOpenTruncate) != 0'u64 and access == 0'u64:
    return fsBadArgument
  var norm: array[MaxFsPathBuffer, uint8]
  var normLen = 0
  var node = -1
  var missing = false
  let create = (flags and FsOpenCreate) != 0'u64
  let rerr = resolvePathForTask(owner, path, pathLen, true, create,
    node, missing, norm, normLen)
  if rerr != fsOk:
    return rerr
  let exists = not missing
  let slot = freeSlotFor(owner)
  if slot < 0:
    return fsTooManyFiles
  let descSlot = freeDescriptionIndex()
  if descSlot < 0:
    return fsTooManyFiles
  let ownerUid = taskUid(owner)
  let ownerGid = taskGid(owner)
  if exists:
    if normLen == 0:
      if access != 0'u64 or (flags and FsOpenTruncate) != 0'u64:
        return fsIsDir
      if (flags and FsOpenCreate) != 0'u64:
        return fsExists
      let aerr = nodeAccessForIds(node, ownerUid, ownerGid, FsPermRead)
      if aerr != fsOk:
        return aerr
    else:
      if isWritableNode(node):
        let dataIdx = fs2DataIndex(writableIndex(node))
        if dataIdx >= 0:
          node = writableNode(dataIdx)
      let need =
        if access == 0'u64: FsPermRead
        elif access == 1'u64: FsPermWrite
        else: FsPermRead or FsPermWrite
      if nodeIsDir(node):
        if access != 0'u64 or (flags and FsOpenTruncate) != 0'u64:
          return fsIsDir
        if (flags and FsOpenCreate) != 0'u64:
          return fsExists
        let aerr = nodeAccessForIds(node, ownerUid, ownerGid, FsPermRead)
        if aerr != fsOk:
          return aerr
      else:
        if access != 0'u64 and not isWritableNode(node):
          return fsReadOnly
        let aerr = nodeAccessForIds(node, ownerUid, ownerGid, need)
        if aerr != fsOk:
          return aerr
        if (flags and FsOpenTruncate) != 0'u64:
          if not isWritableNode(node):
            return fsReadOnly
          let terr = fs2TruncateEntry(writableIndex(node))
          if terr != f2Ok:
            return fs2ToFsError(terr)
  else:
    if not create:
      return fsNotFound
    if normLen == 0:
      return fsExists
    if not fs2Mounted():
      return fsReadOnly
    let perr = checkParentWritableForTask(owner, addr norm[0], normLen)
    if perr != fsOk:
      return perr
    var widx = -1
    let cerr = fs2CreateEntryWithMeta(addr norm[0], normLen, KindFile,
      0o644'u32, ownerUid, ownerGid, widx)
    if cerr != f2Ok:
      return fs2ToFsError(cerr)
    node = writableNode(widx)
  if isWritableNode(node):
    fs2RetainEntry(writableIndex(node))
  descriptions[descSlot] = OpenDescription(inUse: true, kind: dkFile,
    node: node, offset: 0'u64, access: uint8(access), refs: 1'u32,
    pipe: -1, pipeWrite: false,
    nonblock: (flags and FsOpenNonblock) != 0'u64)
  let slotFlags = if (flags and FsOpenCloexec) != 0'u64: FdFlagCloexec
    else: 0'u64
  openSlots[int(owner)][slot] = OpenSlot(inUse: true, desc: descSlot,
    flags: slotFlags)
  outFd = slot
  fsOk

proc fsCloseForTask*(owner: TaskId, fd: int): FsError =
  if not validSlot(owner, fd):
    return fsBadHandle
  let slot = addr openSlots[int(owner)][fd]
  let di = slot.desc
  slot[] = OpenSlot(inUse: false, desc: -1, flags: 0'u64)
  result = releaseDescription(di)

proc fsDupForTask*(owner: TaskId, oldFd: int, outFd: var int): FsError =
  outFd = -1
  let oldDesc = descForSlot(owner, oldFd)
  if oldDesc.isNil:
    return fsBadHandle
  let newFd = freeSlotFor(owner)
  if newFd < 0:
    return fsTooManyFiles
  let di = openSlots[int(owner)][oldFd].desc
  if not retainDescription(di):
    return fsTooManyFiles
  openSlots[int(owner)][newFd] = OpenSlot(inUse: true, desc: di, flags: 0'u64)
  outFd = newFd
  fsOk

proc fsDupFromForTask*(owner: TaskId, oldFd, minFd: int,
    cloexec: bool, outFd: var int): FsError =
  outFd = -1
  let oldDesc = descForSlot(owner, oldFd)
  if oldDesc.isNil:
    return fsBadHandle
  if minFd < 0 or minFd >= MaxFdsPerTask:
    return fsBadArgument
  let newFd = freeSlotFrom(owner, minFd)
  if newFd < 0:
    return fsTooManyFiles
  let di = openSlots[int(owner)][oldFd].desc
  if not retainDescription(di):
    return fsTooManyFiles
  let slotFlags = if cloexec: FdFlagCloexec else: 0'u64
  openSlots[int(owner)][newFd] = OpenSlot(inUse: true, desc: di,
    flags: slotFlags)
  outFd = newFd
  fsOk

proc fsDup2ForTask*(owner: TaskId, oldFd, newFd: int): FsError =
  if owner >= TaskId(MaxTasks) or newFd < 0 or newFd >= MaxFdsPerTask:
    return fsBadHandle
  let oldDesc = descForSlot(owner, oldFd)
  if oldDesc.isNil:
    return fsBadHandle
  if oldFd == newFd:
    return fsOk
  let oldDi = openSlots[int(owner)][oldFd].desc
  if not retainDescription(oldDi):
    return fsTooManyFiles
  let slot = addr openSlots[int(owner)][newFd]
  if slot.inUse:
    let oldNewDi = slot.desc
    slot[] = OpenSlot(inUse: true, desc: oldDi, flags: 0'u64)
    let err = releaseDescription(oldNewDi)
    if err != fsOk:
      return err
  else:
    slot[] = OpenSlot(inUse: true, desc: oldDi, flags: 0'u64)
  fsOk

proc fsFdFlagsForTask*(owner: TaskId, fd: int,
    outFlags: var uint64): FsError =
  outFlags = 0'u64
  if not validSlot(owner, fd):
    return fsBadHandle
  outFlags = openSlots[int(owner)][fd].flags
  fsOk

proc fsSetFdFlagsForTask*(owner: TaskId, fd: int,
    flags: uint64): FsError =
  if (flags and not FdFlagCloexec) != 0'u64:
    return fsBadArgument
  if not validSlot(owner, fd):
    return fsBadHandle
  openSlots[int(owner)][fd].flags = flags and FdFlagCloexec
  fsOk

proc fsGetStatusFlagsForTask*(owner: TaskId, fd: int,
    outFlags: var uint64): FsError =
  outFlags = 0'u64
  let d = descForSlot(owner, fd)
  if d.isNil:
    return fsBadHandle
  outFlags = uint64(d.access)
  if d.nonblock:
    outFlags = outFlags or FsOpenNonblock
  fsOk

proc fsSetStatusFlagsForTask*(owner: TaskId, fd: int,
    flags: uint64): FsError =
  let d = descForSlot(owner, fd)
  if d.isNil:
    return fsBadHandle
  if (flags and not (FsOpenAccessMask or FsOpenNonblock)) != 0'u64:
    return fsBadArgument
  let accessArg = flags and FsOpenAccessMask
  if accessArg != 0'u64 and accessArg != uint64(d.access):
    return fsBadArgument
  d.nonblock = (flags and FsOpenNonblock) != 0'u64
  fsOk

proc fsFdNonblockingForTask*(owner: TaskId, fd: int): bool =
  let d = descForSlot(owner, fd)
  if d.isNil:
    return false
  d.nonblock

proc fsCloseOnExecForTask*(owner: TaskId): int =
  if owner >= TaskId(MaxTasks):
    return 0
  for fd in 0 ..< MaxFdsPerTask:
    let slot = addr openSlots[int(owner)][fd]
    if slot.inUse and (slot.flags and FdFlagCloexec) != 0'u64:
      let di = slot.desc
      slot[] = OpenSlot(inUse: false, desc: -1, flags: 0'u64)
      discard releaseDescription(di)
      inc result

proc fsPipeForTask*(owner: TaskId, outRead, outWrite: var int): FsError =
  outRead = -1
  outWrite = -1
  if owner >= TaskId(MaxTasks):
    return fsBadHandle
  var slotRead = -1
  var slotWrite = -1
  for fd in 0 ..< MaxFdsPerTask:
    if not openSlots[int(owner)][fd].inUse:
      if slotRead < 0:
        slotRead = fd
      elif slotWrite < 0:
        slotWrite = fd
        break
  if slotWrite < 0:
    return fsTooManyFiles
  var pipeIndex = -1
  for i in 0 ..< MaxPipes:
    if not pipes[i].inUse:
      pipeIndex = i
      break
  if pipeIndex < 0:
    return fsTooManyFiles
  var readDi = -1
  var writeDi = -1
  for i in 0 ..< MaxOpenFilesSystem:
    if not descriptions[i].inUse:
      if readDi < 0:
        readDi = i
      elif writeDi < 0:
        writeDi = i
        break
  if writeDi < 0:
    return fsTooManyFiles
  pipes[pipeIndex] = Pipe()
  pipes[pipeIndex].inUse = true
  descriptions[readDi] = OpenDescription(inUse: true, kind: dkPipe,
    node: -1, offset: 0'u64, access: 0'u8, refs: 1'u32,
    pipe: pipeIndex, pipeWrite: false, nonblock: false)
  descriptions[writeDi] = OpenDescription(inUse: true, kind: dkPipe,
    node: -1, offset: 0'u64, access: 1'u8, refs: 1'u32,
    pipe: pipeIndex, pipeWrite: true, nonblock: false)
  openSlots[int(owner)][slotRead] = OpenSlot(inUse: true, desc: readDi,
    flags: 0'u64)
  openSlots[int(owner)][slotWrite] = OpenSlot(inUse: true, desc: writeDi,
    flags: 0'u64)
  outRead = slotRead
  outWrite = slotWrite
  fsOk

proc fsPipePeekForTask*(owner: TaskId, fd: int, dst: ptr uint8,
    maxLen: uint64, outN: var uint64): FsError =
  outN = 0'u64
  let d = descForSlot(owner, fd)
  if d.isNil:
    return fsBadHandle
  if d.kind != dkPipe or d.pipeWrite:
    return fsBadHandle
  if d.pipe < 0 or d.pipe >= MaxPipes or not pipes[d.pipe].inUse:
    return fsBadHandle
  if maxLen == 0'u64:
    return fsOk
  if dst.isNil:
    return fsBadArgument
  let p = addr pipes[d.pipe]
  if p.count == 0'u32:
    if p.writeClosed:
      return fsOk
    return fsWouldBlock
  var n = maxLen
  if n > uint64(p.count):
    n = uint64(p.count)
  let dest = cast[ptr UncheckedArray[uint8]](dst)
  var i = 0'u64
  while i < n:
    let idx = int((uint64(p.head) + i) mod uint64(PipeBufferSize))
    dest[int(i)] = p.buffer[idx]
    i = i + 1'u64
  outN = n
  fsOk

proc fsPipeConsumeForTask*(owner: TaskId, fd: int,
    amount: uint64): FsError =
  let d = descForSlot(owner, fd)
  if d.isNil:
    return fsBadHandle
  if d.kind != dkPipe or d.pipeWrite:
    return fsBadHandle
  if d.pipe < 0 or d.pipe >= MaxPipes or not pipes[d.pipe].inUse:
    return fsBadHandle
  let p = addr pipes[d.pipe]
  if amount > uint64(p.count):
    return fsBadArgument
  if amount == 0'u64:
    return fsOk
  p.head = uint32((uint64(p.head) + amount) mod uint64(PipeBufferSize))
  p.count = p.count - uint32(amount)
  wakePipeWaiters(pipeWaitChannel(d.pipe))
  fsOk

proc fsPipeWriteForTask*(owner: TaskId, fd: int, src: ptr uint8,
    length: uint64, outN: var uint64): FsError =
  outN = 0'u64
  let d = descForSlot(owner, fd)
  if d.isNil:
    return fsBadHandle
  if d.kind != dkPipe or not d.pipeWrite:
    return fsBadHandle
  if d.pipe < 0 or d.pipe >= MaxPipes or not pipes[d.pipe].inUse:
    return fsBadHandle
  if length == 0'u64:
    return fsOk
  if src.isNil:
    return fsBadArgument
  let p = addr pipes[d.pipe]
  if p.readClosed:
    return fsBrokenPipe
  let avail = uint64(PipeBufferSize) - uint64(p.count)
  if avail == 0'u64:
    return fsWouldBlock
  var n = length
  if n > avail:
    n = avail
  let s = cast[ptr UncheckedArray[uint8]](src)
  var i = 0'u64
  while i < n:
    let idx = int((uint64(p.tail) + i) mod uint64(PipeBufferSize))
    p.buffer[idx] = s[int(i)]
    i = i + 1'u64
  p.tail = uint32((uint64(p.tail) + n) mod uint64(PipeBufferSize))
  p.count = p.count + uint32(n)
  outN = n
  wakePipeWaiters(pipeWaitChannel(d.pipe))
  fsOk

proc fsPipeWaitChannelForTask*(owner: TaskId, fd: int): pointer =
  let d = descForSlot(owner, fd)
  if d.isNil or d.kind != dkPipe:
    return nil
  if d.pipe < 0 or d.pipe >= MaxPipes or not pipes[d.pipe].inUse:
    return nil
  pipeWaitChannel(d.pipe)

proc fsOpenPipeCount*(): int =
  for i in 0 ..< MaxPipes:
    if pipes[i].inUse:
      inc result

proc fsReadForTask*(owner: TaskId, fd: int, dst: ptr uint8,
    maxLen: uint64, outN: var uint64): FsError =
  outN = 0'u64
  let d = descForSlot(owner, fd)
  if d.isNil:
    return fsBadHandle
  if d.access == 1'u8:
    return fsBadHandle
  if d.kind != dkFile:
    return fsBadArgument
  var want = maxLen
  if want > MaxFsReadChunk:
    want = MaxFsReadChunk
  if isWritableNode(d.node):
    let err = fs2ReadEntry(writableIndex(d.node), d.offset, dst, want,
      outN)
    if err != f2Ok:
      return fs2ToFsError(err)
    d.offset = d.offset + outN
    return fsOk
  if d.node == -1 or
      (d.node >= 0 and d.node < entryCountValue and
       entryType(archiveBase, d.node) == EntryTypeDir):
    return fsIsDir
  if d.node < 0 or d.node >= entryCountValue:
    return fsBadHandle
  let size = entryDataLen(archiveBase, d.node)
  if d.offset >= size:
    return fsOk
  var n = want
  let available = size - d.offset
  if n > available:
    n = available
  if n == 0'u64:
    return fsOk
  if dst.isNil:
    return fsBadArgument
  let src = cast[uint64](archiveBase) +
    entryDataOffset(archiveBase, d.node) + d.offset
  let s = cast[ptr UncheckedArray[uint8]](src)
  let dest = cast[ptr UncheckedArray[uint8]](dst)
  var i = 0'u64
  while i < n:
    dest[int(i)] = s[int(i)]
    i = i + 1'u64
  d.offset = d.offset + n
  outN = n
  fsOk

proc fsWriteForTask*(owner: TaskId, fd: int, src: ptr uint8,
    length: uint64, outN: var uint64): FsError =
  outN = 0'u64
  let d = descForSlot(owner, fd)
  if d.isNil:
    return fsBadHandle
  if d.access != 1'u8 and d.access != 2'u8:
    return fsBadHandle
  if d.kind != dkFile:
    return fsBadArgument
  if not isWritableNode(d.node):
    if d.node == -1 or nodeIsDir(d.node):
      return fsIsDir
    return fsReadOnly
  let err = fs2WriteEntry(writableIndex(d.node), d.offset, src, length,
    outN)
  if err != f2Ok:
    return fs2ToFsError(err)
  d.offset = d.offset + outN
  fsOk

proc fsSeekForTask*(owner: TaskId, fd: int, offset: int64, whence: uint64,
    outOff: var uint64): FsError =
  outOff = 0'u64
  let d = descForSlot(owner, fd)
  if d.isNil:
    return fsBadHandle
  if d.kind != dkFile:
    return fsBadArgument
  if nodeIsDir(d.node) or d.node == -1:
    return fsIsDir
  var base = 0'u64
  case whence
  of 0'u64: base = 0'u64
  of 1'u64: base = d.offset
  of 2'u64: base = nodeSize(d.node)
  else: return fsBadArgument
  if base > MaxFsSeekOffset:
    return fsBadArgument
  if offset >= 0'i64:
    let add = uint64(offset)
    if add > MaxFsSeekOffset - base:
      return fsBadArgument
    d.offset = base + add
  else:
    let neg = uint64(-(offset + 1'i64)) + 1'u64
    if neg > base:
      return fsBadArgument
    d.offset = base - neg
  outOff = d.offset
  fsOk

proc fsMkdirForTask*(owner: TaskId, path: ptr uint8,
    pathLen: uint64): FsError =
  var norm: array[MaxFsPathBuffer, uint8]
  var normLen = 0
  var node = -1
  var missing = false
  let rerr = resolvePathForTask(owner, path, pathLen, false, true,
    node, missing, norm, normLen)
  if rerr != fsOk:
    return rerr
  if not missing:
    return fsExists
  if normLen == 0:
    return fsExists
  if not fs2Mounted():
    return fsReadOnly
  let perr = checkParentWritableForTask(owner, addr norm[0], normLen)
  if perr != fsOk:
    return perr
  var widx = -1
  let cerr = fs2CreateEntryWithMeta(addr norm[0], normLen, KindDir,
    0o755'u32, taskUid(owner), taskGid(owner), widx)
  if cerr != f2Ok:
    return fs2ToFsError(cerr)
  fsOk

proc fsSymlinkForTask*(owner: TaskId, target: ptr uint8,
    targetLen: uint64, linkPath: ptr uint8, linkPathLen: uint64): FsError =
  if target.isNil or targetLen == 0'u64:
    return fsBadArgument
  if targetLen > uint64(Fs2MaxSymlinkBytes):
    return fsNameTooLong
  let t = cast[ptr UncheckedArray[uint8]](target)
  for k in 0 ..< int(targetLen):
    if t[k] == 0'u8:
      return fsBadArgument
  var norm: array[MaxFsPathBuffer, uint8]
  var normLen = 0
  var node = -1
  var missing = false
  let rerr = resolvePathForTask(owner, linkPath, linkPathLen, false, true,
    node, missing, norm, normLen)
  if rerr != fsOk:
    return rerr
  if not missing:
    return fsExists
  if normLen == 0:
    return fsExists
  if not fs2Mounted():
    return fsReadOnly
  let perr = checkParentWritableForTask(owner, addr norm[0], normLen)
  if perr != fsOk:
    return perr
  var widx = -1
  let cerr = fs2CreateSymlink(addr norm[0], normLen, target, int(targetLen),
    widx, 0o777'u32, taskUid(owner), taskGid(owner))
  if cerr != f2Ok:
    return fs2ToFsError(cerr)
  fsOk

proc fsLinkForTask*(owner: TaskId, oldPath: ptr uint8, oldLen: uint64,
    newPath: ptr uint8, newLen: uint64): FsError =
  var oldNorm: array[MaxFsPathBuffer, uint8]
  var newNorm: array[MaxFsPathBuffer, uint8]
  var oldNormLen = 0
  var newNormLen = 0
  var oldNode = -1
  var newNode = -1
  var oldMissing = false
  var newMissing = false
  let oerr = resolvePathForTask(owner, oldPath, oldLen, true, false,
    oldNode, oldMissing, oldNorm, oldNormLen)
  if oerr != fsOk:
    return oerr
  if oldNormLen == 0 or nodeIsDir(oldNode):
    return fsPermission
  if not isWritableNode(oldNode):
    return fsReadOnly
  let oldIdx = writableIndex(oldNode)
  let oldKind = fs2EntryKind(oldIdx)
  if oldKind != KindFile and oldKind != KindHardlink:
    return fsPermission
  let nerr = resolvePathForTask(owner, newPath, newLen, false, true,
    newNode, newMissing, newNorm, newNormLen)
  if nerr != fsOk:
    return nerr
  if newNormLen == 0:
    return fsExists
  if not newMissing:
    return fsExists
  if not fs2Mounted():
    return fsReadOnly
  let perr = checkParentWritableForTask(owner, addr newNorm[0], newNormLen)
  if perr != fsOk:
    return perr
  var widx = -1
  let cerr = fs2CreateHardlink(oldIdx, addr newNorm[0], newNormLen, widx)
  if cerr != f2Ok:
    return fs2ToFsError(cerr)
  fsOk

proc fsReadlinkForTask*(owner: TaskId, path: ptr uint8, pathLen: uint64,
    dst: ptr uint8, maxLen: uint64, outLen: var uint64): FsError =
  outLen = 0'u64
  if maxLen == 0'u64 or dst.isNil:
    return fsBadArgument
  var norm: array[MaxFsPathBuffer, uint8]
  var normLen = 0
  var node = -1
  var missing = false
  let rerr = resolvePathForTask(owner, path, pathLen, false, false,
    node, missing, norm, normLen)
  if rerr != fsOk:
    return rerr
  if not nodeIsSymlink(node):
    return fsBadArgument
  let lerr = nodeReadSymlink(node, dst, maxLen, outLen)
  if lerr != fsOk:
    return lerr
  fsOk

proc fsLstatForTask*(owner: TaskId, path: ptr uint8, pathLen: uint64,
    outStat: var FsStat): FsError =
  var norm: array[MaxFsPathBuffer, uint8]
  var normLen = 0
  var node = -1
  var missing = false
  let rerr = resolvePathForTask(owner, path, pathLen, false, false,
    node, missing, norm, normLen)
  if rerr != fsOk:
    return rerr
  fsNodeStat(node, outStat)

proc resolveFollowedNode(owner: TaskId, path: ptr uint8, pathLen: uint64,
    outNode: var int): FsError =
  var norm: array[MaxFsPathBuffer, uint8]
  var normLen = 0
  var missing = false
  resolvePathForTask(owner, path, pathLen, true, false, outNode, missing,
    norm, normLen)

proc fsChmodForTask*(owner: TaskId, path: ptr uint8, pathLen: uint64,
    mode: uint64): FsError =
  var node = -1
  let rerr = resolveFollowedNode(owner, path, pathLen, node)
  if rerr != fsOk:
    return rerr
  if node == -1:
    return fsBadArgument
  if (mode and not uint64(Fs2PermMask)) != 0'u64:
    return fsBadArgument
  if not isWritableNode(node):
    return fsReadOnly
  let idx = writableIndex(node)
  let callerUid = taskUid(owner)
  if callerUid != 0'u32 and callerUid != fs2EntryUid(idx):
    return fsPermission
  let err = fs2SetMode(idx, uint32(mode))
  if err != f2Ok:
    return fs2ToFsError(err)
  fsOk

proc fsChownForTask*(owner: TaskId, path: ptr uint8, pathLen: uint64,
    uid, gid: uint64): FsError =
  var node = -1
  let rerr = resolveFollowedNode(owner, path, pathLen, node)
  if rerr != fsOk:
    return rerr
  if node == -1:
    return fsBadArgument
  if taskUid(owner) != 0'u32:
    return fsPermission
  if not isWritableNode(node):
    return fsReadOnly
  if (uid != FsChownKeep and uid > uint64(high(uint32))) or
      (gid != FsChownKeep and gid > uint64(high(uint32))):
    return fsBadArgument
  let idx = writableIndex(node)
  let newUid = if uid == FsChownKeep: fs2EntryUid(idx) else: uint32(uid)
  let newGid = if gid == FsChownKeep: fs2EntryGid(idx) else: uint32(gid)
  let err = fs2SetOwner(idx, newUid, newGid)
  if err != f2Ok:
    return fs2ToFsError(err)
  fsOk

proc fsUtimeForTask*(owner: TaskId, path: ptr uint8, pathLen: uint64,
    haveTimes: bool, atime, mtime: uint64): FsError =
  var node = -1
  let rerr = resolveFollowedNode(owner, path, pathLen, node)
  if rerr != fsOk:
    return rerr
  if node == -1:
    return fsBadArgument
  if not isWritableNode(node):
    return fsReadOnly
  let idx = writableIndex(node)
  let callerUid = taskUid(owner)
  if callerUid != 0'u32 and callerUid != fs2EntryUid(idx):
    return fsPermission
  let newAtime = if haveTimes: atime else: timer.uptimeNs()
  let newMtime = if haveTimes: mtime else: timer.uptimeNs()
  let err = fs2SetTimes(idx, newAtime, newMtime)
  if err != f2Ok:
    return fs2ToFsError(err)
  fsOk

proc cwdPathMatchesPrefix(ownerIdx: int, norm: ptr uint8,
    normLen: int, outDescendant: var bool): bool =
  outDescendant = false
  let clen = cwdLens[ownerIdx]
  if clen <= 0:
    return false
  if clen == normLen:
    for k in 0 ..< normLen:
      if cwdPaths[ownerIdx][k] != byteAt(norm, uint64(k)):
        return false
    return true
  if clen > normLen and cwdPaths[ownerIdx][normLen] == uint8(ord('/')):
    for k in 0 ..< normLen:
      if cwdPaths[ownerIdx][k] != byteAt(norm, uint64(k)):
        return false
    outDescendant = true
    return true
  false

proc checkCwdRename(oldNorm: ptr uint8, oldLen: int,
    newNorm: ptr uint8, newLen: int): FsError =
  for idx in 0 ..< int(MaxTasks):
    var descendant = false
    if not cwdPathMatchesPrefix(idx, oldNorm, oldLen, descendant):
      continue
    let suffixLen = cwdLens[idx] - oldLen
    if newLen + suffixLen > MaxFsPathChars:
      return fsNameTooLong
  fsOk

proc applyCwdRename(oldNorm: ptr uint8, oldLen: int,
    newNorm: ptr uint8, newLen: int) =
  for idx in 0 ..< int(MaxTasks):
    var descendant = false
    if not cwdPathMatchesPrefix(idx, oldNorm, oldLen, descendant):
      continue
    let oldCwdLen = cwdLens[idx]
    var suffix: array[MaxFsPathBuffer, uint8]
    for k in oldLen ..< oldCwdLen:
      suffix[k - oldLen] = cwdPaths[idx][k]
    let newCwdLen = newLen + (oldCwdLen - oldLen)
    for k in 0 ..< newLen:
      cwdPaths[idx][k] = byteAt(newNorm, uint64(k))
    for k in 0 ..< (oldCwdLen - oldLen):
      cwdPaths[idx][newLen + k] = suffix[k]
    for k in newCwdLen ..< MaxFsPathBuffer:
      cwdPaths[idx][k] = 0'u8
    cwdLens[idx] = newCwdLen

proc cwdInsideOrAt(norm: ptr uint8, normLen: int): bool =
  for idx in 0 ..< int(MaxTasks):
    var descendant = false
    if cwdPathMatchesPrefix(idx, norm, normLen, descendant):
      return true
  false

proc fsRenameForTask*(owner: TaskId, oldPath: ptr uint8, oldLen: uint64,
    newPath: ptr uint8, newLen: uint64): FsError =
  var oldNorm: array[MaxFsPathBuffer, uint8]
  var newNorm: array[MaxFsPathBuffer, uint8]
  var oldNormLen = 0
  var newNormLen = 0
  var oldNode = -1
  var newNode = -1
  var oldMissing = false
  var newMissing = false
  let rerr = resolvePathForTask(owner, oldPath, oldLen, false, false,
    oldNode, oldMissing, oldNorm, oldNormLen)
  if rerr != fsOk:
    return rerr
  let nres = resolvePathForTask(owner, newPath, newLen, false, true,
    newNode, newMissing, newNorm, newNormLen)
  if nres != fsOk:
    return nres
  if oldNormLen == 0 or newNormLen == 0:
    return fsBadArgument
  if not isWritableNode(oldNode):
    return fsReadOnly
  if oldNormLen == newNormLen:
    var same = true
    for k in 0 ..< oldNormLen:
      if oldNorm[k] != newNorm[k]:
        same = false
        break
    if same:
      return fsOk
  if not newMissing:
    if not isWritableNode(newNode):
      return fsReadOnly
    if writableIndex(newNode) == writableIndex(oldNode):
      return fsOk
    if nodeIsDir(newNode) and cwdInsideOrAt(addr newNorm[0], newNormLen):
      return fsBusy
  if nodeIsDir(oldNode):
    let cerr = checkCwdRename(addr oldNorm[0], oldNormLen,
      addr newNorm[0], newNormLen)
    if cerr != fsOk:
      return cerr
  let oldParentErr = checkParentWritableForTask(owner, addr oldNorm[0],
    oldNormLen)
  if oldParentErr != fsOk:
    return oldParentErr
  let newParentErr = checkParentWritableForTask(owner, addr newNorm[0],
    newNormLen)
  if newParentErr != fsOk:
    return newParentErr
  let ferr = fs2RenamePath(addr oldNorm[0], oldNormLen,
    addr newNorm[0], newNormLen)
  if ferr != f2Ok:
    return fs2ToFsError(ferr)
  if nodeIsDir(oldNode):
    applyCwdRename(addr oldNorm[0], oldNormLen, addr newNorm[0], newNormLen)
  fsOk

proc fsRmdirForTask*(owner: TaskId, path: ptr uint8,
    pathLen: uint64): FsError =
  var norm: array[MaxFsPathBuffer, uint8]
  var normLen = 0
  var node = -1
  var missing = false
  let rerr = resolvePathForTask(owner, path, pathLen, false, false,
    node, missing, norm, normLen)
  if rerr != fsOk:
    return rerr
  if normLen == 0:
    return fsBadArgument
  if not isWritableNode(node):
    if nodeIsDir(node):
      return fsReadOnly
    return fsNotDir
  if not nodeIsDir(node):
    return fsNotDir
  if cwdInsideOrAt(addr norm[0], normLen):
    return fsBusy
  let perr = checkParentWritableForTask(owner, addr norm[0], normLen)
  if perr != fsOk:
    return perr
  let derr = fs2RemoveDirEntry(writableIndex(node))
  if derr != f2Ok:
    return fs2ToFsError(derr)
  fsOk

proc fsUnlinkForTask*(owner: TaskId, path: ptr uint8,
    pathLen: uint64): FsError =
  var norm: array[MaxFsPathBuffer, uint8]
  var normLen = 0
  var node = -1
  var missing = false
  let rerr = resolvePathForTask(owner, path, pathLen, false, false,
    node, missing, norm, normLen)
  if rerr != fsOk:
    return rerr
  if normLen == 0:
    return fsIsDir
  if not isWritableNode(node):
    return fsReadOnly
  if nodeIsDir(node):
    return fsIsDir
  let perr = checkParentWritableForTask(owner, addr norm[0], normLen)
  if perr != fsOk:
    return perr
  let uerr = fs2UnlinkEntry(writableIndex(node))
  if uerr != f2Ok:
    return fs2ToFsError(uerr)
  fsOk

proc fsRollbackForTask*(owner: TaskId, fd: int, amount: uint64): FsError =
  ## Undo an offset advance when a staged user copy faults before completion.
  let d = descForSlot(owner, fd)
  if d.isNil:
    return fsBadHandle
  if d.kind != dkFile:
    return fsBadArgument
  if amount > d.offset:
    return fsBadArgument
  d.offset = d.offset - amount
  fsOk

type
  DirChild = object
    kind: uint64
    nameLen: int
    name: array[48, uint8]

proc childNameLess(a, b: DirChild): bool =
  let n = min(a.nameLen, b.nameLen)
  for i in 0 ..< n:
    if a.name[i] != b.name[i]:
      return a.name[i] < b.name[i]
  a.nameLen < b.nameLen

proc addMergedChild(children: var array[MaxMergedChildren, DirChild],
    count: var int, kind: uint64, name: array[48, uint8], nameLen: int) =
  for i in 0 ..< count:
    if children[i].nameLen == nameLen:
      var same = true
      for k in 0 ..< nameLen:
        if children[i].name[k] != name[k]:
          same = false
          break
      if same:
        children[i].kind = kind
        return
  if count < MaxMergedChildren:
    children[count] = DirChild(kind: kind, nameLen: nameLen)
    for k in 0 ..< nameLen:
      children[count].name[k] = name[k]
    inc count

proc collectChildren(dirNode: int,
    children: var array[MaxMergedChildren, DirChild], count: var int) =
  var dirPath: array[MaxFsPathBuffer, uint8]
  var dirLen = 0
  if dirNode != -1:
    dirLen = nodePathLen(dirNode)
    for k in 0 ..< dirLen:
      dirPath[k] = nodePathByte(dirNode, k)
  var nameBuf: array[48, uint8]

  for i in 0 ..< entryCountValue:
    let plen = int(entryPathLen(archiveBase, i))
    var nameStart = 0
    var ok = true
    if dirNode == -1:
      nameStart = 0
      for k in 0 ..< plen:
        if entryPathByte(archiveBase, i, k) == uint8(ord('/')):
          ok = false
          break
    else:
      if plen <= dirLen + 1:
        ok = false
      if ok:
        for k in 0 ..< dirLen:
          if entryPathByte(archiveBase, i, k) != dirPath[k]:
            ok = false
            break
      if ok and entryPathByte(archiveBase, i, dirLen) != uint8(ord('/')):
        ok = false
      if ok:
        nameStart = dirLen + 1
        for k in nameStart ..< plen:
          if entryPathByte(archiveBase, i, k) == uint8(ord('/')):
            ok = false
            break
    if ok:
      let nameLen = plen - nameStart
      for k in 0 ..< nameLen:
        nameBuf[k] = entryPathByte(archiveBase, i, nameStart + k)
      let kind = if entryType(archiveBase, i) == EntryTypeDir: 2'u64
        else: 1'u64
      addMergedChild(children, count, kind, nameBuf, nameLen)

  if fs2Mounted():
    for i in 0 ..< Fs2MaxEntries:
      if not fs2EntryIsLive(i):
        continue
      let plen = fs2EntryPathLen(i)
      var nameStart = 0
      var ok = true
      if dirNode == -1:
        nameStart = 0
        for k in 0 ..< plen:
          if fs2EntryPathByte(i, k) == uint8(ord('/')):
            ok = false
            break
      else:
        if plen <= dirLen + 1:
          ok = false
        if ok:
          for k in 0 ..< dirLen:
            if fs2EntryPathByte(i, k) != dirPath[k]:
              ok = false
              break
        if ok and fs2EntryPathByte(i, dirLen) != uint8(ord('/')):
          ok = false
        if ok:
          nameStart = dirLen + 1
          for k in nameStart ..< plen:
            if fs2EntryPathByte(i, k) == uint8(ord('/')):
              ok = false
              break
      if ok:
        let nameLen = plen - nameStart
        if nameLen > 0 and nameLen <= 48:
          for k in 0 ..< nameLen:
            nameBuf[k] = fs2EntryPathByte(i, nameStart + k)
          let kind =
            if fs2EntryIsDir(i): 2'u64
            elif fs2EntryIsSymlink(i): 3'u64
            else: 1'u64
          addMergedChild(children, count, kind, nameBuf, nameLen)

proc put64Wire(dst: var array[DirEntrySize, uint8], off: int,
    value: uint64) =
  for b in 0 ..< 8:
    dst[off + b] = uint8((value shr (b * 8)) and 0xFF'u64)

proc fillDirEntryData(dst: ptr uint8, child: DirChild) =
  var wire: array[DirEntrySize, uint8]
  for i in 0 ..< DirEntrySize:
    wire[i] = 0'u8
  put64Wire(wire, 0, child.kind)
  put64Wire(wire, 8, uint64(child.nameLen))
  for k in 0 ..< child.nameLen:
    wire[16 + k] = child.name[k]
  let d = cast[ptr UncheckedArray[uint8]](dst)
  for i in 0 ..< DirEntrySize:
    d[i] = wire[i]

proc fsGetDentsForTask*(owner: TaskId, fd: int, dst: ptr uint8,
    maxEntries: uint64, outCount: var uint64): FsError =
  outCount = 0'u64
  let d = descForSlot(owner, fd)
  if d.isNil:
    return fsBadHandle
  if d.kind != dkFile:
    return fsBadArgument
  if d.node == -1:
    discard
  elif isWritableNode(d.node):
    if not fs2EntryIsDir(writableIndex(d.node)):
      return fsNotDir
  elif d.node < 0 or d.node >= entryCountValue or
      entryType(archiveBase, d.node) != EntryTypeDir:
    return fsNotDir
  var limit = maxEntries
  if limit > uint64(MaxDirBatch):
    limit = uint64(MaxDirBatch)
  if limit == 0'u64:
    return fsOk
  if dst.isNil:
    return fsBadArgument
  var children: array[MaxMergedChildren, DirChild]
  var count = 0
  collectChildren(d.node, children, count)
  # Deterministic lexical order across both layers.
  for i in 1 ..< count:
    var j = i
    while j > 0 and childNameLess(children[j], children[j - 1]):
      let tmp = children[j - 1]
      children[j - 1] = children[j]
      children[j] = tmp
      dec j
  var childPos = 0'u64
  var written = 0'u64
  for i in 0 ..< count:
    if childPos >= d.offset and written < limit:
      let entryDst = cast[ptr uint8](cast[uint64](dst) +
        written * uint64(DirEntrySize))
      fillDirEntryData(entryDst, children[i])
      written = written + 1'u64
    childPos = childPos + 1'u64
    if written == limit:
      break
  d.offset = d.offset + written
  outCount = written
  fsOk

proc fsCloseAllForTask*(owner: TaskId) =
  if owner >= TaskId(MaxTasks):
    return
  for fd in 0 ..< MaxFdsPerTask:
    let slot = addr openSlots[int(owner)][fd]
    if slot.inUse:
      let di = slot.desc
      slot[] = OpenSlot(inUse: false, desc: -1, flags: 0'u64)
      discard releaseDescription(di)
    else:
      slot[] = OpenSlot(inUse: false, desc: -1, flags: 0'u64)

proc fsForkForTask*(child, parent: TaskId): bool =
  ## Duplicate the parent's open descriptors into a fresh child slot table.
  ## Each copied slot increments the shared description reference count, so
  ## offsets and unlinked-file lifetimes stay shared. On failure all child
  ## slots are rolled back.
  if child >= TaskId(MaxTasks) or parent >= TaskId(MaxTasks) or
      child == parent:
    return false
  for fd in 0 ..< MaxFdsPerTask:
    if openSlots[int(child)][fd].inUse:
      return false
  for fd in 0 ..< MaxFdsPerTask:
    let pslot = addr openSlots[int(parent)][fd]
    if not pslot.inUse:
      continue
    let di = pslot.desc
    if not retainDescription(di):
      for k in 0 ..< MaxFdsPerTask:
        let cslot = addr openSlots[int(child)][k]
        if cslot.inUse:
          let cdi = cslot.desc
          cslot[] = OpenSlot(inUse: false, desc: -1, flags: 0'u64)
          discard releaseDescription(cdi)
      return false
    openSlots[int(child)][fd] = OpenSlot(inUse: true, desc: di,
      flags: pslot.flags)
  true

type
  FsTerminalSignalResult* = object
    queued*: uint64
    ignored*: uint64

proc fsSendSignalToForegroundGroup*(sig: uint64,
    caller: TaskId): FsTerminalSignalResult =
  ## Deliver a terminal-generated signal to the terminal's foreground process
  ## group. If the terminal has no foreground group yet, fall back to the
  ## caller's own process group.
  result = FsTerminalSignalResult()
  var fg = ttyForegroundPgrp()
  if fg == 0'u32:
    var callerPgid: TaskId = 0'u32
    if taskGetPgid(caller, callerPgid):
      fg = callerPgid
  if fg == 0'u32:
    return
  let res = taskSendSignalToGroup(fg, sig)
  result.queued = res.queued
  result.ignored = res.ignored

proc fsOpenHandleCount*(): int =
  var count = 0
  for owner in 0 ..< int(MaxTasks):
    for fd in 0 ..< MaxFdsPerTask:
      if openSlots[owner][fd].inUse:
        inc count
  count

proc fsOpenDescriptionCount*(): int =
  var count = 0
  for i in 0 ..< MaxOpenFilesSystem:
    if descriptions[i].inUse:
      inc count
  count
