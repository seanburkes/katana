# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone: KATFS2 write-ahead journal and crash recovery

Learning goal: understand why rewriting a multi-sector filesystem in place
cannot survive a crash between sector writes, how a redo write-ahead journal
separates prepare, commit, checkpoint, and clear phases using flushes and an
atomic commit record, why recovery must be idempotent and must ignore
uncommitted or torn transactions safely, and how crash injection plus
multi-boot tests prove before-commit rollback and after-commit/mid-checkpoint
redo.

Checkpoints:

1. Extend KATFS2 geometry and superblock to version 2 with a fixed journal
   region carved from the end of the data disk: `JournalSectors = 256`,
   `JournalStartSector = 32512`, `DataSectors = 32495`, and superblock fields
   `journalStartSector`/`journalSectorCount` at offsets 64/72 with reserved
   tail 80..512 validated zero. Update `src/fs2.nim` superblock/geometry/extent
   validation, `tools/boot/katfs2.py` formatter/parser/checker, and all
   existing tests/scripts with hardcoded free-block totals.
2. Define the journal on-disk layout: header/commit sector at journal start
   (magic `KATJRNL1`, version 1, entry count, FNV-1a checksum over target
   descriptors plus payload sectors, zero reserved tail), three descriptor
   sectors holding up to 192 unique target sector u64s, and payload sectors
   holding the replacement 512-byte images. Validate all targets stay in the
   writable metadata/data area (never superblock or journal), reject duplicate
   targets, and bound entry count.
3. Route all mutating KATFS2 sector writes (file data zero/copy/write, symlink
   target, entry table, bitmap) through a transaction helper that coalesces
   repeated target writes into journal payload slots. Implement
   `commitJournalTxn`: write descriptors, compute checksum, flush payload and
   descriptors, write commit header, flush, checkpoint payload sectors to
   their targets, flush, clear header, flush. Abort/reset uncommitted
   transactions on pre-commit failure; fail closed if a post-commit checkpoint
   fails. Add `f2BadJournal` and audit counters for journal commits, replays,
   recovered sectors, and errors.
4. Recover at mount before loading/validating metadata: zero header means
   clean; a partial/non-magic header is treated as uncommitted and cleared; a
   full-magic committed header validates version/count/reserved/targets/
   checksum, replays every payload sector idempotently, flushes, clears the
   header, and flushes. Invalid committed journal returns `f2BadJournal` and
   fails closed. Expose test-only crash injection points for before-commit,
   after-commit, and after N checkpoint sectors, plus a journal-clean test
   query.
5. Update `src/fs2test.nim` malformed superblock corpus for v2 journal fields
   and reserved tail offset, and update host `katfs2.py` to reject dirty/bad
   journals and validate v2 geometry while preserving existing check options
   and summary format.
6. Add `src/journaltest.nim`, `tools/boot/test-journal.sh`, and
   `just test-journal`: four boots on the same disposable disk covering normal
   journaled transactions and multi-sector writes, crash before commit
   (uncommitted write ignored, old content survives, journal clean), crash
   after commit before checkpoint (mount replay produces new content and
   audit replay counts), and crash mid-checkpoint (already-checkpointed sector
   replay is idempotent and metadata/data become consistent), plus final host
   raw-image content/geometry/journal checks and leak/TSS/canary checks.
7. Update `docs/phase0-contract.md`, write
   `docs/tutorial/45-katfs2-journal-and-crash-recovery.md` from observed
   serial/host checks, run `just check` and the scoped regression suites
   (`test-journal`, `test-fs2`, `test-namespace`, `test-symlink`,
   `test-hardlink`, `test-perm`, `test-exec`, `test-shell`), then commit,
   merge, push, and clean up.
8. Reset this section to `## Next milestone — not yet specified` when done.

Reproducible commands:

```sh
just check
just test-journal
just test-fs2 && just test-namespace && just test-symlink && just test-hardlink && just test-perm && just test-exec && just test-shell
```

Acceptance criterion: `KATANA: JOURNAL OK` appears once on COM1 after four
boots on the same disk, showing: normal journaled writes and multi-sector file
content verified, before-commit crash leaves old data and clean journal with
zero replays, after-commit crash recovers new data with replay/commit audit
counts, mid-checkpoint crash replays idempotently to consistent content and
metadata, host `katfs2.py check` validates the final v2 image content/geometry
and clean journal, and all scoped regression suites green.

Out of scope: block caching; journaling the superblock or format transitions;
checkpoints/parallel transactions; log-structured or checksummed data sectors
beyond the transaction checksum; crash testing during header-sector torn writes
or during mount recovery itself; mmap/writeback caches; SMP locking;
user-visible fsck/repair tooling; and changing KATFS2 file/path limits.

## Later

### Other later work

- SMP-safe descriptor/task/filesystem locking.
- Block caching for KATFS2.
- Dynamic linking/ELF interpreters.
