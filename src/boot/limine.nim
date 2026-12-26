## Limine protocol request delimiters and base revision tag.
##
## Base revision 6 is requested. All three objects are statically initialised
## in the loaded image (not at NimMainModule time) and kept in their own
## writable loadable segment so the bootloader can update the base revision
## tag in place.

type
  StartMarker = array[4, uint64]
  BaseRevision = array[3, uint64]
  EndMarker = array[2, uint64]

static:
  doAssert sizeof(StartMarker) == 32
  doAssert sizeof(BaseRevision) == 24
  doAssert sizeof(EndMarker) == 16
  doAssert alignof(BaseRevision) == 8

var limineStartMarker* {.exportc, codegenDecl: "__attribute__((used, aligned(8), section(\".limine_requests_start\"))) volatile $# $#".}: StartMarker = [
  0xf6b8f4b39de7d1ae'u64,
  0xfab91a6940fcb9cf'u64,
  0x785c6ed015d3e316'u64,
  0x181e920a7852b9d9'u64
]

var baseRevision* {.exportc, codegenDecl: "__attribute__((used, aligned(8), section(\".limine_requests\"))) volatile $# $#".}: BaseRevision = [
  0xf9562b2d5c95a6c8'u64,
  0x6a7b384944536bdc'u64,
  6'u64
]

var limineEndMarker* {.exportc, codegenDecl: "__attribute__((used, aligned(8), section(\".limine_requests_end\"))) volatile $# $#".}: EndMarker = [
  0xadc0e0531bb10d03'u64,
  0x9572709f31764c62'u64
]

proc baseRevisionSupported*(): bool =
  ## LIMINE_BASE_REVISION_SUPPORTED: the bootloader sets field [2] to 0 only
  ## when it supports the requested base revision. The declaration is volatile
  ## so this reads memory instead of folding the initial value 6.
  baseRevision[2] == 0'u64
