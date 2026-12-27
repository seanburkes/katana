## Limine protocol requests and base revision tag.
##
## Base revision 6 is requested. All request objects are statically initialised
## in the loaded image (not at NimMainModule time) and kept in their own
## writable loadable segment so the bootloader can update them in place.

const
  LimineCommonMagic0 = 0xc7b1dd30df4c8b88'u64
  LimineCommonMagic1 = 0x0a82e883a194f07b'u64

  HhdmRequestId2 = 0x48dcf1cb8ad2b852'u64
  HhdmRequestId3 = 0x63984e959a98244b'u64

  MemmapRequestId2 = 0x67cf3d9d378a806f'u64
  MemmapRequestId3 = 0xe304acdfc50c3c62'u64

  ExecutableAddressRequestId2 = 0x71ba76863cc55f63'u64
  ExecutableAddressRequestId3 = 0xb2644a48c516a487'u64

  RsdpRequestId2 = 0xc5e77b6b397e7b43'u64
  RsdpRequestId3 = 0x27637845accdcf3c'u64

  FramebufferRequestId2 = 0x9d5827dcd881dd75'u64
  FramebufferRequestId3 = 0xa3148604f6fab11b'u64

  LimineRequestDecl =
    "__attribute__((used, aligned(8), section(\".limine_requests\"))) volatile $# $#"

type
  StartMarker = array[4, uint64]
  BaseRevision = array[3, uint64]
  EndMarker = array[2, uint64]
  RequestBlock = array[6, uint64]

  LimineHhdmResponse* {.bycopy.} = object
    revision*: uint64
    offset*: uint64

  LimineMemmapEntry* {.bycopy.} = object
    base*: uint64
    length*: uint64
    typ*: uint64

  LimineMemmapResponse* {.bycopy.} = object
    revision*: uint64
    entryCount*: uint64
    entries*: ptr UncheckedArray[ptr LimineMemmapEntry]

  LimineExecutableAddressResponse* {.bycopy.} = object
    revision*: uint64
    physicalBase*: uint64
    virtualBase*: uint64

  LimineRsdpResponse* {.bycopy.} = object
    revision*: uint64
    address*: uint64

  LimineFramebuffer* {.bycopy.} = object
    address*: uint64
    width*: uint64
    height*: uint64
    pitch*: uint64
    bpp*: uint16
    memoryModel*: uint8
    redMaskSize*: uint8
    redMaskShift*: uint8
    greenMaskSize*: uint8
    greenMaskShift*: uint8
    blueMaskSize*: uint8
    blueMaskShift*: uint8
    unused*: array[7, uint8]
    edidSize*: uint64
    edid*: uint64
    modeCount*: uint64
    modes*: uint64
    uprightRotation*: uint64

  LimineFramebufferResponse* {.bycopy.} = object
    revision*: uint64
    framebufferCount*: uint64
    framebuffers*: uint64

static:
  doAssert sizeof(StartMarker) == 32
  doAssert sizeof(BaseRevision) == 24
  doAssert sizeof(EndMarker) == 16
  doAssert sizeof(RequestBlock) == 48
  doAssert sizeof(LimineHhdmResponse) == 16
  doAssert sizeof(LimineMemmapEntry) == 24
  doAssert sizeof(LimineMemmapResponse) == 24
  doAssert sizeof(LimineExecutableAddressResponse) == 24
  doAssert sizeof(LimineRsdpResponse) == 16
  doAssert sizeof(LimineFramebuffer) == 88
  doAssert sizeof(LimineFramebufferResponse) == 24
  doAssert alignof(BaseRevision) == 8
  doAssert alignof(RequestBlock) == 8

var limineStartMarker* {.exportc, codegenDecl: LimineRequestDecl.}: StartMarker = [
  0xf6b8f4b39de7d1ae'u64,
  0xfab91a6940fcb9cf'u64,
  0x785c6ed015d3e316'u64,
  0x181e920a7852b9d9'u64
]

var baseRevision* {.exportc, codegenDecl: LimineRequestDecl.}: BaseRevision = [
  0xf9562b2d5c95a6c8'u64,
  0x6a7b384944536bdc'u64,
  6'u64
]

var hhdmRequest* {.exportc, codegenDecl: LimineRequestDecl.}: RequestBlock = [
  LimineCommonMagic0,
  LimineCommonMagic1,
  HhdmRequestId2,
  HhdmRequestId3,
  0'u64,
  0'u64
]

var memmapRequest* {.exportc, codegenDecl: LimineRequestDecl.}: RequestBlock = [
  LimineCommonMagic0,
  LimineCommonMagic1,
  MemmapRequestId2,
  MemmapRequestId3,
  0'u64,
  0'u64
]

var executableAddressRequest* {.exportc, codegenDecl: LimineRequestDecl.}: RequestBlock = [
  LimineCommonMagic0,
  LimineCommonMagic1,
  ExecutableAddressRequestId2,
  ExecutableAddressRequestId3,
  0'u64,
  0'u64
]

var rsdpRequest* {.exportc, codegenDecl: LimineRequestDecl.}: RequestBlock = [
  LimineCommonMagic0,
  LimineCommonMagic1,
  RsdpRequestId2,
  RsdpRequestId3,
  0'u64,
  0'u64
]

var framebufferRequest* {.exportc, codegenDecl: LimineRequestDecl.}: RequestBlock = [
  LimineCommonMagic0,
  LimineCommonMagic1,
  FramebufferRequestId2,
  FramebufferRequestId3,
  0'u64,
  0'u64
]

var limineEndMarker* {.exportc, codegenDecl: LimineRequestDecl.}: EndMarker = [
  0xadc0e0531bb10d03'u64,
  0x9572709f31764c62'u64
]

proc baseRevisionSupported*(): bool =
  ## LIMINE_BASE_REVISION_SUPPORTED: the bootloader sets field [2] to 0 only
  ## when it supports the requested base revision. The declaration is volatile
  ## so this reads memory instead of folding the initial value 6.
  baseRevision[2] == 0'u64

proc hhdmResponse*(): ptr LimineHhdmResponse =
  cast[ptr LimineHhdmResponse](hhdmRequest[5])

proc memmapResponse*(): ptr LimineMemmapResponse =
  cast[ptr LimineMemmapResponse](memmapRequest[5])

proc executableAddressResponse*(): ptr LimineExecutableAddressResponse =
  cast[ptr LimineExecutableAddressResponse](executableAddressRequest[5])

proc rsdpResponse*(): ptr LimineRsdpResponse =
  cast[ptr LimineRsdpResponse](rsdpRequest[5])

proc framebufferResponse*(): ptr LimineFramebufferResponse =
  cast[ptr LimineFramebufferResponse](framebufferRequest[5])
