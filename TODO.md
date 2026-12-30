# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone: permissions, ownership, and timestamps

Learning goal: understand how a filesystem separates identity and metadata from
path names and bytes, how Unix permission checks choose exactly one owner/group/
other class and apply `rwx` bits to open, directory traversal, creation,
mutation, execution, and `chmod`/`chown`, why numeric ownership is independent
of names, and how `atime`/`mtime`/`ctime` record creation, content mutation,
metadata changes, and explicit time updates across remounts.

Checkpoints:

1. Extend KATFS2 entry metadata in the reserved record bytes: `mode` (u16,
   permission bits only), `uid`/`gid` (u32), and `atime`/`mtime`/`ctime`
   (u64 monotonic nanoseconds), with explicit padding and a remaining zero
   reserved tail. Validate free/hardlink-alias metadata is all zero, live and
   tombstone metadata has only valid permission bits, padding/reserved bytes
   stay zero, and metadata survives mount/persist unchanged. Add metadata
   accessors that route hardlink aliases to the canonical data slot and
   `fs2SetMode`/`fs2SetOwner`/`fs2SetTimes` with metadata snapshot/rollback and
   `chmods`/`chowns`/`utimes` audit counters. Update create/write/truncate/
   unlink/rename/hardlink/symlink timestamps: creation initializes all three
   times; write/truncate update `mtime` and `ctime`; metadata changes and
   rename/link/unlink update `ctime`; atime changes only on explicit `utime`.
2. Add per-task `uid`/`gid` credentials (default root 0:0, inherited by
   fork/spawn, preserved by exec, reset on reap) with `SYS_GETUID` (43),
   `SYS_GETGID` (44), `SYS_SETUID` (45), and `SYS_SETGID` (46): root may set
   any 32-bit id, non-root may only keep/set its current id, and failures are
   `EPERM`. Add kernel VFS permission enforcement using the task credentials:
   owner/group/other class selects one `rwx` triad, root bypasses checks,
   ancestor directories require search (`x`), reading files/directories
   requires `r`, opening for write/truncate requires `w`, creating/removing/
   renaming/linking requires `w+x` on the parent, `chdir` requires `x` on the
   directory, and ELF execution requires `x`. Archive entries present
   synthetic root-owned read/execute metadata; root-owned KATFS2 entries keep
   explicit stored metadata.
3. Add VFS operations and syscalls `SYS_CHMOD` (40), `SYS_CHOWN` (41), and
   `SYS_UTIME` (42) with fault-safe path/time copies and `chmods`, `chowns`,
   `utimes`, `getuids`, `getgids`, `setuids`, `setgids`, and `credentialErrors`
   audit counters. `chmod`/`chown`/`utime` follow final symlinks and reject
   archive targets with `EROFS`; mode must fit 9 permission bits (`EINVAL`
   otherwise); only root or the owner may `chmod`; only root may `chown`
   (u32-max sentinel keeps an id); only root or the owner may set times; null
   `utime` times pointer uses current monotonic time. Extend the stat wire ABI
   to 64 bytes: kind, size, mode, uid, gid, atime, mtime, ctime; update all
   existing fixtures and `fsNodeStat` (including archive/root synthetic
   metadata).
4. Extend host `tools/boot/katfs2.py` to parse and validate the new metadata
   layout/padding/reserved bytes and add `--expect-mode`, `--expect-owner`,
   `--expect-atime`, and `--expect-mtime` checks (hardlink paths resolve to
   their canonical metadata). Keep the existing summary format.
5. Add shell builtins `chmod <mode> <path>`, `chown <uid> <gid> <path>`,
   `touch <path>`, and `id` with updated `help`; extend `/bin/init` shell
   transcript coverage and update expected shell audit bytes/counters.
6. Add `src/permtest.nim`, `tools/fixtures/permprobe.c`, and
   `tools/boot/test-perm.sh` plus `just test-perm`: metadata validation
   rejection cases, owner/group/other class matrix for file and directory
   operations, root bypass, ancestor search denial, `chmod`/`chown`/`utime`
   ownership/permission errors and exact time updates, write/truncate/rename/
   link `mtime`/`ctime` behavior, shared metadata through hardlink aliases and
   symlink-follow stat/chmod semantics, credential inheritance/change rules,
   ring-3 probe with fork/drop-uid permission checks, EFAULT copies, non-root
   ELF execute denial/allowance, two-boot persistence of mode/owner/times,
   host raw-image checks, and audit deltas. Update existing stat fixtures for
   the 64-byte wire ABI.
7. Update `docs/phase0-contract.md`, write
   `docs/tutorial/42-permissions-ownership-and-timestamps.md` from observed
   serial/host/binary evidence, run `just check` and the scoped regression
   suites (`just test-perm`, `test-fs2`, `test-namespace`, `test-symlink`,
   `test-hardlink`, `test-fs`, `test-shell`, and `test-exec`), then commit,
   merge, push, and clean up.
8. Reset this section to `## Next milestone — not yet specified` when done.

Reproducible commands:

```sh
just check
just test-perm
just test-fs2 && just test-namespace && just test-symlink && just test-hardlink && just test-fs && just test-shell && just test-exec
```

Acceptance criterion: `KATANA: PERM OK` appears once on COM1 after the
positive two-boot test, with chmod/chown/utime and credential audit counts
advancing, owner/group/other read/write/search/traversal/exec enforcement
matching errnos, root bypass working, metadata shared across hardlink aliases
and persisted with exact mode/owner/atime/mtime across remount, stat wire
returning all 64 bytes, no leaked frames/tasks/descriptors, host KATFS2
metadata/content checks passing, and all scoped regression suites green.

Out of scope: setuid/setgid/sticky bits, supplementary groups or user/group
name databases, default ACLs or `umask`, per-directory setgid inheritance,
`/bin/sh` login identity, `lchown`/`utimensat`/`fchmod`/`fchown` fd or
`*at` variants, automatic lazy `atime` updates on reads, journaling/crash
recovery, block caching, and timestamp wall-clock calendar conversion.

## Later

### Other later work

- XSAVE/AVX state, and SMP-safe descriptor/task/filesystem locking.
- Journaling or crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
