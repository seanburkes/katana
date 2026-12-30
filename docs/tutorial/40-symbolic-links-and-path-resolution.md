# 40 — Symbolic Links and Bounded Path Resolution

## The crux

A directory entry has always been a simple mapping in Katana: a path in the
KATFS2 table names a file or directory slot, and `open` walks the path one
component at a time. A symbolic link breaks the assumption that the path in
front of you is the object you will end up at. The name says "look over
there," and the kernel has to look, possibly repeatedly, before it can answer
even a simple question like "does this file exist?"

Two things make that harder than it first sounds. First, a relative symlink
target is interpreted relative to the directory containing the link, not the
caller's current directory. Second, a path like `/link/../target` must expand
`link` *before* applying `..`; lexically cancelling `link/..` gives the wrong
directory. And if links can point to links, the kernel must detect loops
rather than follow them forever. The milestone is about turning the VFS from
"normalize the string, then walk it" into "walk components, expand links as
they appear, and bound the work."

## Storing a link in KATFS2

Katana already has a data-extent mechanism for files. A symlink target is just
a short byte string, so KATFS2 adds `KindSymlink = 4` and stores the target in
a one-sector extent:

```text
entry kind = KindSymlink (4)
path      = link name (canonical, length 1..39)
size      = target byte length (1..127)
extent    = one allocated data sector containing the target bytes
```

`Fs2MaxSymlinkBytes` is 127, deliberately small enough to fit in one sector
and in a fixed kernel buffer; targets are not paths that must be canonical
themselves. A target can be relative (`file.txt`, `../other/name`), absolute
(`/dir/file`), dangling (point to a name that does not exist yet), or even form
a loop. Creating a link validates only the **link's own path** and target
length/NUL rules; it does not require the target to resolve. That is what
makes dangling links legal.

`src/fs2.nim:fs2CreateSymlink` (line 986) allocates one extent sector, writes
the target bytes into it, fills the entry, and persists the table/bitmap
through the existing metadata path. On a metadata write failure it restores
the pre-transaction entries/bitmap (the same backup mechanism rename uses), so
a failed create leaves no half-entry. `fs2ReadSymlink` (line 1038) reads the
target back from the first sector, capped by the caller's buffer.

The rest of KATFS2 had to learn that a symlink is a live entry that is neither
a directory nor a regular file:

- `fs2EntryIsLive`, `fs2FindPath`, metadata duplicate checks, directory
  emptiness scans, and directory-rename descendant checks include
  `KindSymlink`.
- `fs2RenamePath` treats a symlink as file-like on both sides: file over
  symlink and symlink over file are allowed replacements; directory over
  symlink returns `ENOTDIR`.
- `fs2UnlinkEntry` removes the symlink entry itself and never its target.
- `fs2RemoveDirEntry` rejects a symlink with `ENOTDIR`.
- `fs2EntrySize` reports the target length so `lstat` can return it, while
  write/truncate entry points still accept only `KindFile`/`KindUnlinked`.

Directory listings also gain a third kind: dirent kind `3` identifies a
symlink (`src/fs.nim:1918`), leaving kind `1` file and `2` directory intact.

## Why lexical normalization is not enough

Before this milestone, `normalizeForTask` walked the input string and
collapsed `.` and `..` before looking anything up, then
`resolveOverlayNormalized` walked the resulting canonical path. That is fine
when every component is an ordinary directory or file. Once symlinks exist,
the order matters:

```text
path:  /x/../target.txt
where: /x -> /a/b

lexical collapse:  /target.txt          (wrong)
component expand:  /x       -> /a/b
                   /a/b/..  -> /a
                   /a/target.txt        (right)
```

So `src/fs.nim:resolvePathForTask` (line 587) replaces that walk with a
fixed-buffer component resolver. It keeps two things:

- `resolved`: the canonical physical path built so far (up to 39 chars, no
  leading slash),
- `work`: the unconsumed path bytes, including any symlink target spliced in
  front of the remaining input.

It starts `resolved` at the owner's cwd for a relative input, or at the root
for an absolute input. Each iteration takes one component from `work`:

1. Skip `/` separators. If `work` is empty, look up `resolved` exactly.
2. Read one component up to the next `/`, remembering whether there are more
   components and whether the component had a trailing slash.
3. `.` does nothing; `..` pops the last component of `resolved` (clamped at
   root). Because this happens *during* the walk, a previously expanded link
   is already reflected in `resolved`.
4. Otherwise append the component to `resolved` (checking the 39-character
   bound), then look it up in the overlay (`fs2FindPath` first, then the
   initramfs archive).
5. If the component is a missing final component and the caller allows
   creation, return the canonical path with a "missing" flag. Missing
   intermediate components still return `ENOENT`.
6. If the component is a symlink, decide whether this operation follows the
   final component. If not, stop and return the symlink slot itself. If yes,
   read the target and splice it into `work`:
   - remove the symlink component from `resolved` if the target is relative
     (relative to the link's parent), or reset `resolved` to root if the target
     begins with `/`;
   - new work = `target bytes` + `/` + old remainder (with the leading `/` of
     an absolute target harmless because `resolved` is already root);
   - increment the expansion counter; more than eight expansions returns
     `ELOOP` (`-40`).
7. A non-symlink component used as an intermediate must be a directory or the
   resolver returns `ENOTDIR`. A final component followed by a trailing slash
   must be a directory.

The fixed work buffer is `MaxResolveWork = 2048` bytes. Together with the
eight-expansion cap, this prevents a malicious chain of long targets from
overflowing kernel stack or looping indefinitely. The resolver is still a
linear byte walk, not a cache; every path lookup re-reads link targets from
their sectors.

## Follow and no-follow rules

Symbolic links are only useful if operations agree on when to follow them.
The VFS now passes two booleans to the resolver: `followFinal` and
`allowMissing`. The resulting rules are:

| Operation | Final symlink |
| :--- | :--- |
| `open`, `stat`, `chdir`, ELF exec/spawn | follow; `open` with create follows a dangling link and creates its target path |
| `mkdir` | do not follow; an existing symlink (even dangling) is `EEXIST` |
| `unlink` | do not follow; removes the link entry, target stays |
| `rename` | neither source nor destination final link is followed; parent components are expanded and treated as ordinary file-like entries for replacement |
| `rmdir` | do not follow; a symlink is `ENOTDIR` |
| `readlink` | do not follow; missing/non-symlink returns `EINVAL` |
| `lstat` | do not follow; reports `fkSymlink` and target length |
| `symlink` creation | parent components expand, final link name must not exist |

Intermediate components are always expanded for every operation. That is why
`mkdir /dirlink/newdir` where `/dirlink -> /t` creates `/t/newdir` in the
canonical table path, and why `chdir /dirlink` records `/t` as the task's cwd.
The task cwd array continues to store a physical canonical path, so `getcwd`
reports the target directory, not the link name. `..` after `chdir` therefore
moves relative to the real directory.

Create-through-dangling deserves a note. Opening `/dangling` with
`O_CREAT` expands the final symlink to its missing target and creates a
regular file at the target's canonical path. This is implemented entirely by
the `allowMissing` resolver flag: open sees a missing final path inside a
valid parent and asks KATFS2 to create it, while a read-only open sees
`ENOENT` from the same expansion.

## Syscalls and shell

`src/usermode.nim` adds three calls beside the existing file syscalls:

- `SYS_SYMLINK` (36): `symlink(target, linkpath)` using `rdi`/`rsi`.
- `SYS_READLINK` (37): `readlink(path, buf, bufsiz)` using
  `rdi`/`rsi`/`rdx`, returning the number of bytes copied (truncated to the
  buffer).
- `SYS_LSTAT` (38): `lstat(path, statbuf)` using `rdi`/`rsi`; stat wire kind
  `3` means symlink and size is the target length.

All strings and result buffers use the existing fault-safe user-copy helpers;
an unmapped user pointer returns `-EFAULT`. Successful calls bump
`symlinks`, `readlinks`, and `lstats` in `UserAudit`; failures increment
`fsErrors`, and `fsLoop` maps to `ELOOP` (`-40`). The shell fixture adds
`ln -s <target> <link>` and `readlink <path>`, and its help text lists them.
The interactive shell test now creates a symlink to a regular file, reads its
target with `readlink`, reads the file through the link, unlinks the link,
and still removes the target afterward — proving `rm` on a link did not remove
the underlying file.

The host validator `tools/boot/katfs2.py` also understands kind `4`: it
validates the one-sector target extent, counts `links=` in its `check` output,
and accepts `--expect-link path=target` to assert a link's stored target. The
old host checks were updated with `links=0` so their exact output remains
comparable.

## Verification

The reproducible contract is:

```sh
just check && just test-symlink
```

`src/linktest.nim` boots twice on the same disposable disk. Boot 1 runs the
kernel model first: relative and absolute links, an intermediate directory
link used for create/mkdir/rmdir, a two-hop chain, a dangling link that is
later satisfied by `open(O_CREAT)`, two-link and self loops returning `ELOOP`,
`..`-after-expansion (`/x/../target.txt` reads `/a/target.txt`, not
`/target.txt`), cwd canonicalization, final no-follow unlink/rename/rmdir
behavior, file-over-symlink and symlink-over-file replacement, directory
rename rewriting symlink child paths, dirent kind `3`, target-length boundary
at 127/128 bytes, readlink truncation, and the read-only archive refusal
cases. It cleans up its many entries before running the ring-3 probe so the
32-entry table has headroom, then `/bin/linkprobe` exercises `SYS_SYMLINK`,
`SYS_READLINK`, and `SYS_LSTAT` including three `EFAULT` copy faults. The
observable boot-1 output is:

```text
KATANA: BOOT OK
LINKPROBE: ok
SYMLINK: phase1 links=26 live=3
KATANA: SYMLINK PHASE1 OK
```

The `links=26` count is cumulative across all valid symlink creations in the
model and probe, while `live=3` is the final persisted state: `/persist`
directory, `/persist/file.txt` regular file, and `/persist/link` symlink whose
target is `file.txt`.

Boot 2 remounts the disk, checks `readlink`/`lstat`/followed `stat`, reads
through the persisted link, creates a chained `link2 -> link`, reads through
both, and removes `link2` again:

```text
KATANA: BOOT OK
SYMLINK: phase2 links=1 live=3
KATANA: SYMLINK OK
```

Before the test script's cleanup rebuilds the disk, the host parser validates
the persisted metadata and the exact link target bytes:

```text
KATFS2: check ok files=1 dirs=1 links=1 usedBlocks=2 freeBlocks=32749
```

The first boot's `persist/file.txt` file contains the 9 bytes `persisted`
(one data sector), and `persist/link` has target `file.txt` (one data sector):
two used blocks, one file, one directory, one link. The `--expect-link
persist/link=file.txt` check reads the link's extent bytes and rejects any
other target string. The `just test-symlink` script runs this host check
before its cleanup trap formats a fresh disk.

Binary symbols from the test build show the new path-resolution and link
functions are linked as expected:

```text
$ nm build/kernel.elf | grep -E 'resolvePathForTask|fs2CreateSymlink|fs2ReadSymlink|fsSymlinkForTask|fsReadlinkForTask|fsLstatForTask'
ffffffff80027790 t fs2CreateSymlink__fs2_u1187
ffffffff80026020 t fs2ReadSymlink__fs2_u1236
ffffffff800321d0 t fsLstatForTask__fs_u1693
ffffffff80032100 t fsReadlinkForTask__fs_u1668
ffffffff80031ff0 t fsSymlinkForTask__fs_u1637
ffffffff8002e970 t resolvePathForTask__fs_u675
```

Scoped regressions keep the surrounding namespace and standalone filesystem
behavior intact:

```sh
just test-namespace && just test-fs2 && just test-fs && just test-shell
```

```text
namespace: all variants passed
fs2: all variants passed
fs: all variants passed
shell: all variants passed
```

## What was verified and what was not

Verified under QEMU/OVMF and host-side KATFS2 parsing:

- KATFS2 symlink entry creation/read/validation and one-sector extent
  accounting; dirent kind 3; host `links=` and `--expect-link` checks;
- component-wise resolution with relative/absolute targets, intermediate
  directory links, dangling create-through, eight-expansion `ELOOP` for
  two-link and self loops, `..` after expansion, canonical cwd, and 39-char
  physical path bound;
- final follow/no-follow behavior across open/stat/lstat/readlink/mkdir/
  unlink/rename/rmdir, replacement by file and by symlink, directory rename
  rewriting symlink descendant paths;
- ring-3 `SYS_SYMLINK`/`SYS_READLINK`/`SYS_LSTAT`, audit deltas, EFAULT copy
  handling, two-boot persistence, shell `ln -s`/`readlink`, and no leaked
  frames/tasks/descriptors;
- namespace/fs2/fs/shell/existing suite regressions and `just check`.

Not implemented or verified:

- no hard links or link counts; each path entry still owns its own extent;
- no `O_NOFOLLOW`/`O_PATH`, dirfd `symlinkat`/`readlinkat`, or symlink loop
  detection across kernel/initramfs layers (the archive has no symlinks);
- no permission/ownership/timestamp metadata on links or targets;
- no path cache; every lookup re-reads target sectors and uses a fixed 2 KiB
  work buffer with a hard cap of eight expansions;
- no guarantees about link target changes racing with concurrent path
  resolution (single CPU, interrupts masked through syscall dispatch);
- no journaling/crash recovery for torn metadata writes (existing KATFS2
  persistence limit).

## Summary

1. `src/fs2.nim` adds `KindSymlink = 4` with one-sector target extents,
   `fs2CreateSymlink`/`fs2ReadSymlink`, validation/audit updates, and
   symlink-aware rename/unlink/rmdir/dirent behavior.
2. `src/fs.nim` adds a bounded component resolver (`resolvePathForTask`) that
   expands relative/absolute symlinks during the walk, applies `.`/`..` after
   expansion, enforces eight-expansion `ELOOP` and the 39-character canonical
   path bound, and lets each operation choose final follow/no-follow and
   create-missing behavior; `fsSymlinkForTask`/`fsReadlinkForTask`/
   `fsLstatForTask` expose the VFS operations.
3. `SYS_SYMLINK`/`SYS_READLINK`/`SYS_LSTAT` (36/37/38), shell `ln -s` and
   `readlink`, `/bin/linkprobe`, `src/linktest.nim`, host `katfs2.py` support,
   and `just test-symlink` verify model, ring-3, persistence, and host disk
   contracts.

## Things to try

- Create `/x -> /a/b`, later create `/a/target.txt` and `/target.txt`, and
  open `/x/../target.txt`. Then remove one of the directories or replace `/x`
  with a link to another directory and watch which file answers.
- Make a chain of nine symlinks and try to open the last one. Which check in
  `resolvePathForTask` returns `ELOOP`, and why is the cap counted per lookup
  rather than per link object?
- Call `open` with create on a dangling symlink whose target is below a
  missing intermediate directory. Why does `resolvePathForTask` return
  `ENOENT` instead of creating anything?
- Rename a directory that contains a relative symlink, then read the link
  from its new path. Which KATFS2 helper rewrites the link's entry path, and
  why does the relative target continue to work unchanged?
- Change the resolver to reset `resolved` before expanding a relative target
  instead of popping only the symlink component. Which relative-symlink test
  fails first, and what path does it resolve to?
