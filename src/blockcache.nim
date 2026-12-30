## Fixed-capacity write-back sector cache.
##
## The cache is allocation-free and backend-agnostic: callers supply 512-byte
## sector read/write callbacks. Eight fully-associative slots use LRU
## replacement; dirty slots are written back on eviction and explicit flush.
## A failed write-back leaves the slot dirty so a later flush can retry.

const
  BlockCacheSectorSize* = 512
  BlockCacheSlots* = 8

type
  BlockCacheStats* = object
    hits*: uint64
    misses*: uint64
    writebacks*: uint64
    evictions*: uint64
    flushes*: uint64

  BlockCacheReadProc* = proc(ctx: pointer, sector: uint64,
    dst: ptr uint8): bool {.nimcall.}
  BlockCacheWriteProc* = proc(ctx: pointer, sector: uint64,
    src: ptr uint8): bool {.nimcall.}

  BlockCache* = object
    readProc: BlockCacheReadProc
    writeProc: BlockCacheWriteProc
    ctx: pointer
    valid: array[BlockCacheSlots, bool]
    dirty: array[BlockCacheSlots, bool]
    sector: array[BlockCacheSlots, uint64]
    data: array[BlockCacheSlots, array[BlockCacheSectorSize, uint8]]
    stamp: array[BlockCacheSlots, uint64]
    clock: uint64
    hits: uint64
    misses: uint64
    writebacks: uint64
    evictions: uint64
    flushes: uint64

proc cacheReset*(cache: var BlockCache) =
  for i in 0 ..< BlockCacheSlots:
    cache.valid[i] = false
    cache.dirty[i] = false
    cache.sector[i] = 0'u64
    cache.stamp[i] = 0'u64
    for b in 0 ..< BlockCacheSectorSize:
      cache.data[i][b] = 0'u8
  cache.clock = 0'u64
  cache.hits = 0'u64
  cache.misses = 0'u64
  cache.writebacks = 0'u64
  cache.evictions = 0'u64
  cache.flushes = 0'u64

proc cacheInit*(cache: var BlockCache, ctx: pointer,
    readProc: BlockCacheReadProc, writeProc: BlockCacheWriteProc) =
  cache.readProc = readProc
  cache.writeProc = writeProc
  cache.ctx = ctx
  cacheReset(cache)

proc copyBytes(dst, src: ptr uint8) =
  let d = cast[ptr UncheckedArray[uint8]](dst)
  let s = cast[ptr UncheckedArray[uint8]](src)
  for i in 0 ..< BlockCacheSectorSize:
    d[i] = s[i]

proc findSlot(cache: BlockCache, sector: uint64): int =
  for i in 0 ..< BlockCacheSlots:
    if cache.valid[i] and cache.sector[i] == sector:
      return i
  -1

proc pickVictim(cache: BlockCache): int =
  for i in 0 ..< BlockCacheSlots:
    if not cache.valid[i]:
      return i
  var oldest = 0
  for i in 1 ..< BlockCacheSlots:
    if cache.stamp[i] < cache.stamp[oldest]:
      oldest = i
  oldest

proc touch(cache: var BlockCache, slot: int) =
  cache.clock = cache.clock + 1'u64
  cache.stamp[slot] = cache.clock

proc writeBackSlot(cache: var BlockCache, slot: int): bool =
  if not cache.valid[slot] or not cache.dirty[slot]:
    return true
  if cache.writeProc.isNil:
    return false
  if not cache.writeProc(cache.ctx, cache.sector[slot],
      addr cache.data[slot][0]):
    return false
  cache.dirty[slot] = false
  cache.writebacks = cache.writebacks + 1'u64
  true

proc prepareSlot(cache: var BlockCache, outSlot: var int): bool =
  let slot = pickVictim(cache)
  if cache.valid[slot]:
    if cache.dirty[slot] and not writeBackSlot(cache, slot):
      outSlot = -1
      return false
    cache.evictions = cache.evictions + 1'u64
  outSlot = slot
  true

proc cacheRead*(cache: var BlockCache, sector: uint64,
    dst: ptr uint8): bool =
  if dst.isNil or cache.readProc.isNil:
    return false
  let found = findSlot(cache, sector)
  if found >= 0:
    cache.hits = cache.hits + 1'u64
    touch(cache, found)
    copyBytes(dst, addr cache.data[found][0])
    return true
  cache.misses = cache.misses + 1'u64
  var slot = -1
  if not prepareSlot(cache, slot):
    return false
  if not cache.readProc(cache.ctx, sector, addr cache.data[slot][0]):
    cache.valid[slot] = false
    cache.dirty[slot] = false
    return false
  cache.valid[slot] = true
  cache.dirty[slot] = false
  cache.sector[slot] = sector
  touch(cache, slot)
  copyBytes(dst, addr cache.data[slot][0])
  true

proc cacheWrite*(cache: var BlockCache, sector: uint64,
    src: ptr uint8): bool =
  if src.isNil:
    return false
  let found = findSlot(cache, sector)
  if found >= 0:
    cache.hits = cache.hits + 1'u64
    copyBytes(addr cache.data[found][0], src)
    cache.dirty[found] = true
    touch(cache, found)
    return true
  cache.misses = cache.misses + 1'u64
  var slot = -1
  if not prepareSlot(cache, slot):
    return false
  copyBytes(addr cache.data[slot][0], src)
  cache.valid[slot] = true
  cache.dirty[slot] = true
  cache.sector[slot] = sector
  touch(cache, slot)
  true

proc cacheFlush*(cache: var BlockCache): bool =
  if cache.writeProc.isNil:
    return false
  for i in 0 ..< BlockCacheSlots:
    if cache.valid[i] and cache.dirty[i]:
      if not cache.writeProc(cache.ctx, cache.sector[i],
          addr cache.data[i][0]):
        return false
      cache.dirty[i] = false
      cache.writebacks = cache.writebacks + 1'u64
  cache.flushes = cache.flushes + 1'u64
  true

proc cacheStats*(cache: BlockCache): BlockCacheStats =
  result.hits = cache.hits
  result.misses = cache.misses
  result.writebacks = cache.writebacks
  result.evictions = cache.evictions
  result.flushes = cache.flushes

proc cacheDirtyCount*(cache: BlockCache): int =
  var count = 0
  for i in 0 ..< BlockCacheSlots:
    if cache.valid[i] and cache.dirty[i]:
      inc count
  count
