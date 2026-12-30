# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone: KATFS2 bounded write-back block cache

Learning goal: understand how a fixed-capacity block cache turns repeated sector
reads into memory hits, why a write-back cache must track dirty sectors and
write them on eviction and flush, how LRU replacement chooses an eviction
victim, how cache flush ordering composes with the redo journal's
payload/header/checkpoint flushes, and how cache statistics and failure paths
are verified without a heap.

Checkpoints:

1. Add `src/blockcache.nim`: a fixed-slot (8-sector), no-heap sector cache with
   read/write backend callbacks, valid/dirty/tag/stamp/data arrays, LRU
   replacement, write-back on dirty eviction and explicit flush, cache reset,
   and stats (`hits`, `misses`, `writebacks`, `evictions`, `flushes`). Read
   hits copy cached bytes; read misses load from the backend; write hits/misses
   mark dirty and coalesce; failed backend writeback/flush leaves the failed
   slot dirty and returns false; cache reset clears valid/dirty/tag/stamp/clock
   and stats.
2. Wire KATFS2 sector I/O through the cache in `src/fs2.nim`: initialize/reset
   the cache after data-disk discovery in `fs2Mount`, route all target and
   journal sector reads/writes through cache helpers (no direct blockdev
   access outside backend callbacks), and make `flushDevice()` flush dirty
   cache slots before the device flush so journal prepare/commit/checkpoint
   ordering remains durable. Add `cacheHits`/`cacheMisses`/`cacheWritebacks`/
   `cacheEvictions`/`cacheFlushes` to `Fs2Audit`.
3. Add `src/cachetest.nim`, `tools/boot/test-cache.sh`, and `just test-cache`:
   model tests with a synthetic sector backend covering read hits/misses,
   LRU victim selection, dirty eviction write-back, explicit flush, write
   failure retry, and stats; then mount a fresh KATFS2 disk, create
   `/cache/file` with 900 bytes (`"CACHE\n"` repeated 150 times), read it
   twice through the VFS, assert cache hit/miss/writeback/eviction/flush audit
   counters advanced and content matches, and assert clean descriptors/tasks/
   frames/canaries/TSS. Host `katfs2.py` validates the final image content hash
   and block totals.
4. Update `docs/phase0-contract.md`, write
   `docs/tutorial/46-katfs2-block-cache.md` from observed serial/host/model
   evidence, run `just check` and the scoped regression suites (`test-cache`,
   `test-fs2`, `test-journal`, `test-namespace`, `test-symlink`,
   `test-hardlink`, `test-perm`, `test-exec`, `test-shell`), then commit,
   merge, push, and clean up.
5. Reset this section to `## Next milestone — not yet specified` when done.

Reproducible commands:

```sh
just check
just test-cache
just test-fs2 && just test-journal && just test-namespace && just test-symlink && just test-hardlink && just test-perm && just test-exec && just test-shell
```

Acceptance criterion: `KATANA: CACHE OK` appears once on COM1 with cache model
and VFS markers, cache audit counters advancing (hits, misses, writebacks,
evictions, flushes), `/cache/file` content matching after repeated cached
reads, host `katfs2.py check` passing on the final image
(`files=1 dirs=1 links=0 usedBlocks=2 freeBlocks=32493` with the expected
SHA-256), no leaked frames/tasks/descriptors, and all scoped regression suites
green including journal crash recovery.

Out of scope: read-ahead/prefetching, variable-size cache, multi-device cache,
coherence across CPUs (single CPU only), write-through mode switching,
persistent cache metadata, cache eviction policy tuning beyond LRU, block
caching of the read-only initramfs, and SMP locking/journal changes.

## Later

### Other later work

- SMP-safe descriptor/task/filesystem locking.
- Dynamic linking/ELF interpreters.
