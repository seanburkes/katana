## Bounded static ELF64 loader for Katana user processes.
##
## Parses a little-endian x86-64 ET_EXEC image from a reader callback (kernel
## pointer or user virtual address via fault-safe copies), validates every
## header and PT_LOAD segment before allocating, maps fresh owned frames into a
## new AddressSpace with W^X permissions, and builds a System V-style initial
## stack containing argc/argv, a terminating NULL, envp, and a terminating NULL.

import ./address
import ./memory
import ./paging
import ./uaccess

const
  MaxElfImageBytes* = 64'u64 * 1024'u64
  MaxElfProgramHeaders = 32
  MaxElfArgc* = 8
  MaxElfArgLen* = 64
  MaxElfEnvp* = 8
  MaxElfEnvLen* = 89

  UserElfStackPages* = 4'u64
  UserElfStackTop* = UserAddressSpaceBase + 0x100000'u64
  UserElfStackBottom* = UserElfStackTop - UserElfStackPages * PageSize

  PtNull = 0'u32
  PtLoad = 1'u32
  PtDynamic = 2'u32
  PtInterp = 3'u32
  PtTls = 7'u32

  PfX = 1'u32
  PfW = 2'u32

  MaxU64 = 0xFFFFFFFFFFFFFFFF'u64

type
  ElfError* = enum
    elfOk,
    elfInvalidArgument,
    elfTooLarge,
    elfTooShort,
    elfBadMagic,
    elfBadClass,
    elfBadData,
    elfBadVersion,
    elfBadType,
    elfBadMachine,
    elfBadHeader,
    elfBadProgramHeader,
    elfNoLoadableSegment,
    elfUnsupportedSegment,
    elfBadSegment,
    elfBadSegmentAddress,
    elfBadSegmentAlignment,
    elfWritableExecutable,
    elfOverlappingSegments,
    elfBadEntry,
    elfOutOfMemory,
    elfImageFault,
    elfReadError,
    elfTooManyArguments,
    elfArgumentTooLong,
    elfTooManyEnv,
    elfEnvTooLong,
    elfStackBuildFailed

  ElfArg* = object
    length*: uint64
    bytes*: array[MaxElfArgLen, uint8]

  ElfLoadResult* = object
    error*: ElfError
    aspace*: AddressSpace
    entry*: uint64
    initialRsp*: uint64

  ImageReader* = proc(ctx: pointer, offset: uint64, dst: ptr uint8,
    length: uint64): bool {.nimcall.}

  KernelImageCtx = object
    image: ptr uint8
    length: uint64

  UserImageCtx = object
    imageVa: uint64
    length: uint64

  ElfSegment = object
    flags: uint32
    offset: uint64
    vaddr: uint64
    filesz: uint64
    memsz: uint64
    pageStart: uint64
    pageEnd: uint64

proc rd16(buf: ptr uint8, off: int): uint16 {.inline.} =
  let p = cast[ptr UncheckedArray[uint8]](buf)
  uint16(p[off]) or (uint16(p[off + 1]) shl 8)

proc rd32(buf: ptr uint8, off: int): uint32 {.inline.} =
  let p = cast[ptr UncheckedArray[uint8]](buf)
  uint32(p[off]) or (uint32(p[off + 1]) shl 8) or
    (uint32(p[off + 2]) shl 16) or (uint32(p[off + 3]) shl 24)

proc rd64(buf: ptr uint8, off: int): uint64 {.inline.} =
  uint64(rd32(buf, off)) or (uint64(rd32(buf, off + 4)) shl 32)

proc kernelReader(ctx: pointer, offset: uint64, dst: ptr uint8,
    length: uint64): bool {.nimcall.} =
  let c = cast[ptr KernelImageCtx](ctx)
  if c.image.isNil or c.length < offset or length > c.length - offset:
    return false
  if length == 0'u64:
    return true
  if dst.isNil:
    return false
  let src = cast[ptr UncheckedArray[uint8]](c.image)
  let d = cast[ptr UncheckedArray[uint8]](dst)
  var i = 0'u64
  while i < length:
    d[int(i)] = src[int(offset + i)]
    i = i + 1'u64
  true

proc userReader(ctx: pointer, offset: uint64, dst: ptr uint8,
    length: uint64): bool {.nimcall.} =
  let c = cast[ptr UserImageCtx](ctx)
  if c.length < offset or length > c.length - offset:
    return false
  if length == 0'u64:
    return true
  if offset > MaxU64 - c.imageVa:
    return false
  copyFromUser(dst, c.imageVa + offset, length) == uaOk

proc zeroBytes(dst: uint64, length: uint64) =
  let p = cast[ptr UncheckedArray[uint8]](dst)
  var i = 0'u64
  while i < length:
    p[int(i)] = 0'u8
    i = i + 1'u64

proc freeAsFrames(aspace: var AddressSpace) =
  discard destroyAddressSpace(aspace)

proc writeAspaceBytes(aspace: var AddressSpace, va: uint64, src: ptr uint8,
    length: uint64): bool =
  if length == 0'u64:
    return true
  if src.isNil:
    return false
  let s = cast[ptr UncheckedArray[uint8]](src)
  var done = 0'u64
  while done < length:
    let curVa = va + done
    let pageVa = alignDownPage(curVa)
    let off = curVa and PageMask
    var chunk = PageSize - off
    if chunk > length - done:
      chunk = length - done
    var pa, flags: uint64
    if not lookupAddressSpacePage(aspace, pageVa, pa, flags):
      return false
    if (flags and FlagUser) == 0'u64 or
        (flags and FlagWritable) == 0'u64:
      return false
    var virt = 0'u64
    if not physToVirt(pa, PageSize, virt):
      return false
    let d = cast[ptr UncheckedArray[uint8]](virt + off)
    var i = 0'u64
    while i < chunk:
      d[int(i)] = s[int(done + i)]
      i = i + 1'u64
    done = done + chunk
  true

proc mapOwned(aspace: var AddressSpace, va: uint64, perms: PagePerms,
    outFrame: var uint64): bool =
  outFrame = allocFrame()
  if outFrame == 0'u64:
    return false
  if mapAddressSpacePage(aspace, va, outFrame, perms) != pgOk:
    discard freeFrame(outFrame)
    outFrame = 0'u64
    return false
  true

proc loadElfWithReader(reader: ImageReader, ctx: pointer, imageLen: uint64,
    args: ptr UncheckedArray[ElfArg], argc: int,
    envs: ptr UncheckedArray[ElfArg] = nil, envc: int = 0): ElfLoadResult =
  result = ElfLoadResult(error: elfInvalidArgument)
  if reader.isNil:
    return
  if imageLen == 0'u64 or imageLen < 64'u64:
    result.error = elfTooShort
    return
  if imageLen > MaxElfImageBytes:
    result.error = elfTooLarge
    return
  if argc < 0 or argc > MaxElfArgc:
    result.error = elfTooManyArguments
    return
  if argc > 0 and args.isNil:
    result.error = elfInvalidArgument
    return
  for i in 0 ..< argc:
    if args[i].length > MaxElfArgLen:
      result.error = elfArgumentTooLong
      return
  if envc < 0 or envc > MaxElfEnvp:
    result.error = elfTooManyEnv
    return
  if envc > 0 and envs.isNil:
    result.error = elfInvalidArgument
    return
  for i in 0 ..< envc:
    if envs[i].length > MaxElfEnvLen:
      result.error = elfEnvTooLong
      return

  var hdr: array[64, uint8]
  if not reader(ctx, 0'u64, addr hdr[0], 64'u64):
    result.error = elfImageFault
    return
  if hdr[0] != 0x7F'u8 or hdr[1] != uint8(ord('E')) or
      hdr[2] != uint8(ord('L')) or hdr[3] != uint8(ord('F')):
    result.error = elfBadMagic
    return
  if hdr[4] != 2'u8:
    result.error = elfBadClass
    return
  if hdr[5] != 1'u8:
    result.error = elfBadData
    return
  if hdr[6] != 1'u8:
    result.error = elfBadVersion
    return
  if rd16(addr hdr[0], 16) != 2'u16:
    result.error = elfBadType
    return
  if rd16(addr hdr[0], 18) != 62'u16:
    result.error = elfBadMachine
    return
  if rd32(addr hdr[0], 20) != 1'u32:
    result.error = elfBadVersion
    return
  if rd16(addr hdr[0], 52) != 64'u16 or
      rd16(addr hdr[0], 54) != 56'u16:
    result.error = elfBadHeader
    return

  let entry = rd64(addr hdr[0], 24)
  let phoff = rd64(addr hdr[0], 32)
  let phnum = int(rd16(addr hdr[0], 56))
  if phnum <= 0 or phnum > MaxElfProgramHeaders:
    result.error = elfBadProgramHeader
    return
  let phTableLen = uint64(phnum) * 56'u64
  if phoff > imageLen or phTableLen > imageLen - phoff:
    result.error = elfBadProgramHeader
    return
  if entry < UserAddressSpaceBase or entry >= UserAddressSpaceLimit:
    result.error = elfBadEntry
    return

  var segments: array[MaxElfProgramHeaders, ElfSegment]
  var segCount = 0
  var phdr: array[56, uint8]
  for i in 0 ..< phnum:
    let phOff = phoff + uint64(i) * 56'u64
    if not reader(ctx, phOff, addr phdr[0], 56'u64):
      result.error = elfImageFault
      return
    let pType = rd32(addr phdr[0], 0)
    if pType == PtNull:
      continue
    if pType == PtInterp or pType == PtDynamic or pType == PtTls:
      result.error = elfUnsupportedSegment
      return
    if pType != PtLoad:
      continue
    let pFlags = rd32(addr phdr[0], 4)
    let pOffset = rd64(addr phdr[0], 8)
    let pVaddr = rd64(addr phdr[0], 16)
    let pFilesz = rd64(addr phdr[0], 32)
    let pMemsz = rd64(addr phdr[0], 40)

    if pFilesz > pMemsz or pMemsz == 0'u64:
      result.error = elfBadSegment
      return
    if pOffset > imageLen or pFilesz > imageLen - pOffset:
      result.error = elfTooShort
      return
    if pVaddr < UserAddressSpaceBase or pVaddr >= UserAddressSpaceLimit or
        pMemsz > UserAddressSpaceLimit - pVaddr:
      result.error = elfBadSegmentAddress
      return
    if (pVaddr and PageMask) != (pOffset and PageMask):
      result.error = elfBadSegmentAlignment
      return
    if (pFlags and PfW) != 0'u32 and (pFlags and PfX) != 0'u32:
      result.error = elfWritableExecutable
      return
    let pageStart = alignDownPage(pVaddr)
    let pageEnd = alignUpPage(pVaddr + pMemsz)
    if pageStart < UserElfStackTop and pageEnd > UserElfStackBottom:
      result.error = elfBadSegmentAddress
      return
    for j in 0 ..< segCount:
      if pageStart < segments[j].pageEnd and
          segments[j].pageStart < pageEnd:
        result.error = elfOverlappingSegments
        return
    segments[segCount] = ElfSegment(
      flags: pFlags, offset: pOffset, vaddr: pVaddr, filesz: pFilesz,
      memsz: pMemsz, pageStart: pageStart, pageEnd: pageEnd)
    inc segCount

  if segCount == 0:
    result.error = elfNoLoadableSegment
    return
  var entryOk = false
  for i in 0 ..< segCount:
    let s = segments[i]
    if (s.flags and PfX) != 0'u32 and entry >= s.vaddr and
        entry < s.vaddr + s.filesz:
      entryOk = true
      break
  if not entryOk:
    result.error = elfBadEntry
    return

  var aspace: AddressSpace
  if createAddressSpace(aspace) != pgOk:
    result.error = elfOutOfMemory
    return

  for i in 0 ..< segCount:
    let s = segments[i]
    let writable = (s.flags and PfW) != 0'u32
    let executable = (s.flags and PfX) != 0'u32
    let perms = PagePerms(writable: writable, executable: executable,
      user: true, cache: cpWriteBack)
    let fileEnd = s.vaddr + s.filesz
    var page = s.pageStart
    while page < s.pageEnd:
      var frame = 0'u64
      if not mapOwned(aspace, page, perms, frame):
        freeAsFrames(aspace)
        result.error = elfOutOfMemory
        return
      var virt = 0'u64
      if not physToVirt(frame, PageSize, virt):
        freeAsFrames(aspace)
        result.error = elfOutOfMemory
        return
      zeroBytes(virt, PageSize)
      let pageEndVa = page + PageSize
      var copyStart = page
      if copyStart < s.vaddr:
        copyStart = s.vaddr
      var copyEnd = pageEndVa
      if copyEnd > fileEnd:
        copyEnd = fileEnd
      if copyEnd > copyStart:
        let dstOff = copyStart - page
        let srcOff = s.offset + (copyStart - s.vaddr)
        if not reader(ctx, srcOff, cast[ptr uint8](virt + dstOff),
            copyEnd - copyStart):
          freeAsFrames(aspace)
          result.error = elfImageFault
          return
      page = page + PageSize

  let stackPerms = PagePerms(writable: true, executable: false, user: true,
    cache: cpWriteBack)
  var stackPage = UserElfStackBottom
  while stackPage < UserElfStackTop:
    var frame = 0'u64
    if not mapOwned(aspace, stackPage, stackPerms, frame):
      freeAsFrames(aspace)
      result.error = elfOutOfMemory
      return
    var virt = 0'u64
    if not physToVirt(frame, PageSize, virt):
      freeAsFrames(aspace)
      result.error = elfOutOfMemory
      return
    zeroBytes(virt, PageSize)
    stackPage = stackPage + PageSize

  var stringVas: array[MaxElfArgc, uint64]
  var envVas: array[MaxElfEnvp, uint64]
  var cursor = UserElfStackTop
  for i in 0 ..< argc:
    let argLen = args[i].length
    let need = argLen + 1'u64
    if cursor < UserElfStackBottom or cursor - UserElfStackBottom < need:
      freeAsFrames(aspace)
      result.error = elfStackBuildFailed
      return
    cursor = cursor - need
    stringVas[i] = cursor
    if argLen > 0'u64:
      if not writeAspaceBytes(aspace, cursor,
          cast[ptr uint8](addr args[i].bytes[0]), argLen):
        freeAsFrames(aspace)
        result.error = elfStackBuildFailed
        return
    var zero = 0'u8
    if not writeAspaceBytes(aspace, cursor + argLen, addr zero, 1'u64):
      freeAsFrames(aspace)
      result.error = elfStackBuildFailed
      return
  for i in 0 ..< envc:
    let envLen = envs[i].length
    let need = envLen + 1'u64
    if cursor < UserElfStackBottom or cursor - UserElfStackBottom < need:
      freeAsFrames(aspace)
      result.error = elfStackBuildFailed
      return
    cursor = cursor - need
    envVas[i] = cursor
    if envLen > 0'u64:
      if not writeAspaceBytes(aspace, cursor,
          cast[ptr uint8](addr envs[i].bytes[0]), envLen):
        freeAsFrames(aspace)
        result.error = elfStackBuildFailed
        return
    var zero = 0'u8
    if not writeAspaceBytes(aspace, cursor + envLen, addr zero, 1'u64):
      freeAsFrames(aspace)
      result.error = elfStackBuildFailed
      return

  let headerWords = 1'u64 + uint64(argc) + 1'u64 + uint64(envc) + 1'u64
  let headerSize = headerWords * 8'u64
  if cursor < UserElfStackBottom or cursor - UserElfStackBottom < headerSize:
    freeAsFrames(aspace)
    result.error = elfStackBuildFailed
    return
  var initialRsp = (cursor - headerSize) and not 0xF'u64
  if initialRsp < UserElfStackBottom:
    freeAsFrames(aspace)
    result.error = elfStackBuildFailed
    return

  var headerBytes: array[8 + MaxElfArgc * 8 + 8 + MaxElfEnvp * 8 + 8, uint8]
  for i in 0 ..< headerBytes.len:
    headerBytes[i] = 0'u8
  let base = initialRsp
  template put64(off: int, value: uint64) =
    for b in 0 ..< 8:
      headerBytes[off + b] = uint8((value shr (b * 8)) and 0xFF'u64)
  put64(0, uint64(argc))
  for i in 0 ..< argc:
    put64(8 + i * 8, stringVas[i])
  let argvNullOff = 8 + argc * 8
  put64(argvNullOff, 0'u64)
  let envpStartOff = argvNullOff + 8
  for i in 0 ..< envc:
    put64(envpStartOff + i * 8, envVas[i])
  put64(envpStartOff + envc * 8, 0'u64)
  if not writeAspaceBytes(aspace, base, addr headerBytes[0], headerSize):
    freeAsFrames(aspace)
    result.error = elfStackBuildFailed
    return

  result.error = elfOk
  result.aspace = aspace
  result.entry = entry
  result.initialRsp = initialRsp

proc loadElf64Kernel*(image: ptr uint8, imageLen: uint64,
    args: ptr UncheckedArray[ElfArg], argc: int,
    envs: ptr UncheckedArray[ElfArg] = nil, envc: int = 0): ElfLoadResult =
  if image.isNil:
    return ElfLoadResult(error: elfInvalidArgument)
  var ctx = KernelImageCtx(image: image, length: imageLen)
  loadElfWithReader(kernelReader, addr ctx, imageLen, args, argc, envs, envc)

proc loadElf64User*(imageVa, imageLen: uint64,
    args: ptr UncheckedArray[ElfArg], argc: int,
    envs: ptr UncheckedArray[ElfArg] = nil, envc: int = 0): ElfLoadResult =
  var ctx = UserImageCtx(imageVa: imageVa, length: imageLen)
  loadElfWithReader(userReader, addr ctx, imageLen, args, argc, envs, envc)

proc loadElf64Reader*(reader: ImageReader, ctx: pointer, imageLen: uint64,
    args: ptr UncheckedArray[ElfArg], argc: int,
    envs: ptr UncheckedArray[ElfArg] = nil, envc: int = 0): ElfLoadResult =
  ## Load an ELF whose bytes are supplied by a bounded reader callback. The
  ## caller interprets reader failures through its own context.
  loadElfWithReader(reader, ctx, imageLen, args, argc, envs, envc)
