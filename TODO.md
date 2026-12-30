# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone: hard links and link counts

Learning goal: understand how two independent directory paths can name one file
identity, why link removal must count references instead of moving bytes, how
persisted link metadata survives remount when the original name is gone, and
how open-descriptor references, aliases, truncation, rename, and unlink share
one data extent without freeing it early.

Checkpoints:

1. Extend KATFS2 metadata with `KindHardlink = 5` alias entries and per-file
   link fields in the reserved record bytes: a `u32` link count on canonical
   file/unlinked-data entries and a `u32` target slot on alias entries, with
   the remaining reserved bytes zero. Validate canonical path uniqueness,
   hardlink target kind/index, link-count agreement with path references,
   zero payload metadata on aliases, and persisted `KindUnlinked` canonical
   entries that still have live aliases. Add `fs2DataIndex`,
   `fs2EntryIsHardlink`, `fs2EntryLinkCount`, and `fs2CreateHardlink`, and
   count hardlinks in `Fs2Audit`.
2. Make canonical data operations follow alias entries without duplicating
   extents: read/write/truncate/retain/release resolve to the canonical slot;
   opening an alias stores the canonical descriptor node; stat/dirent/read-at
   see a regular file; unlink decrements the canonical link count, converts or
   frees the canonical data holder only when the last path/last descriptor
   allows it, and rename preserves link identity (renaming two links to the
   same file is a no-op; directory subtree rewrites include alias paths).
3. Add VFS `fsLinkForTask`: resolve the source with final symlink following,
   require a writable regular file, resolve the destination without following
   its final component, reject existing destinations, directories, read-only
   archive sources, missing parents, and path-bound violations with the
   appropriate errnos. Add ring-3 `SYS_LINK = 39` with fault-safe path copies
   and `links` user audit counter; extend the shell `ln` builtin with hard-link
   mode (`ln <src> <dst>`) while keeping `ln -s <target> <link>`.
4. Update host `tools/boot/katfs2.py` to validate link fields, reserved bytes,
   target indices, link counts, and canonical `KindUnlinked` alias owners;
   count hardlink path entries as files without changing the existing summary
   format, and add `--expect-hardlink` and `--expect-link-count` checks.
5. Add `src/hardlinktest.nim`, `tools/fixtures/hardlinkprobe.c`,
   `tools/boot/test-hardlink.sh`, and `just test-hardlink`: kernel model tests
   for alias creation/data sharing/truncation/writes, canonical unlink with
   live aliases, last-path vs last-descriptor free timing, link counts,
   rename/replace/same-file no-op/directory rewrite, error matrix, symlink
   follow, entry-capacity and audit counters, ring-3 probe with EFAULT,
   two-boot persistence including an original name removed behind a live
   alias, and host raw-image validation. Extend the initramfs shell fixture
   and shell test transcript to exercise a hard link surviving original-name
   removal.
6. Update `docs/phase0-contract.md`, write
   `docs/tutorial/41-hard-links-and-link-counts.md` from observed serial,
   host, and binary evidence, run `just check` and the scoped regression
   suites (`just test-hardlink`, `test-fs2`, `test-namespace`, `test-symlink`,
   `test-fs`, `test-shell`, and `test-exec`), then commit, merge, push, and
   clean up.
7. Reset this section to `## Next milestone — not yet specified` when done.

Reproducible commands:

```sh
just check
just test-hardlink
just test-fs2 && just test-namespace && just test-symlink && just test-fs && just test-shell && just test-exec
```

Acceptance criterion: `KATANA: HARDLINK OK` appears once on COM1 after the
positive two-boot test, with hardlink/link audit counts advancing, both names
reading and mutating one extent, canonical-unlinked aliases persisting across
remount, correct free timing at last path/descriptor release, errno/EFAULT
coverage, no leaked frames/tasks/descriptors, host KATFS2 metadata/content
checks passing, and all scoped regression suites green.

Out of scope: permissions/ownership/timestamps, directory hard links,
`linkat`/`renameat` dirfd variants, hard links across the read-only initramfs
overlay, crash/journal recovery for torn metadata writes, block caching, and
link-count exposure in a new stat ABI field.

## Later

### Other later work

- XSAVE/AVX state, and SMP-safe descriptor/task/filesystem locking.
- Permissions/ownership/timestamps, journaling or crash-recovery for KATFS2,
  and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
