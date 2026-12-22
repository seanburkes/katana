type
  BaseRevision* = array[3, uint64]

static:
  doAssert sizeof(BaseRevision) == 24
  doAssert alignof(BaseRevision) == 8

var baseRevision* {.exportc, codegenDecl: "__attribute__((used, aligned(8), section(\".limine_requests\"))) volatile $# $#".}: BaseRevision = [
  0xf9562b2d5c95a6c8'u64,
  0x6a7b384944536bdc'u64,
  6'u64
]
