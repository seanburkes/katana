# 45. KATFS2 Write-Ahead Journal and Crash Recovery

Suppose KATFS2 is halfway through creating a file or extending one. The new
entry-table sector has reached the disk, the bitmap sector has not, and the
power fails. On the next boot the filesystem finds an entry that claims an
extent the bitmap says is free, or a bitmap bit with no owner. The previous
milestone already rolled back in-memory metadata when a single persist call
reported an error, but that only protects a running kernel. A real crash can
stop between any two 512-byte sector writes, and a multi-sector rewrite of the
entry table and bitmap is never atomic on its own.

How can a filesystem update several sectors and still guarantee that after a
crash it has either the old state or the new state, never a half-written mix?
This milestone adds a fixed **redo write-ahead journal** to KATFS2. Every
mutating transaction writes its replacement sectors into the journal first,
commits them with a checksummed header and flushes, then copies the payload to
the real targets. On mount, a committed journal is replayed idempotently before
any metadata validation runs; an uncommitted transaction is ignored because
none of its target writes ever happened.

## The disk grows a journal region

KATFS2 v1 put the superblock in sector 0, entries in 1..8, the bitmap in 9..16,
and gave all remaining sectors to file data. Version 2 reserves the last 256
sectors for the journal (`src/fs2.nim:21`):

```text
sector 0             superblock v2 (80 bytes of fields, reserved tail zero)
sectors 1..8         32 fixed 128-byte path entries
sectors 9..16        data-sector allocation bitmap (8 sectors)
sectors 17..32511    data area: 32495 sectors
sectors 32512..32767 journal: 256 sectors
```

The superblock gains two little-endian `u64` fields at offsets 64 and 72:

```text
64  journalStartSector   = 32512
72  journalSectorCount   = 256
```

`validateSuperblockBytes` (`src/fs2.nim:440`) requires version 2, both journal
fields, and zero reserved bytes from 80 to 512. Extent validation now requires
data extents to end before `Fs2JournalStartSector`, so a corrupt entry cannot
alias journal sectors as file content. Host `tools/boot/katfs2.py` mirrors the
same v2 geometry and rejects dirty or malformed journals before parsing
entries. The smaller data area means the blank disk reports
`freeBlocks=32495` instead of 32751; existing tests and scripts were updated
for the new capacity.

The journal itself is laid out as:

```text
journalStart + 0        commit header (512 bytes)
  +0   magic            "KATJRNL1"
  +8   version u32      1
  +12  entryCount u32   1..192
  +16  checksum u64     FNV-1a over descriptors + payload
  +24  reserved[488]    zero
journalStart + 1..3     up to 192 target-sector u64 descriptors
journalStart + 4..      payload sectors (one per descriptor)
```

Three descriptor sectors hold 192 descriptors, enough for the largest single
transaction: 16 metadata sectors plus up to 128 data sectors for a 64 KiB file.
A journal header whose magic is all zero means "clean"; a header with full
magic is a committed transaction that must be validated and replayed.

## Prepare, commit, checkpoint, clear

Every mutating KATFS2 path already calls `persistMetadata` after changing the
in-memory entry table and bitmap, and data-writing paths write file sectors
before that call. The new transaction layer sits underneath those paths:

```text
  txnWriteSector(target, bytes)
       │  append target to txnTargets (or coalesce if already present)
       │  write bytes to journal payload slot
       ▼
  persistMetadata()
       │  txnWriteSector(entry sectors 1..8)
       │  txnWriteSector(bitmap sectors 9..16)
       ▼
  commitJournalTxn()
       1. write 3 descriptor sectors
       2. compute FNV-1a checksum over targets + payload
       3. flush payload and descriptors
       4. write commit header
       5. flush header
       6. checkpoint: copy each payload sector to its target
       7. flush targets
       8. clear commit header
       9. flush header clear
```

`txnWriteSector` (`src/fs2.nim:680`) rejects target 0 (the superblock) and any
target in the journal region. If an operation writes the same target twice,
for example zeroing a newly grown extent and then writing file data into the
same sector, the second write replaces the existing payload slot instead of
consuming a second descriptor. That keeps the journal compact and means the
checkpoint always copies the final image of each sector once.

There is a subtlety that the first implementation missed: once writes go to
the journal instead of their targets, a later read in the same transaction
must see the staged data. Growing an extent writes zero sectors to the journal;
then `zeroFileRange` or the file write reads the target sector to modify part
of it. Reading the stale target disk sector and writing it back would lose the
zero fill and corrupt sparse gaps. `txnReadSector` (`src/fs2.nim:706`) checks
the active transaction first and reads the payload slot when a target is
already staged, otherwise falls back to the real disk. That is the transaction
equivalent of a tiny write buffer, without keeping 74 KiB of sector data in
kernel RAM.

`commitJournalTxn` (`src/fs2.nim:735`) is the only place that writes the
commit header. The ordering is what makes crashes recoverable:

- crash before the header is written (or during a partial header write): the
  targets were never touched, so the old filesystem is intact and recovery can
  ignore/clear the header;
- crash after the header flush but before or during checkpoint: the header and
  checksum describe a complete payload, so mount replays every target sector;
- crash after checkpoint but before clearing the header: replaying the same
  payload again writes the same bytes, so recovery is idempotent.

If a post-commit checkpoint write fails in a running kernel, KATFS2 sets
`mountedValue = false` and returns an error rather than continuing with memory
and disk disagreeing; the next mount replays the committed journal. Pre-commit
failures abort the in-memory transaction and leave the header zero.

The checksum is a simple FNV-1a 64-bit hash (`src/fs2.nim:720`) over each
descriptor's 8 little-endian bytes followed by its 512 payload bytes. It is not
a cryptographic integrity check; it catches torn descriptors/payload or a
mismatched header count cheaply. Host `katfs2.py` recomputes the same hash in
Python.

## Recovering on mount

`fs2Mount` (`src/fs2.nim:927`) now calls `recoverJournal` after validating the
superblock and before loading the entry table and bitmap. That order matters:
recovery may rewrite entries and bitmap sectors, so validation must see the
post-replay state.

`recoverJournal` (`src/fs2.nim:832`) handles three cases:

1. **Header all zero** — clean mount, nothing to do.
2. **Nonzero header without full `KATJRNL1` magic** — torn or uncommitted
   header; clear it and flush, keeping the old target state.
3. **Full magic** — validate version, entry count, zero reserved tail,
   descriptor target range (`1 <= target < journalStart`), uniqueness, and
   checksum. If any check fails, return `f2BadJournal` and fail closed rather
   than mount a possibly inconsistent filesystem. If valid, copy each payload
   sector to its target, flush, clear the header, flush, and increment
   `journalReplays` and `journalRecoveredSectors`.

Test-only `fs2SetCrashInjection` (`src/fs2.nim:826`) adds three deterministic
crash points: before the commit header write, after the commit header flush,
and after writing N checkpoint sectors. When triggered, the commit returns an
I/O error and leaves the disk in the state a real crash would leave. The test
halts immediately without any further disk writes, and the next boot recovers.

## The four-boot crash test

`src/journaltest.nim` and `tools/boot/test-journal.sh` boot one binary four
times on the same disposable disk. The test uses marker files `/j/p1`,
`/j/p2`, `/j/p3` written by normal committed transactions to detect which
phase it is in:

```text
boot 1  blank disk
        create /j, p1, seed, crashfile; write+verify+unlink a 1500-byte
        multi-sector file; verify journal commits and clean header;
        arm cpBeforeCommit and overwrite crashfile with "new\n"; halt.

boot 2  mount sees zero header: replays=0, recovered=0, journal clean.
        verify seed and crashfile still contain old content, /j/large gone;
        create p2 and afterbase ("base\n"); arm cpAfterCommit and overwrite
        afterbase with "after\n"; halt.

boot 3  mount sees committed header: replays=1, recovered=17.
        verify afterbase is "after\n"; create p3 and midbase ("base\n");
        arm cpMidCheckpoint(1) and overwrite midbase with "mid!\n"; halt.

boot 4  mount replays committed mid-checkpoint journal: replays=1, recovered=17.
        verify all seven files' exact content, final accounting (8 live
        entries, 7 used blocks), no leaked descriptors/frames/tasks, clean
        journal; host katfs2.py check validates every hash and v2 geometry.
```

The observed serial output was:

```text
--- boot1
KATANA: BOOT OK
JOURNAL: phase1 commits=10 replays=0
KATANA: JOURNAL PHASE1 OK
--- boot2
KATANA: BOOT OK
JOURNAL: phase2 replays=0 recovered=0
KATANA: JOURNAL PHASE2 OK
--- boot3
KATANA: BOOT OK
JOURNAL: phase3 replays=1 recovered=17
KATANA: JOURNAL PHASE3 OK
--- boot4
KATANA: BOOT OK
JOURNAL: phase4 replays=1 recovered=17 live=8 used=7
KATANA: JOURNAL OK
```

The host checker on the final disk image reported:

```text
KATFS2: check ok files=7 dirs=1 links=0 usedBlocks=7 freeBlocks=32488
```

and matched the SHA-256 of every file, including `j/crashfile` = `"old\n"`
(before-commit crash did not leak), `j/afterbase` = `"after\n"` (after-commit
replay), and `j/midbase` = `"mid!\n"` (mid-checkpoint replay). The scoped test
run was:

```sh
just check
just test-journal
just test-fs2 && just test-namespace && just test-symlink &&
just test-hardlink && just test-perm && just test-exec && just test-shell
```

All passed. `just check` still passes the ELF contract and boot smoke.
`test-fs2` now asserts 35 malformed superblock/metadata cases (including bad
journal geometry) and the new 32493 free-block total for its two persisted
blocks. Namespace, symlink, hardlink, permission, exec, and shell tests all
pass on the v2 image, including their host raw-image checks at
`freeBlocks=32493` (or the appropriate used-block offset for exec).

## What was verified and what was not

Verified under QEMU/OVMF and the host checker:

- KATFS2 v2 superblock/geometry with fixed 256-sector journal, 32495 data
  sectors, extent bounds excluding the journal, and malformed journal geometry
  rejection;
- journal header magic/version/count/reserved/checksum and unique in-range
  descriptor validation;
- transaction staging/coalescing and transaction-local reads across metadata,
  data, symlink, extent-growth, and sparse-gap writes;
- normal journal commits and clean-header invariant, including a 1500-byte
  multi-sector file write and unlink;
- crash before commit: old content survives, zero replays, journal clean;
- crash after commit before checkpoint: mount replays 17 sectors and recovers
  the new content and metadata;
- crash after one checkpoint sector: mount idempotently replays all 17 sectors
  to consistent content/accounting;
- host `katfs2.py` v2 geometry/journal-clean checks and file hashes; all
  scoped regression suites green.

Not implemented or verified:

- no block cache; journaling the superblock or format/version transitions;
- one transaction at a time, no concurrent/background checkpointing, and no
  journal wrapping/log-structured history beyond the fixed 256 sectors;
- crash injection during a torn header write or during mount recovery itself
  was not tested on hardware (the header-write and recovery code paths are
  designed to be idempotent, but only before-commit, after-commit, and
  mid-checkpoint crashes are exercised);
- data sectors outside a transaction are not individually checksummed; only
  the transaction payload/descriptor checksum is validated;
- no user-visible `fsck`, repair tooling, snapshot, or quota support, and no
  change to KATFS2's fixed path/entry/file-size limits.

## Summary

1. KATFS2 v2 reserves the last 256 sectors as a redo journal and adds
   `journalStartSector`/`journalSectorCount` to the superblock, with host and
   kernel validation of the new geometry.
2. All mutating sector writes stage/coalesce through `txnWriteSector`,
   read back through `txnReadSector`, and commit via `commitJournalTxn` using
   flush-ordered prepare/header/checkpoint/clear phases and an FNV-1a checksum.
3. `recoverJournal` replays committed journals idempotently before metadata
   validation and ignores/clears uncommitted headers; the four-boot
   `journaltest` proves before-commit rollback, after-commit replay, and
   mid-checkpoint recovery on the same disk.

## Things to try

- Run `just test-journal` and compare `JOURNAL: phase3 replays=1 recovered=17`
  with `phase2 replays=0 recovered=0`. Why is the recovered count 17 for a
  one-sector file overwrite?
- Change `cpMidCheckpoint` countdown from `1` to `5` and run the test. Which
  sectors were already checkpointed before the simulated crash, and why does
  replaying them still produce the same final image?
- Remove the `txnReadSector` check and run `just test-fs2`. Which sparse-file
  assertion fails, and what stale bytes leak into the new sector?
- Change the journal header write to happen before the payload flush. What
  crash window does that open, and which checksum/validation would catch it?
- Make `fs2SetCrashInjection` trigger during the header write itself (for
  example after writing half the header sector). Should mount treat that as
  uncommitted or bad journal? What invariant must hold for your answer to be
  safe?
