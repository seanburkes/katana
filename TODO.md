# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone: symbolic links and bounded path resolution

Learning goal: understand how a filesystem name can point at another path, why
resolution must expand symlinks component by component rather than lexically
collapsing `..`, how relative targets resolve against the symlink's parent,
and how loop bounds and final-component follow/no-follow rules keep open,
stat, unlink, rename, and rmdir semantics distinct.

Checkpoints:

1. Extend KATFS2 with `KindSymlink = 4`: store a non-empty target string of at
   most `Fs2MaxSymlinkBytes = 127` bytes in a one-sector data extent; accept
   symlink entries in metadata validation, path lookup, live-entry listing,
   directory emptiness checks, directory-rename descendant rewrites, rename
   type rules, and unlink/tombstone lifecycle. Add `fs2CreateSymlink`,
   `fs2ReadSymlink`, `fs2EntryIsSymlink`, and symlink audit counting; reject
   writing/truncating symlink entries directly.
2. Replace lexical normalize-then-resolve for VFS paths with a bounded
   component resolver in `src/fs.nim`: start from cwd or root, expand each
   symlink target (relative to symlink parent, absolute resets to root) with
   a maximum depth (8) returning `ELOOP` (-40), cap expanded work bytes,
   enforce canonical path length, handle `.`/`..` after expansion, and let
   each operation choose final follow/no-follow plus missing-final creation
   behavior. Preserve mount-time parent validation.
3. Update VFS operations: `open`/`stat`/`chdir`/exec resolve follow final
   symlinks; `mkdir`/`unlink`/`rename`/`rmdir` do not follow the final
   symlink; `rename` rewrites directory subtree symlinks normally; `chdir`
   records the canonical physical cwd. Add `fsSymlinkForTask`,
   `fsReadlinkForTask`, and `fsLstatForTask`; add `fkSymlink` stat kind 3 and
   symlink dirent kind 3; map errors for `ELOOP`, `EINVAL`, `EFAULT`,
   `ENAMETOOLONG`.
4. Add syscalls `SYS_SYMLINK = 36`, `SYS_READLINK = 37`, `SYS_LSTAT = 38`
   with fault-safe copies, audit counters (`symlinks`, `readlinks`, `lstats`),
   and shell builtins `ln -s <target> <link>` and `readlink <path>` with
   updated `help`. Update host `tools/boot/katfs2.py` to validate/count
   symlink entries and expose a symlink check/cat path as needed.
5. Add `src/linktest.nim`, `tools/fixtures/linkprobe.c`,
   `tools/boot/test-symlink.sh`, and `just test-symlink`: kernel model tests
   for relative/absolute/dangling/intermediate/loop/chained symlinks,
   expansion-sensitive `..`, lstat/stat/readlink, open/read/write/create
   through links, unlink/rename/rmdir final no-follow rules, cwd canonical
   paths, errno/audit paths, ring-3 probe with EFAULT/ELOOP, and two-boot
   persistence with host KATFS2 validation.
6. Update `docs/phase0-contract.md`, write
   `docs/tutorial/40-symbolic-links-and-path-resolution.md` from observed
   serial/host/binary evidence, run `just check && just test-symlink`, scoped
   `just test-namespace && just test-fs2 && just test-fs && just test-shell`
   (and `just test-all` before landing), commit, merge, push, and clean up.
7. Reset this section to `## Next milestone — not yet specified` when done.

Reproducible commands:

```sh
just check
just test-symlink
just test-namespace && just test-fs2 && just test-fs && just test-shell
```

Acceptance criterion: `KATANA: SYMLINK OK` appears once on COM1 after the
positive two-boot test, with symlink/readlink/lstat audit counts advancing,
relative/absolute/chained/dangling/loop cases matching errnos, `..` resolved
after link expansion, canonical cwd behavior, no leaked frames/tasks/
descriptors, host KATFS2 metadata/content/symlink checks passing, and all
scoped/full suites green.

Out of scope: hard links/link counts, permissions/ownership/timestamps,
`open` with `O_NOFOLLOW`/`O_PATH`, symlink ownership/permissions metadata,
`readlinkat`/`symlinkat` dirfd variants, mount points, symlink loops across
kernel/initramfs boundaries, crash/journal recovery, and path caching.

## Later

### Other later work

- XSAVE/AVX state, and SMP-safe descriptor/task/filesystem locking.
- Hard-link support, permissions/ownership/timestamps, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
