# 39 — Rename and Rmdir: Moving Names Without Moving Files

## The crux

On a real filesystem, `mv a.txt b.txt` feels almost too simple: the file's
bytes do not move, only its name changes. But what does that promise mean when
another process already has `a.txt` open? And what happens when the destination
`b.txt` already exists and is open? And if a directory is renamed, how do all
the children below it get new names without briefly disappearing?

Katana's KATFS2 keeps every name in a fixed flat table of path entries. There
are no inodes and no separate directory blocks; an open file descriptor points
directly at an entry-table index, and unlink leaves a `KindUnlinked` tombstone
behind while references remain. That makes rename look deceptively like
"rewrite a string" — and it is, until replacement, directory subtrees, open
handles, and per-task working directories enter the picture. The milestone is
about making that string rewrite behave like a real namespace operation:
atomic in memory, type-safe, bounded, and invisible to readers that already
hold the old name open.

## What a name is in Katana

In `src/fs2.nim`, each of the 32 KATFS2 entries is a 128-byte record with a
kind (`Free`, `File`, `Dir`, `Unlinked`), `pathLen`, `size`, contiguous extent
start/count, and a 40-byte path field. The path is canonical relative to the
root with no leading slash: `/a/sub/deep.txt` is stored as `a/sub/deep.txt`.
Entries are looked up by exact linear scan in `fs2FindPath`.

The VFS in `src/fs.nim` overlays these writable entries on the read-only
initramfs archive. Open descriptors (`OpenDescription.node`) store either an
archive index or a negative `writableNode(index)` handle, so an open file
identifies the KATFS2 entry slot, not the name in its path field. When a file
is unlinked while open, the slot becomes `KindUnlinked` with an empty path;
the descriptor still reads and writes the same extent until the last close
`fs2ReleaseEntry` frees it.

That gives us the invariant rename has to protect:

```text
name(s) in path table  --->  entry slot (identity)  --->  extent (bytes)
                                    ^
open descriptor --------------------+
```

Renaming a file changes the left arrow only. Replacing an existing destination
makes the destination slot unreachable by name without invalidating descriptors
that already point at it.

## Rename: validate first, then commit one table rewrite

The entry point is `src/fs.nim:fsRenameForTask` (line 1494). It starts by
normalizing both user paths relative to the caller's cwd with
`normalizeForTask`, rejecting `/` as either endpoint, resolving the source, and
refusing any source that is not in the writable overlay. Moving a read-only
initramfs file returns `EROFS`; it does not copy the file into KATFS2.

The destination is then resolved in the overlay. If it names another writable
entry, the parent directory of the destination is checked with
`checkParentDir` (missing parent → `ENOENT`, file parent → `ENOTDIR`). If a
source directory has any task cwd equal to it or underneath it,
`checkCwdRename` verifies in advance that every affected cwd string still fits
in the 39-byte normalized path bound; failure returns `ENAMETOOLONG` before any
entry changes.

The actual metadata transaction is `src/fs2.nim:fs2RenamePath` (line 835).
Its rule table is deliberately small:

| Source | Destination | Result |
| :--- | :--- | :--- |
| file | absent | rename source slot |
| file | file | atomically replace destination (tombstone if open, else free extent) |
| file | directory | `EISDIR` |
| directory | absent | rename source and every descendant path |
| directory | empty, non-open directory | replace destination directory entry |
| directory | non-empty directory | `ENOTEMPTY` |
| directory | file | `ENOTDIR` |
| directory | inside itself (`a` → `a/b`) | `EINVAL` |
| directory | existing open directory | `EBUSY` |

Before touching anything, `fs2RenamePath` checks canonical source/target paths,
rejects renaming a directory under its own prefix, and for directory moves
walks every descendant (`entryPathUnderDir`) to verify that the rewritten path
fits and does not collide with an entry outside the moved subtree. The
collision pass is tiny because `Fs2MaxEntries` is 32; it is simpler and safer
than assuming the parent check made collisions impossible.

The commit itself is staged in memory with a rollback copy:

```text
backupMetadataState()
    entryBuf   -> txnEntryBackup
    bitmapBuf  -> txnBitmapBackup
    used/free counters -> saved

if destination exists:
    file  -> unlinkFileEntryInMemory(destIdx)  # tombstone or free extent
    dir   -> zeroEntry(destIdx)

rewrite source entry path
for every descendant of source directory:
    rewrite path = newPath + oldSuffix

persistMetadata()          # entries + bitmap + flush
if failure:
    restoreMetadataState() # memory rolls back; disk writes are not journaled
else:
    renameCountValue += 1
```

This is why a single metadata persist is enough for a directory rename even
though many entries change. It also explains the difference between memory
atomicity and crash durability: if `persistMetadata` reports an I/O error, the
in-memory state is restored, but a torn multi-sector write on real hardware is
not repaired by this slice. There is no journal here — that is explicit
out-of-scope work.

Walking the directory move visually:

```text
before:                         after rename /a -> /a_moved:
  a          (dir)               a_moved    (dir)
  a/sub      (dir)               a_moved/sub (dir)
  a/sub/deep (file)              a_moved/sub/deep (file)
  b/old.txt  (file)              b/old.txt  (file, replaced below)
```

No intermediate state is exposed to the dispatcher because maskable interrupts
stay clear through the syscall handler and the table is only observed after the
single `persistMetadata` succeeds.

## Open-handle replacement and cwd updates

The subtle test is not moving a file nobody has open. It is replacing an open
destination. Suppose `/b/old.txt` is open in one task and `/a/live.txt` is
renamed onto it:

```text
before:
  /a/live.txt -> entry 3 ("one")   open fd A -> entry 3
  /b/old.txt  -> entry 5 ("old")   open fd B -> entry 5

after rename("/a/live.txt", "/b/old.txt"):
  /b/old.txt  -> entry 3 ("one")   open fd A -> entry 3
  (no path)   -> entry 5 KindUnlinked ("old")   open fd B -> entry 5
```

The source entry keeps its slot, so fd A continues reading `"one"` after the
rename. The destination entry is not zeroed because fd B still references it;
`unlinkFileEntryInMemory` turns it into a `KindUnlinked` tombstone with an empty
path. When fd B closes, `fs2ReleaseEntry` frees its extent. Existing code from
the unlink milestone already handled that lifetime; rename reuses it instead of
inventing a second rule.

Directory renames also have a user-visible path outside the filesystem table:
each task has its own canonical cwd in `cwdPaths[task]` (`src/fs.nim`).
`applyCwdRename` (line 1468) walks all task slots and rewrites any cwd equal to
the old directory or starting with `oldPath + "/"`. If the old cwd was
`/a/sub` and `/a` moves to `/a_moved`, the task's cwd becomes `/a_moved/sub`,
and relative lookup `deep.txt` still resolves. The preflight length check uses
the same 39-character bound as KATFS2, so a rename that would overflow a task's
cwd is rejected with `ENAMETOOLONG`.

## Rmdir: empty means empty, and nobody can be standing inside it

`src/fs.nim:fsRmdirForTask` (line 1547) normalizes and resolves the path, then
distinguishes read-only directories from files. `rmdir` on an initramfs
directory (`/data`) returns `EROFS`; on an initramfs file (`/data/hello.txt`)
it returns `ENOTDIR`; on a writable file it also returns `ENOTDIR`; on `/` it
returns `EINVAL`.

For a writable directory, two independent questions must both answer "no":

1. Is the directory empty? `fs2RemoveDirEntry` (line 942) scans live entries
   for any descendant with the directory's path prefix and returns
   `ENOTEMPTY`.
2. Does anyone still reference it? Open directory descriptors increment the
   same `refs[index]` counter used for files; nonzero returns `EBUSY`. A task
   cwd equal to or below the directory also returns `EBUSY` from the VFS
   before reaching KATFS2, because cwd paths are string state separate from
   descriptor references.

If both pass, the 128-byte directory entry is zeroed, persisted once, and
restored from a one-entry backup only if the persist fails. There is no
open-unlinked-directory tombstone in this milestone: leaving an open directory
busy is simpler and avoids needing a directory entry index with no path to
serve `getdents`.

## User interface and syscalls

`src/usermode.nim` adds two syscalls beside the existing `SYS_MKDIR`/`SYS_UNLINK`:

- `SYS_RENAME` (34): `rename(oldpath, newpath)` using `rdi`/`rsi`.
- `SYS_RMDIR` (35): `rmdir(path)` using `rdi`.

Both paths are copied with the fault-safe `copyPathFromUser` helper. A pointer
inside the user arena that is not mapped produces `uaFault` → `-EFAULT`
(and increments `badUserCopies`); a pointer outside the arena is rejected as
`uaInvalidRange` → `-EINVAL`, matching the existing path syscalls. Successful
calls bump `UserAudit.renames` / `rmdirs`, failures bump `fsErrors`, and errno
mapping adds `ENOTEMPTY` (-39), `EBUSY` (-16), and the existing
`ENAMETOOLONG` (-36).

The shell fixture (`tools/fixtures/init.c:741`, `:750`) adds:

- `mv <src> <dst>` → `SYS_RENAME`
- `rmdir <dir>` → `SYS_RMDIR`

and updates `help`. The existing `rm` remains `SYS_UNLINK`, so `rm work`
still reports `EISDIR` while `rmdir work` removes an empty directory. The
interactive shell test now exercises `mv hello.txt moved.txt`, reads the moved
file, creates and removes an empty directory with `rmdir`, and still checks
the error transcript and audit summary.

## Verification

The reproducible contract for this milestone is:

```sh
just check && just test-namespace
```

`src/nametest.nim` boots twice on the same disposable KATFS2 data disk (the
script builds once, then runs QEMU twice). Boot 1 runs the kernel/VFS model:
file rename, open handle across rename, atomic replacement with an open old
destination, directory subtree rename, cwd rewrite (`/a/sub` → `/a_moved/sub`),
the full error matrix, descendant-path length rejection, rmdir emptiness/open/
cwd/root/archive errors, audit counter deltas, and cleanup. It then runs
`/bin/nameprobe` through `SYS_RENAME`/`SYS_RMDIR`, including two unmapped-user-
pointer `EFAULT` calls. Finally it leaves only the persisted fixtures:

```text
NAMESPACE: phase1 renames=9 rmdirs=11 live=5
```

Boot 2 remounts the same disk, verifies `persist/new.txt` and
`pdir_new/sub/keep.txt` contents, confirms `persist/old.txt`, `pdir_old`, and
`gone` are absent, renames the persisted file away and back after remount, and
removes a new empty directory:

```text
KATANA: BOOT OK
NAMEPROBE: ok
NAMESPACE: phase1 renames=9 rmdirs=11 live=5
KATANA: NAMESPACE PHASE1 OK
```

```text
KATANA: BOOT OK
NAMESPACE: phase2 renames=2 rmdirs=1 live=5
KATANA: NAMESPACE OK
```

The test script then runs the host-side KATFS2 parser on the raw disk before
cleanup. It confirms metadata validity and exact persisted contents:

```text
KATFS2: check ok files=2 dirs=3 links=0 usedBlocks=2 freeBlocks=32749
persisted
nested
```

The host check looks for `persist/new.txt` (SHA-256 of `persisted`) and
`pdir_new/sub/keep.txt` (SHA-256 of `nested`); the old names are not accepted
as substitutes. The final image still has the correct two data blocks and
five live KATFS2 entries (two files plus `/persist`, `/pdir_new`, and
`/pdir_new/sub`).

Binary checks confirm the new code is linked as expected (addresses from the
test build):

```text
$ nm build/kernel.elf | grep -E 'fs2RenamePath|fs2RemoveDirEntry|fsRenameForTask|fsRmdirForTask'
ffffffff80026bf0 t fs2RenamePath__fs2_u1010
ffffffff80027400 t fs2RemoveDirEntry__fs2_u1135
ffffffff80031310 t fsRenameForTask__fs_u1568
ffffffff800315f0 t fsRmdirForTask__fs_u1630
```

The scoped regressions also pass after the initramfs gained `/bin/nameprobe`
(now 23 entries) and the shell test gained `mv`/`rmdir` coverage:

```sh
just test-fs2 && just test-fs && just test-shell
```

```text
fs2: all variants passed
fs: all variants passed
shell: all variants passed
```

## What was verified and what was not

Verified under QEMU/OVMF and host-side KATFS2 parsing:

- file rename with an open handle, database-style replacement of an open
  destination with tombstone lifetime, directory subtree rewrite, and cwd
  rewrite in the kernel model;
- `SYS_RENAME`/`SYS_RMDIR` through the ring-3 `nameprobe` fixture including
  all modeled errnos and `EFAULT` path copies, plus audit counter deltas and
  no leaked frames/tasks/descriptors;
- persistence of renamed files, renamed directories with children, removed
  empty directories, and post-remount rename/rmdir on the same disk image;
- host raw-image metadata/content check and shell `mv`/`rmdir` transcript;
- existing `fs2`, read-only initramfs `fs`, and shell suites still pass.

Not implemented or verified:

- no hard links or symlinks/readlink; every path entry still owns its extent;
- no permissions, ownership, timestamps, or `renameat`/dirfd variants;
- no cross-layer rename from the read-only initramfs into KATFS2 (returns
  `EROFS`);
- no recursive `rm -r`; `rmdir` rejects non-empty directories rather than
  deleting them;
- no open-unlinked-directory semantics (`rmdir` returns `EBUSY` while a
  directory descriptor is open);
- no journal or crash-recovery guarantee for a torn multi-sector metadata
  write; rollback is in-memory only on a reported `persistMetadata` failure;
- no `SIGCHLD`/notification behavior changes (`rename`/`rmdir` affect only the
  calling task's namespace and audit counters).

## Summary

1. `src/fs2.nim` adds `fs2RenamePath` and `fs2RemoveDirEntry`: canonical-path
   and type checks, empty/non-open directory rules, descendant rewriting with
   length/collision preflight, and a single-persist transaction with an
   in-memory entries/bitmap/counter rollback snapshot.
2. `src/fs.nim` adds normalized `fsRenameForTask`/`fsRmdirForTask`, archive
   read-only refusal, cwd rewrite with length bounds, cwd/open-directory busy
   checks, and `ENOTEMPTY`/`EBUSY`/`ENAMETOOLONG` mappings.
3. `SYS_RENAME`/`SYS_RMDIR` (34/35), user audit counters, `mv`/`rmdir` shell
   builtins, `/bin/nameprobe`, and the two-boot `src/nametest.nim` +
   `just test-namespace` cover the model, ring-3, persistence, and host-disk
   contract.

## Things to try

- Open `/b/old.txt`, rename `/a/live.txt` over it, and read both descriptors.
  Which bytes appear through each fd, and at what point does the old extent's
  block get freed?
- Rename a directory containing a child whose target path exceeds 39 bytes.
  Which check rejects it, and why must that check happen before the rollback
  snapshot is taken?
- Change `checkCwdRename` to allow an overflow by truncating the task cwd.
  What relative lookup breaks, and which invariant from the vfs milestone did
  you just violate?
- Remove the `refs[index] > 0` check from `fs2RemoveDirEntry`. What happens to
  an already-open directory descriptor after its entry is zeroed and a new
  directory reuses the same slot index?
- Make a rename replace a non-empty destination directory by moving its
  children. Which flat-table entries need rewriting, and can you keep the
  single-persist rollback guarantee?
