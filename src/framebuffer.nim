## Limine framebuffer discovery, MMIO mapping, and bounded 32bpp RGB surface.
##
## The framebuffer response and its structures are validated as untrusted
## HHDM-mapped Limine data. The scanout is mapped explicitly through an
## allocated VA window with a write-combining cache policy; it is not mapped by
## pagingInit().

import ./boot/limine
import ./address
import ./memory
import ./paging
import ./va

const
  MaxDimension = 16384'u64
  BytesPerPixel = 4'u64
  RgbMemoryModel = 1'u8

type
  FramebufferError* = enum
    fbOk,
    fbMissingResponse,
    fbResponseUnmapped,
    fbNoFramebuffers,
    fbArrayUnmapped,
    fbNullEntry,
    fbEntryUnmapped,
    fbBadGeometry,
    fbUnsupportedModel,
    fbUnsupportedBpp,
    fbBadMask,
    fbBadAddress,
    fbNotHhdm,
    fbNoMemmapEntry,
    fbVaAllocFailed,
    fbMapFailed,
    fbNotInitialized

  FramebufferInfo* = object
    width*: uint64
    height*: uint64
    pitch*: uint64
    bpp*: uint16
    redShift*: uint8
    greenShift*: uint8
    blueShift*: uint8
    physicalBase*: uint64
    baseVa*: uint64
    mappedBytes*: uint64

proc mmioRead32(address: uint64): uint32
  {.importc: "katana_mmio_read32", cdecl.}
proc mfence() {.importc: "katana_mfence", cdecl.}

var
  fbInfo: FramebufferInfo
  fbWindow: VaWindow
  fbReady = false

proc channelMask(shift, size: uint8): uint32 =
  if size == 0'u8 or size > 8'u8 or uint32(shift) + uint32(size) > 32'u32:
    return 0'u32
  (0xFF'u32 shr (8'u32 - uint32(size))) shl uint32(shift)

proc validateMasks(fb: LimineFramebuffer): FramebufferError =
  if fb.redMaskSize != 8'u8 or fb.greenMaskSize != 8'u8 or
      fb.blueMaskSize != 8'u8:
    return fbBadMask
  let r = channelMask(fb.redMaskShift, fb.redMaskSize)
  let g = channelMask(fb.greenMaskShift, fb.greenMaskSize)
  let b = channelMask(fb.blueMaskShift, fb.blueMaskSize)
  if r == 0'u32 or g == 0'u32 or b == 0'u32:
    return fbBadMask
  if (r and g) != 0'u32 or (r and b) != 0'u32 or (g and b) != 0'u32:
    return fbBadMask
  fbOk

proc validateGeometry(fb: LimineFramebuffer): FramebufferError =
  if fb.width == 0'u64 or fb.height == 0'u64 or
      fb.width > MaxDimension or fb.height > MaxDimension:
    return fbBadGeometry
  if fb.width > 0xFFFFFFFF'u64 div BytesPerPixel:
    return fbBadGeometry
  let minPitch = fb.width * BytesPerPixel
  if fb.pitch < minPitch or (fb.pitch and 3'u64) != 0'u64:
    return fbBadGeometry
  if fb.height > 0xFFFFFFFF'u64 div fb.pitch:
    return fbBadGeometry
  fbOk

proc framebufferInit*(): FramebufferError =
  if fbReady:
    return fbOk
  let resp = framebufferResponse()
  if resp == nil:
    return fbMissingResponse
  if not isHhdmPointerMapped(cast[uint64](resp),
      uint64(sizeof(LimineFramebufferResponse))):
    return fbResponseUnmapped
  let count = resp.framebufferCount
  if count == 0'u64:
    return fbNoFramebuffers
  if count > 64'u64:
    return fbNoFramebuffers
  if resp.framebuffers == 0'u64:
    return fbArrayUnmapped
  if not isHhdmPointerMapped(resp.framebuffers, count * 8'u64):
    return fbArrayUnmapped
  let arrayPtr = cast[ptr UncheckedArray[uint64]](resp.framebuffers)
  let fbPtr = arrayPtr[0]
  if fbPtr == 0'u64:
    return fbNullEntry
  if not isHhdmPointerMapped(fbPtr, uint64(sizeof(LimineFramebuffer))):
    return fbEntryUnmapped
  let fb = cast[ptr LimineFramebuffer](fbPtr)[]

  var err = validateGeometry(fb)
  if err != fbOk:
    return err
  if fb.memoryModel != RgbMemoryModel:
    return fbUnsupportedModel
  if fb.bpp != 32'u16:
    return fbUnsupportedBpp
  err = validateMasks(fb)
  if err != fbOk:
    return err

  if fb.address == 0'u64:
    return fbBadAddress
  if fb.address < hhdmOffset():
    return fbNotHhdm
  let phys = fb.address - hhdmOffset()
  if not isPageAligned(phys):
    return fbBadAddress
  let bytes = fb.pitch * fb.height
  if bytes > 0xFFFFFFFFFFFFFFFF'u64 - PageMask:
    return fbBadGeometry
  let mappedBytes = alignUpPage(bytes)
  if phys > 0xFFFFFFFFFFFFFFFF'u64 - mappedBytes:
    return fbBadAddress

  # The framebuffer feature is authoritative; the type-7 memory-map entry is
  # only checked to ensure the physical range lies in a declared scanout.
  var inFramebufferEntry = false
  for i in 0 ..< memmapEntryCount():
    let e = memmapEntryAt(i)
    if e.typ != MemmapFramebuffer:
      continue
    let eEnd = e.base + e.length
    if phys >= e.base and phys + bytes <= eEnd:
      inFramebufferEntry = true
      break
  if not inFramebufferEntry:
    return fbNoMemmapEntry

  var window: VaWindow
  if vaAlloc(mappedBytes, PageSize, window) != vaOk:
    return fbVaAllocFailed
  let mapErr = mapMmioRangePolicy(window.base, phys, mappedBytes,
                                  cpWriteCombining)
  if mapErr != pgOk:
    discard vaRelease(window)
    return fbMapFailed
  fbWindow = window

  fbInfo = FramebufferInfo(
    width: fb.width,
    height: fb.height,
    pitch: fb.pitch,
    bpp: fb.bpp,
    redShift: fb.redMaskShift,
    greenShift: fb.greenMaskShift,
    blueShift: fb.blueMaskShift,
    physicalBase: phys,
    baseVa: window.base,
    mappedBytes: mappedBytes
  )
  fbReady = true
  fbOk

proc framebufferInitialized*(): bool {.inline.} =
  fbReady

proc framebufferInfo*(): FramebufferInfo {.inline.} =
  fbInfo

proc encodePixel*(rgb: uint32): uint32 {.inline.} =
  let r = (rgb shr 16) and 0xFF'u32
  let g = (rgb shr 8) and 0xFF'u32
  let b = rgb and 0xFF'u32
  (r shl uint32(fbInfo.redShift)) or
    (g shl uint32(fbInfo.greenShift)) or
    (b shl uint32(fbInfo.blueShift))

proc pixelOffset(x, y: uint64): uint64 {.inline.} =
  y * fbInfo.pitch + x * BytesPerPixel

proc putPixel*(x, y: uint64, rgb: uint32): bool =
  ## Write one 32bpp RGB pixel. Returns false when uninitialized or out of bounds.
  if not fbReady:
    return false
  if x >= fbInfo.width or y >= fbInfo.height:
    return false
  cast[ptr uint32](fbInfo.baseVa + pixelOffset(x, y))[] = encodePixel(rgb)
  true

proc readPixel*(x, y: uint64, outRaw: var uint32): bool =
  ## Read back the raw device pixel at (x, y).
  if not fbReady:
    return false
  if x >= fbInfo.width or y >= fbInfo.height:
    return false
  mfence()
  outRaw = mmioRead32(fbInfo.baseVa + pixelOffset(x, y))
  true

proc fillRect*(x, y, width, height: uint64, rgb: uint32): bool =
  if not fbReady:
    return false
  if width == 0'u64 or height == 0'u64:
    return false
  if x >= fbInfo.width or y >= fbInfo.height:
    return false
  if width > fbInfo.width - x or height > fbInfo.height - y:
    return false
  let pixel = encodePixel(rgb)
  var row = 0'u64
  while row < height:
    var col = 0'u64
    let rowBase = fbInfo.baseVa + (y + row) * fbInfo.pitch
    while col < width:
      cast[ptr uint32](rowBase + (x + col) * BytesPerPixel)[] = pixel
      col = col + 1'u64
    row = row + 1'u64
  true

proc fillScreen*(rgb: uint32): bool =
  if not fbReady:
    return false
  fillRect(0'u64, 0'u64, fbInfo.width, fbInfo.height, rgb)

proc scrollUpPixels*(pixels: uint64, rgb: uint32): bool =
  ## Move the framebuffer image up by `pixels` scanlines and fill the exposed
  ## bottom rows with `rgb`. Used by the text console's bounded scroll path.
  if not fbReady or pixels == 0'u64 or pixels >= fbInfo.height:
    return false
  let width = fbInfo.width
  let height = fbInfo.height
  var y = 0'u64
  while y < height - pixels:
    let dst = fbInfo.baseVa + y * fbInfo.pitch
    let src = fbInfo.baseVa + (y + pixels) * fbInfo.pitch
    var x = 0'u64
    while x < width:
      let value = cast[ptr uint32](src + x * BytesPerPixel)[]
      cast[ptr uint32](dst + x * BytesPerPixel)[] = value
      x = x + 1'u64
    y = y + 1'u64
  let blank = encodePixel(rgb)
  while y < height:
    let dst = fbInfo.baseVa + y * fbInfo.pitch
    var x = 0'u64
    while x < width:
      cast[ptr uint32](dst + x * BytesPerPixel)[] = blank
      x = x + 1'u64
    y = y + 1'u64
  true

proc scrollUpRectPixels*(x, y, width, height, pixels: uint64,
    rgb: uint32): bool =
  ## Move a rectangular slice of the framebuffer up by `pixels` scanlines and
  ## fill the exposed bottom rows with `rgb`. Used by scroll regions without
  ## touching rows outside the rectangle.
  if not fbReady or width == 0'u64 or height == 0'u64 or pixels == 0'u64 or
      pixels >= height:
    return false
  if x >= fbInfo.width or y >= fbInfo.height or
      width > fbInfo.width - x or height > fbInfo.height - y:
    return false
  var row = 0'u64
  while row < height - pixels:
    let dst = fbInfo.baseVa + (y + row) * fbInfo.pitch + x * BytesPerPixel
    let src = fbInfo.baseVa + (y + row + pixels) * fbInfo.pitch +
      x * BytesPerPixel
    var col = 0'u64
    while col < width:
      let value = cast[ptr uint32](src + col * BytesPerPixel)[]
      cast[ptr uint32](dst + col * BytesPerPixel)[] = value
      col = col + 1'u64
    row = row + 1'u64
  let blank = encodePixel(rgb)
  while row < height:
    let dst = fbInfo.baseVa + (y + row) * fbInfo.pitch + x * BytesPerPixel
    var col = 0'u64
    while col < width:
      cast[ptr uint32](dst + col * BytesPerPixel)[] = blank
      col = col + 1'u64
    row = row + 1'u64
  true
