# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone: rename and rmdir (namespace mutation)

Learning goal: understand how renaming and removing directory entries changes
the namespace without changing the identity of open files. Katana stores a flat
path table in KATFS2, so these operations must validate canonical paths and
parents, atomically replace/remove entries with rollback on metadata-write
failure, rewrite descendant paths when a directory moves, update per-task
working directories, and keep open descriptors and unlinked-file lifetimes
intact.

Checkpoints:

1. Add KATFS2 metadata operations: `fs2RenamePath` (source must be a live
   writable file/directory; canonical target path and length checks; file
   replaces file atomically, directory replaces an empty non-open directory,
   wrong-kind/nonempty/self-subtree/busy errors; rewrite all descendant paths
   with max-length checks; snapshot and restore entries/bitmap on persist
   failure), `fs2RemoveDirEntry` (empty and no-open-descriptor checks, free
   directory entry), and audit counters `renames`/`rmdirs`. Keep open handles
   referencing the same entry index valid across source renames and atomic
   destination replacement; destination unlink preserves the existing
   `KindUnlinked` lifetime for open files.
2. Add VFS/task operations: `fsRenameForTask`, `fsRmdirForTask` with normalized
   old/new paths, readonly archive refusal, missing/non-directory errors, cwd
   rewrite for tasks inside a renamed directory (reject if the new cwd would
   exceed the path bound), and rmdir refusal for busied/open/cwd directories.
   Extend `FsError`/`Fs2Error` and errno mapping for `ENOTEMPTY` (-39),
   `EBUSY` (-16), and `ENAMETOOLONG` (-36).
3. Add syscalls `SYS_RENAME = 34` and `SYS_RMDIR = 35` with fault-safe path
   copies, audit counters `renames`/`rmdirs`, and `EFAULT` handling. Add shell
   builtins `mv <src> <dst>` and `rmdir <dir>` with error reporting and updated
   `help`.
4. Add `src/nametest.nim`, `tools/fixtures/nameprobe.c`,
   `tools/boot/test-namespace.sh`, and `just test-namespace`: kernel model
   tests for rename/rmdir/replacement/subtree/cwd/error/audit paths, a ring-3
   probe over the new syscalls, shell `mv`/`rmdir` coverage, and a two-boot
   persistence check on the same disposable KATFS2 disk.
5. Update `docs/phase0-contract.md`, write
   `docs/tutorial/39-rename-and-rmdir.md` from observed serial output and
   binary/host disk checks, run `just check && just test-namespace`, scoped
   `just test-fs2 && just test-fs && just test-shell` (and `just test-all`
   before landing), commit, merge, push, and clean up.
6. Reset this section to `## Next milestone — not yet specified` when done.

Reproducible commands:

```sh
just check
just test-namespace
just test-fs2 && just test-fs && just test-shell
```

Acceptance criterion: `KATANA: NAMESPACE OK` appears once on COM1 after the
positive two-boot test, with rename/rmdir audit counts advancing, old paths
gone, new paths readable with preserved bytes, open-handle replacement and
directory-subtree cases passing, error errnos matching, no leaked frames/tasks/
descriptors, host KATFS2 metadata check passing, and `just check`/scoped suites
green. `just check`/ELF checks unchanged.

Out of scope: hard links, symlinks/readlink, permissions/ownership/timestamps,
cross-layer rename from read-only initramfs into KATFS2, `renameat`/dirfd
paths, recursive `rm -r`, asynchronous `SIGCHLD`, crash/journal recovery on
torn metadata writes, and open unlinked-directory semantics (rmdir on an open
directory returns EBUSY).

## Later

### Other later work

- XSAVE/AVX state, and SMP-safe descriptor/task/filesystem locking.
- Symlink/hard-link support, permissions/ownership/timestamps, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
