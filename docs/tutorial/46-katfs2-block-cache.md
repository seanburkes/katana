# 46. KATFS2 Bounded Write-Back Block Cache

Every KATFS2 read or write used to go straight to `virtio-blk`, one 512-byte
sector at a time. A single file read re-read sector contents that the journal
commit had just written; a metadata update touched the same entry-table sector
repeatedly; and every operation paid the device round trip even when the
sector was already sitting in the kernel's `ioBuf` a moment earlier. On the
other hand, a cache is not free: a write-back cache introduces dirty state,
eviction choices, and a new failure mode—if a dirty sector is evicted or flushed
and the device write fails, the kernel must not pretend the data reached disk.

This milestone adds a small, allocation-free **write-back sector cache** to
KATFS2. It has eight fully associative 512-byte slots, uses LRU replacement,
tracks valid/dirty tags, writes dirty victims back on eviction and explicit
flush, and exposes hit/miss/writeback/eviction/flush statistics. KATFS2 routes
all sector I/O through it, and the journal's `flushDevice` drains dirty cache
slots before issuing the device flush so the crash-consistency ordering from
the previous milestone is preserved.

## A cache small enough to reason about

`src/blockcache.nim` defines a backend-agnostic cache:

```text
  BlockCacheSlots       = 8
  BlockCacheSectorSize  = 512
  valid[8]              slot contains a sector
  dirty[8]              cached bytes are newer than the backend
  sector[8]             u64 tag identifying the cached sector
  data[8][512]          cached sector bytes
  stamp[8]              monotonically increasing LRU timestamps
```

There is no heap, no hash table, and no dynamic allocation. A lookup is a
linear scan of eight slots (`findSlot`, `src/blockcache.nim:69`); a miss or a
write-miss chooses the first invalid slot, otherwise the slot with the
smallest `stamp` (`pickVictim`, `src/blockcache.nim:76`). Every hit/miss updates
`clock` and the slot's stamp with `touch`, so LRU order is just a linear scan
for the minimum stamp. The cache takes two callbacks at initialization
(`cacheInit`, `src/blockcache.nim:56`):

```text
  readProc(ctx, sector, dst)   -> bool   load a sector from the backend
  writeProc(ctx, sector, src)  -> bool   store a sector to the backend
```

Keeping the cache backend-agnostic lets `src/cachetest.nim` drive it with a
synthetic 64-sector memory disk, independent of virtio and KATFS2 geometry.
`src/fs2.nim` plugs in `cacheReadBackend`/`cacheWriteBackend`
(`src/fs2.nim:198`), which call `blockdevReadSector`/`blockdevWriteSector` on
the dedicated data disk.

### Reads, writes, dirty eviction, and failure

`cacheRead` (`src/blockcache.nim:111`) has the classic two paths:

- **hit**: increment `hits`, touch the slot, copy the 512 cached bytes to the
  caller; the backend is not called;
- **miss**: increment `misses`, choose a victim, write the victim back if it is
  dirty, read the requested sector into the slot, mark it valid/clean, stamp
  it, and copy to the caller.

If a dirty victim's write-back fails, `cacheRead` returns false without
reusing the slot or incrementing `evictions`; the dirty bytes are still in the
cache and a later retry can try again.

`cacheWrite` (`src/blockcache.nim:136`) does not read the old sector on a miss:
it copies the caller's 512 bytes into the chosen slot, marks it valid and
dirty, and stamps it. A write hit updates the bytes in place and re-dirties the
slot, so repeated writes to the same metadata sector coalesce in one cache
slot. A write miss that evicts a dirty victim writes the victim back first;
failure leaves the old slot intact and returns false.

`cacheFlush` (`src/blockcache.nim:158`) walks all slots and writes each
valid dirty slot through `writeProc`, clearing its dirty bit and incrementing
`writebacks` on each success. If a write fails, it returns false immediately;
earlier successfully written slots are clean and `writebacks` reflects them,
while the failed and later dirty slots remain dirty for a retry. A successful
flush increments `flushes` once (the number of flush passes, not the number of
sectors written). `cacheStats` returns the five counters, and
`cacheDirtyCount` is used by the model test to assert failure state.

Why LRU rather than random or FIFO? With eight slots and sequential metadata
plus data traffic, the journal commit itself streams many sectors through the
cache. LRU keeps recently written target sectors (and recently read file
sectors) hot; the model test pins the order with a deterministic sequence:
fill slots with sectors 0..7, touch sector 0, insert sector 8, and observe that
sector 1—not sector 0—is the victim, then reload sector 1 and check the hit/miss
counts.

## Wiring the cache into KATFS2

`src/fs2.nim` has one global `sectorCache` (`src/fs2.nim:158`). After
`blockdevDiscoverDataDisk` succeeds, `fs2Mount` calls `cacheInit` before reading
the superblock (`src/fs2.nim:971`), so even the first mount reads go through a
fresh empty cache. Every `blockdevReadSector(dataDev, ...)` and
`blockdevWriteSector(dataDev, ...)` in the filesystem was replaced by
`cacheReadSector`/`cacheWriteSector` wrappers (`src/fs2.nim:211`); only the two
backend callbacks call blockdev directly. That includes superblock reads,
journal header/descriptor/payload reads and writes, recovery replay, metadata
loads, `txnReadSector`/`txnWriteSector`, file data reads/writes, symlink reads,
and `fs2JournalCleanForTest`.

The important integration point is `flushDevice` (`src/fs2.nim:666`):

```text
  flushDevice():
      cacheFlush(sectorCache)        # write all dirty slots to virtio-blk
      blockdevFlush(dataDev)         # ask the device to make them durable
      flushCountValue += 1
```

Before the cache, `commitJournalTxn` wrote journal payload and descriptors,
called `blockdevFlush`, wrote the commit header, called `blockdevFlush`, then
checkpointed targets and flushed again. With a write-back cache, a bare
`blockdevFlush` would only flush whatever had already reached the device; dirty
sectors still sitting in cache slots would be missing. Putting `cacheFlush`
inside `flushDevice` preserves the exact journal ordering:

```text
  descriptors/payload -> cacheFlush -> device flush -> commit header
  -> cacheFlush -> device flush -> checkpoint targets -> cacheFlush
  -> device flush -> clear header -> cacheFlush -> device flush
```

The cache also makes the journal cheaper and safer in a subtle way. Payload
sectors written by `txnWriteSector` stay in cache if they fit, so checkpoint
reads of those payload sectors can hit memory instead of re-reading the journal
from disk. When the cache is too small, dirty payload/target sectors are evicted
with write-back before the next slot is reused; the explicit flush at each
phase boundary still guarantees the commit protocol's durability barrier.

Cache stats are surfaced in `Fs2Audit` (`src/fs2.nim:140`) as `cacheHits`,
`cacheMisses`, `cacheWritebacks`, `cacheEvictions`, and `cacheFlushes`. Existing
tests keep their old assertions and ignore the new fields; the new cache test
asserts they advance on real VFS traffic.

## What the tests actually demonstrate

`src/cachetest.nim` has two halves.

### Model half: deterministic LRU, write-back, flush retry

The synthetic backend is a 64-sector array with read/write call counters and a
single injectable failing sector. The model test (`src/cachetest.nim:93`)
checks:

1. **Read miss then hit**: reading sector 0 twice calls the backend once, fills
   the data correctly, and reports `hits=1`, `misses=1`.
2. **LRU order**: reset the cache, read sectors 0..7, touch sector 0, read
   sector 8 (evicts sector 1), read sector 0 (must still hit), read sector 1
   (must miss and reload). Stats must be exactly `hits=2`, `misses=10`,
   `evictions=2`, backend reads `10`.
3. **Dirty eviction write-back**: write sector 10 dirty, then write sectors
   11..18 through the 8-slot cache. Writing sector 18 evicts the oldest dirty
   slot (sector 10); the backend sector 10 must already contain the written
   pattern, `writebacks=1`, `evictions=1`, `dirty=8`. Flush writes the remaining
   8 dirty sectors, updates the backend, and leaves `dirty=0`,
   `writebacks=9`, `flushes=1`.
4. **Failed flush leaves dirty state for retry**: write sectors 20 and 21
   dirty, make the backend reject sector 20, call `cacheFlush`—it must return
   false and leave `dirty=2`; clear the failure, flush again—it must succeed
   with both sectors written, `flushes=1`, `writebacks=2`, `dirty=0`.

### VFS half: real KATFS2 traffic

After the model checks, `testVfs` (`src/cachetest.nim:228`) mounts a fresh
KATFS2 disk, creates `/cache` and `/cache/file`, writes 900 bytes consisting of
`"CACHE\n"` repeated 150 times (two data sectors plus metadata/journal traffic),
closes it, and reads the file twice through the VFS. The first read may miss;
the second must hit at least some cached sectors. The test asserts:

- both reads return exact content;
- `cacheHits` after the second read is greater than both the pre-VFS count and
  the mid-read count;
- `cacheMisses`, `cacheWritebacks`, `cacheEvictions`, and `cacheFlushes` all
  advance relative to the pre-VFS snapshot;
- no descriptors, tasks, or frames leak, stack canaries are intact, and TSS
  `rsp0` is cleared.

Observed serial output:

```text
KATANA: BOOT OK
CACHE: model ok
CACHE: vfs ok
CACHE: summary hits=6 misses=235 writebacks=115 evictions=227 flushes=12
KATANA: CACHE OK
```

The hit count is small because the test does not touch the same data many
times; six hits come from the repeated cached reads plus metadata lookups, while
the 235 misses include the initial superblock/metadata reads, the 900-byte
write's journal/metadata/data sectors, and the two file reads. The 115
writebacks and 227 evictions show that the 8-slot cache really is being
pressured by the 16-sector metadata persists and journal traffic, and the 12
flushes correspond to the commit phase barriers across mount/create/write/close.
The exact numbers are deterministic for this test sequence but the script only
asserts they are positive and the final host image matches.

The host checker on the final disk image validates both the cached-write
content and geometry:

```text
KATFS2: check ok files=1 dirs=1 links=0 usedBlocks=2 freeBlocks=32493
```

with the SHA-256 of `cache/file` matching `"CACHE\n"` repeated 150 times. This
proves the final commit's flush drained every dirty cache slot to disk before
the VM was stopped.

Scoped regression run:

```sh
just check
just test-cache
just test-fs2 && just test-journal && just test-namespace &&
just test-symlink && just test-hardlink && just test-perm &&
just test-exec && just test-shell
```

All passed. `test-fs2` and `test-journal` exercise the cache through normal
persistence and all four crash-recovery boots (including journal replay with a
fresh cache at mount); namespace/symlink/hardlink/perm/exec/shell exercise all
VFS mutation and read paths on top of the cached sector layer.

## What was verified and what was not

Verified under QEMU/OVMF and the synthetic model test:

- 8-slot LRU replacement order with exact hit/miss/eviction counts;
- dirty eviction write-back before slot reuse, explicit flush write-back, and
  dirty-state retention/retry after a backend write failure;
- KATFS2 all-sector I/O routing through the cache, cache init before mount
  reads, and `cacheFlush` before `blockdevFlush` at every journal phase;
- real VFS `/cache/file` 900-byte write and repeated reads with advancing cache
  audit counters and matching content;
- final host raw-image content hash and block totals; all scoped regression
  suites green including journal crash recovery.

Not implemented or verified:

- no read-ahead/prefetch, variable-size or multi-device cache, cache
  partitioning, or persistent cache metadata;
- no write-through mode switch or user-visible cache controls; dirty data is
  always written on eviction or flush;
- single CPU only: there is no cross-CPU coherence protocol or lock around the
  cache (consistent with the rest of Katana's single-CPU storage stack);
- no benchmarking of hit-rate/tail-latency impact or tuning of the 8-slot
  capacity; eviction policy is fixed LRU;
- read-only initramfs sectors are not cached; only the writable KATFS2 data
  disk goes through `BlockCache`.

## Summary

1. `src/blockcache.nim` implements a fixed 8-slot, 512-byte, fully associative
   LRU write-back cache with read/write callbacks, dirty tracking, write-back
   on eviction/flush, failure-safe retry, and stats.
2. `src/fs2.nim` initializes the cache at mount, routes every KATFS2 sector
   read/write through it, drains dirty slots in `flushDevice` before device
   flush, and reports cache hits/misses/writebacks/evictions/flushes in
   `Fs2Audit`.
3. `src/cachetest.nim` and `tools/boot/test-cache.sh` prove deterministic LRU
   and dirty write-back behavior in a model backend and real KATFS2 VFS cache
   traffic with host content verification.

## Things to try

- Run `just test-cache` and compare `hits=6 misses=235`. Why are hits so low
  relative to misses for a 900-byte file? What sequence of repeated reads
  would raise the hit rate, and which cache slots would they reuse?
- Change `BlockCacheSlots` from 8 to 4 and rerun `just test-cache` and
  `just test-journal`. How do evictions/writebacks change, and does crash
  recovery still pass?
- Remove `cacheFlush` from `flushDevice` and run `just test-cache` followed by
  the host `katfs2.py` check. Which dirty sectors could be missing from the
  final image?
- Make `cacheWrite` read the old sector on a write miss before overwriting it.
  Does any correctness property change, and which counter would increase?
- Change LRU to FIFO (ignore `touch`) and rerun the model test. Which exact
  assertion in `testModel` fails first?
