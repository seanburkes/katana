# 41. Hard Links and Link Counts

Ask a Unix user what a file is and they will often point at its name. That
picture breaks the moment two names have to mean the same bytes. If you copy
the bytes, a write through one name is invisible through the other. If you
store a path in one name, moving the other name breaks it, and deleting the
original destroys the file while a perfectly good name still exists.

The object that actually owns bytes has to be separate from the names in the
directory tree. In a classic filesystem the owner is an inode, directory
entries are `(name, inode)` pairs, and the inode carries a **link count**: the
number of directory entries that still point at it. `link()` adds a directory
entry, `unlink()` removes one and decrements the count, and the inode's data
blocks are freed only when the count reaches zero *and* no open descriptor
still refers to the inode.

Katana's KATFS2 is deliberately flat: a fixed table of 32 slots, each with a
canonical path, a kind, and a contiguous data extent. There is no separate
inode table to point at. So the question for this milestone is: how do we add
shared file identity to a flat path table without throwing away the fixed-size,
single-persist design that made the earlier filesystem milestones easy to
verify?

## Two kinds of slot, one data owner

The answer is to let one slot be the data owner and make additional slots
aliases. `src/fs2.nim` adds:

- `KindHardlink = 5` for an alias path entry.
- `EntLinkCountOffset = 72`: a `u32` link count on a canonical `KindFile` or
  `KindUnlinked` entry.
- `EntLinkTargetOffset = 76`: a `u32` canonical slot index on a
  `KindHardlink` entry.
- The remaining 48 reserved bytes stay zero, so metadata validation still
  rejects garbage in unused fields.

Picture the entries after `link("/h/a.txt", "/h/b.txt")`:

```text
slot 1 (canonical)                    slot 2 (alias)
+------------------------------+      +------------------------------+
| kind        = KindFile (1)   |      | kind        = KindHardlink(5)|
| path        = "h/a.txt"      |      | path        = "h/b.txt"      |
| size        = 4              |      | size        = 0              |
| extentStart = 19             |      | extentStart = 0              |
| extentSectors = 1            |      | extentSectors = 0            |
| linkCount   = 2              |<-----| linkTarget  = 1              |
+------------------------------+      +------------------------------+
```

The alias owns no extent. It is not a second copy with a duplicated bitmap
bit; it is a directory path that resolves to slot 1 through `fs2DataIndex`
(`src/fs2.nim:589`). That function follows one `KindHardlink` hop and returns
the owning `KindFile` or `KindUnlinked` slot. Read, write, truncate, retain,
and release all go through that index, so every alias sees the same size and
extent changes with no synchronization step between names.

Validation has to prove the same thing from raw bytes. `validateMetadataBytes`
(`src/fs2.nim:349`) checks that:

- a `KindHardlink` has zero size/extent/linkCount and a target slot in range;
- the target is a `KindFile` or `KindUnlinked` slot, never another alias,
  directory, symlink, or free slot;
- every canonical `KindFile`/`KindUnlinked` has `linkCount` equal to its own
  path (if it is a live `KindFile`) plus the number of aliases pointing at it;
- `KindUnlinked` entries have no path and a positive link count, which is both
  the persisted "original name is gone, aliases remain" shape and the
  in-memory tombstone forbidden from surviving a crash with zero links.

The host-side `tools/boot/katfs2.py` performs the same invariants independently
of the Nim kernel, so a passing boot test cannot hide a format bug that the
kernel would silently accept.

## Removing a name is not removing a file

There are two counters in play, and confusing them is the classic hard-link bug.

First is the on-disk `linkCount`. It counts **paths** that still name the data.
Second is the in-memory `refs[]` array in `src/fs2.nim`. It counts **open
descriptors** that hold the data slot. They are independent:

```text
linkCount = 2, refs = 0     two names, no open files
linkCount = 1, refs = 1     one name plus an open descriptor
linkCount = 0, refs = 1     no names, descriptor keeps the bytes alive
linkCount = 0, refs = 0     free the extent and zero the slot
```

Unlink follows one path with `removePathEntryInMemory`
(`src/fs2.nim:984`). If the removed path is an alias, it decrements the
canonical `linkCount`, zeroes the alias slot, and frees the canonical extent
only if both counters are now zero. If the removed path is the canonical name
itself, the slot cannot disappear while aliases exist; it becomes
`KindUnlinked`, loses its path, and keeps its extent and remaining link count.
If aliases are gone but an open descriptor remains, it becomes the familiar
`KindUnlinked` tombstone with `linkCount = 0`, and `fs2ReleaseEntry`
(`src/fs2.nim:1271`) frees the extent when the last descriptor closes.

This is why opening an alias canonicalizes the descriptor node. In
`src/fs.nim:1110`, `fsOpenForTask` calls `fs2DataIndex` and stores the canonical
writable node in the open description. If it stored the alias slot instead,
unlinking the alias path would zero the slot while the descriptor still pointed
at it, and closing the descriptor would not know which data slot to release.
The canonical slot stays allocated until the last reference is gone, even when
it no longer has a path of its own.

The same rule applies when the kernel remounts. A persisted alias pointing at a
`KindUnlinked` canonical entry is valid as long as the link count matches; it
means the original name was removed while a hard link remained. `hardlinktest`
deliberately leaves exactly that state on disk between boots.

## Rename and mutation through aliases

Rename is mostly path rewriting, so aliases need only a few extra cases in
`fs2RenamePath` (`src/fs2.nim:1048`):

- Renaming two names that resolve to the same canonical slot is a no-op. POSIX
  expects both names to survive; removing the destination first would destroy
  one of the links for no reason.
- Renaming an alias moves only its path field; the canonical slot and link
  count do not change.
- Renaming a canonical name moves its path field; aliases keep pointing at the
  same slot index.
- Replacing a destination alias calls the same path-removal helper as unlink,
  decrementing the replaced canonical's count and freeing it if appropriate.
- Moving a directory rewrites all descendant path records, including alias
  records, just as it already did for symlinks.

Creation is split between the filesystem and the VFS.
`fs2CreateHardlink` (`src/fs2.nim:938`) receives a resolved source slot, checks
that it is a live file or alias, finds a free slot, writes the alias record,
increments the canonical link count, and persists the entry table and bitmap
once. Rollback restores the saved metadata if the persist fails.

`fsLinkForTask` (`src/fs.nim:1615`) supplies the naming semantics. It resolves
the source with final symlink following, so `link("/h/sym", ...)` follows a
symlink to its regular file target. It resolves the destination without
following its final component, so an existing symlink destination is `EEXIST`
rather than being followed. Directories and the root return `EPERM`, archive
sources are read-only, missing parents return `ENOENT`, and canonical path
overflow returns `ENAMETOOLONG`. The `links` audit counter counts only
successful `link` syscalls.

The ring-3 interface is `SYS_LINK` = 39 (`src/usermode.nim:74`). Its handler
copies both user paths with the fault-safe helpers, calls `fsLinkForTask`, and
returns the negative errno mapping. `tools/fixtures/init.c` extends the shell's
`ln` builtin to accept `ln <src> <dst>` for hard links while preserving
`ln -s <target> <link>` for symbolic links.

## What the test actually checks

`src/hardlinktest.nim` runs in two boots on the same disposable KATFS2 disk.
On the first boot it:

1. Fills the 32-entry table with 30 directories plus a source file and proves
   `link` returns `ENOSPC` without changing the link audit count.
2. Creates `/h/a.txt` and a hard link `/h/b.txt`, checks link counts and audit
   deltas, writes/truncates through alternating names, and verifies directory
   listings report dirent kind 1 (regular file) for both.
3. Adds a third link, checks same-file rename is a no-op, renames aliases and
   the canonical name, unlinks the canonical name while an alias and an open
   descriptor survive, and verifies the data block is freed only after the last
   path and last descriptor are gone.
4. Unlinks the canonical name while the alias is open, appends through the
   descriptor, and checks the alias sees the new bytes.
5. Replaces an alias by rename, rewrites a directory containing aliases, and
   links from a symlink source.
6. Exercises the full error matrix: missing source/parent, root/directory
   source, archive source, same path/existing destination, file parent,
   dangling symlink source, symlink destination, oversized destination, and
   both EFAULT path arguments.
7. Runs `/bin/hardlinkprobe`, a ring-3 fixture that repeats the core syscall
   behavior and checks three successful `links` and two `EFAULT` copies in the
   user audit.
8. Leaves `/persist/file.txt` plus `/persist/hard` and a second pair where the
   canonical `/persist/gone.txt` was unlinked after creating
   `/persist/gonehard`.

The second boot remounts the disk and checks both persisted shapes, creates a
new alias to the unlinked canonical entry, renames an alias and back, removes
the temporary alias, and leaves four live path entries using two data blocks.

Observed command output:

```sh
$ just test-hardlink
  ok    hardlink model + ring-3 probe + boot2 persistence + host KATFS2 checks (build/serial-hardlink-1.bin, build/serial-hardlink-2.bin)
hardlink: all variants passed
```

The serial captures contain:

```text
KATANA: BOOT OK
HARDLINKPROBE: ok
HARDLINK: phase1 links=11 live=4 blocks=2
KATANA: HARDLINK PHASE1 OK
```

and on the remount boot:

```text
KATANA: BOOT OK
HARDLINK: phase2 links=1 live=4 blocks=2
KATANA: HARDLINK OK
```

The second boot's `links=1` is expected: `hardlinkCountValue` resets when the
filesystem is mounted again, and the phase2 test creates one new alias. The
host-side disk check asserts:

```text
KATFS2: check ok files=3 dirs=1 links=0 usedBlocks=2 freeBlocks=32749
```

Here `files=3` counts regular file path entries, including the two
`KindHardlink` aliases; the unlinked canonical data owner is not a path and is
validated through its aliases and link counts instead.

The scoped regression run also passed:

```sh
just test-fs2 && just test-namespace && just test-symlink && \
  just test-fs && just test-shell && just test-exec
```

The shell test now performs `ln moved.txt hard.txt`, cats the hard link after
removing the original name, and verifies the `links`/`unlinks` audit counters.
`just check` passes with the expanded 25-entry initramfs (including
`/bin/hardlinkprobe`).

## What was verified and what was not

Verified under QEMU/OVMF and host-side KATFS2 parsing:

- canonical `KindFile`/`KindUnlinked` link-count fields, `KindHardlink` alias
  records, target validation, and host-side invariant checks;
- shared reads, writes, truncation, seek, stat, lstat, and directory listings
  through multiple paths;
- unlink/rename ordering, same-file rename no-op, directory rewrite with alias
  children, symlink-source following, capacity `ENOSPC`, and the errno/EFAULT
  matrix;
- last-path and last-descriptor free timing, in-memory refcount behavior, no
  leaked frames/descriptors, stack canaries, and two-boot persistence including
  a canonical `KindUnlinked` data owner with a live alias;
- ring-3 `SYS_LINK`, shell `ln`, audit deltas, and the affected fs2/namespace/
  symlink/fs/shell/exec suites plus `just check`.

Not implemented or verified:

- no permissions, ownership, timestamps, or new stat field for link count;
- no hard links to directories, no `linkat`/`renameat` dirfd variants, and no
  hard links across the read-only initramfs overlay;
- link counts are capped by the fixed 32-entry table, and link metadata is
  still a single non-journaled metadata persist (torn writes are not
  crash-recovered);
- concurrent path/unlink/rename races are outside the single-CPU, interrupts-
  masked syscall model.

## Summary

1. KATFS2 represents hard links as `KindHardlink` alias path slots pointing at
   one canonical `KindFile`/`KindUnlinked` data slot; link counts live in the
   reserved record bytes and are checked by both kernel metadata validation and
   `tools/boot/katfs2.py`.
2. `fs2DataIndex` routes data operations and opened descriptors to the
   canonical slot, while unlink/rename/link update path records and link
   counts atomically with metadata rollback; data is freed only when both path
   count and descriptor refs reach zero.
3. `fsLinkForTask` and `SYS_LINK` add the naming and errno contract, the shell
   `ln` builtin supports both link kinds, and `src/hardlinktest.nim` +
   `/bin/hardlinkprobe` + `just test-hardlink` verify model, ring-3, host, and
   two-boot persistence behavior.

## Things to try

- Create `/f`, then `link /f /g`. Open `/g`, unlink `/f`, write through the
  descriptor, and unlink `/g` before closing. Which slot is still allocated,
  and what changes in `fs2Audit().usedBlocks` at each step?
- Make `/a -> /target`, hard-link `/a` to `/b`, then remove `/target`. Why does
  `/b` still open, and which slot does `fs2DataIndex` return for `/b`?
- Create two aliases `/x` and `/y` to the same file, then rename `/x` to `/y`.
  Which branch in `fs2RenamePath` returns early, and what would happen to the
  link count if it did not?
- Fill the entry table with 30 directories and a file, then try to link the
  file. Trace the free-slot scan in `fs2CreateHardlink`; why does the audit
  counter not advance on `ENOSPC`?
- Truncate a file through one alias while another alias is open. Which fields
  in the canonical entry change, and why does the open descriptor see the new
  size without re-reading any alias record?
