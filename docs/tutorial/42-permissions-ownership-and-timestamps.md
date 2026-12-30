# 42. Permissions, Ownership, and Timestamps

Suppose every process can open every file. The filesystem still works, and every
test still passes, but the operating system has no way to answer a basic
question: *may this program touch that file?* A name is not enough. Two files
can have the same bytes and different owners; a program that may read a
configuration file may not rewrite it; a copied binary may be readable and yet
not executable; and after a reboot the kernel has to remember not just the
bytes and names, but who owns each object, what the `rwx` bits said, and when it
was last changed.

This milestone adds that third layer to KATFS2. Before it, an entry knew its
kind, path, size, and extent. Now it also carries mode, numeric owner/group
ids, and three timestamps. The VFS checks those fields against the calling
task's credentials on every path lookup, open, directory change, namespace
mutation, and ELF load, and three new system calls — `chmod`, `chown`, and
`utime` — let programs inspect and change metadata. The state has to survive a
remount, so both the kernel validator and the host image checker understand the
new record bytes.

## Metadata lives in the reserved entry bytes

KATFS2 entries are 128 bytes. The hard-link milestone left 48 zero reserved
bytes at offset 80. This milestone turns those bytes into metadata and shrinks
the truly reserved tail to 8 bytes (`src/fs2.nim:55`):

```text
offset  size  field
80      2     mode       9 permission bits (0..0777); zero for free/aliases
82      2     padding    must be zero
84      4     uid        numeric owner id
88      4     gid        numeric group id
92      4     padding    must be zero
96      8     atime      monotonic nanoseconds
104     8     mtime      monotonic nanoseconds
112     8     ctime      monotonic nanoseconds
120     8     reserved   must be zero
```

The layout deliberately keeps fields aligned and keeps the padding explicit.
Why bother with padding rules when an image parser could skip them? Because
validation is an invariant check on raw bytes. `validateMetadataBytes`
(`src/fs2.nim:420`) scans every entry and rejects any non-zero padding bit, any
mode bit above `0777`, any metadata on a free slot, and any metadata on a
`KindHardlink` alias. A hard-link alias is only a directory entry pointing at
the canonical data slot; the canonical slot owns the shared metadata just as
it owns the extent and link count.

That routing happens in `fs2MetaIndex` (`src/fs2.nim:728`). `fs2EntryMode`,
`fs2EntryUid`, `fs2EntryGid`, and the three timestamp accessors all resolve
through that index. Open an alias, change its mode, or stat its name and you
see the canonical file's metadata. Drivers that read raw entries see zero
metadata on the alias record, which is exactly what the validator demands.

There is one more validation subtlety: old entries and zero-filled records have
`mode = 0`, `uid = 0`, and all timestamps zero. That is a valid *empty* mode, not
a malformed record, so the validator cannot reject zero mode on a live entry.
The new-entry paths are what supply defaults: `0644` for files, `0755` for
directories, and `0777` for symlinks. The archive overlay has no mode bytes at
all, so `nodeMeta` (`src/fs.nim:591`) presents every archive entry as
root-owned `0555` — readable and executable, not writable — and the synthetic
root directory as root-owned `0755`. That keeps every existing `/bin/*` fixture
executable for any user without changing the KATFS1 archive format.

## Numeric credentials and one class at a time

A permission check needs two sides: the object's metadata and the caller's
identity. `src/tasks.nim` adds `uid` and `gid` to every `Task` (`src/tasks.nim:77`).
The boot task and kernel-spawned tasks start at `0:0`; `taskSpawnUser` copies
its parent's ids (`src/tasks.nim:466`), and `taskForkCurrent` copies the
current task's ids to the child (`src/tasks.nim:536`). `SYS_EXEC` does not
touch credentials, and `taskReap` resets the slot with a fresh `Task()`.
Credentials are numeric only — there are no user or group name tables in
Katana yet.

Two small syscalls let a test process shed root deliberately: `SYS_SETUID`
(45) and `SYS_SETGID` (46), with `SYS_GETUID` (43) and `SYS_GETGID` (44) to read
them back. Root may set any 32-bit id. A non-root task may only pass its
current id; anything else returns `EPERM`, tallied in
`credentialErrors`. There is no saved-uid mechanism, so once a task drops root
it cannot get it back.

The VFS chooses exactly one permission triad, not the union of owner, group,
and other. `nodeAccessForIds` (`src/fs.nim:614`) does:

```text
caller uid == 0                         -> ok (root bypass)
else caller uid == file uid             -> use mode bits 8..6 (owner)
else caller gid == file gid             -> use mode bits 5..3 (group)
else                                    -> use mode bits 2..0 (other)
```

Each class is interpreted as `rwx` where `r = 4`, `w = 2`, and `x = 1`
(`FsPermRead`, `FsPermWrite`, `FsPermExec` in `src/fs.nim:44`). A request passes
only if all required bits are present in that single class. So a file with mode
`0640`, owner `2000:100`, read by a task at `1000:100`, is checked only against
the group `r` bit: reading succeeds, writing fails with `EPERM` even though the
owner bits include `w`. That is the classic Unix rule, and it is easy to get
wrong if you OR the triads together.

## Where the checks happen

Permissions are not enforced in one giant wrapper; each operation asks for the
right permission at the point where it matters.

Path resolution itself is a permission-sensitive operation. Before descending
into each component, `resolvePathForTask` (`src/fs.nim:666`) resolves the
current directory prefix and requires search (`x`) on it for the calling task.
That is why a user who lacks search on `/p/lock` cannot even stat
`/p/lock/f`: the failure happens during the walk, before the leaf is found.
The same walk runs after symlink expansion, so a symlink cannot launder access
to a directory the caller could not traverse directly.

Operations then layer their own requirements on top:

- **Open** (`fsOpenForTask`, `src/fs.nim:1212`): reading requires `r`, writing
  or truncating requires `w`, and read/write requires both. A directory open
  for `getdents` requires `r`; opening a directory for write is still `EISDIR`.
  Creating a missing final component requires `w+x` on its parent
  (`checkParentAccessForTask`, `src/fs.nim:636`) and gives the new entry the
  caller's `uid`/`gid` and mode `0644`. Opening an archive file for write still
  returns `EROFS` before the permission check.
- **Directory creation, symlinks, and hard links** (`src/fs.nim:1681`,
  `1707`, `1741`): the parent directory must allow `w+x`. New directories get
  `0755` and symlinks `0777`, both owned by the creator. A hard-link alias gets
  no metadata of its own; only the destination parent is checked.
- **Unlink, rmdir, and rename** (`src/fs.nim:2029`, `2001`, `1943`): the parent
  directory of the removed entry must allow `w+x`; rename checks both the old
  and new parents. The existing errors for read-only archive targets, directory
  kinds, busy directories, and cwd collisions still take their usual order.
- **`chdir`** (`src/fs.nim:898`): the final directory must allow `x`; ancestor
  search was already checked during resolution.
- **ELF execution** (`loadElfPathForTask`, `src/usermode.nim:679`): after
  resolving and statting a regular file, the loader asks for `x` on the node.
  A copied executable with mode `0600` is readable by root but not executable
  by an unprivileged task; `chmod 0755` makes it executable for `other`.

Root bypasses read, write, and search checks. That is why the existing shell
and self-tests, all of which run as root, continue to work while the new probe
forks children and drops to `1000:100` to exercise the real enforcement path.

## Changing mode, owner, and times

Three new syscalls expose metadata mutation: `SYS_CHMOD` (40), `SYS_CHOWN`
(41), and `SYS_UTIME` (42) (`src/usermode.nim:75`). They use the same
fault-safe path-copy helpers as the namespace calls, and `utime` also copies a
16-byte `{atime, mtime}` pair from user memory; a null time pointer means "now".

The VFS rules are intentionally small:

- `fsChmodForTask` (`src/fs.nim:1822`) follows a final symlink (so `chmod` on a
  symlink changes its target), rejects the synthetic root, rejects archive
  nodes with `EROFS`, rejects mode bits above `0777` with `EINVAL`, and allows
  only root or the entry's owner to change the mode.
- `fsChownForTask` (`src/fs.nim:1843`) follows a final symlink, is root-only,
  and accepts `FsChownKeep = 0xFFFFFFFF` for either id to leave that half
  unchanged. Both errors and successful `chmod`/`chown`/`utime` calls increment
  `fs2Audit.chmods`, `chowns`, and `utimes`.
- `fsUtimeForTask` (`src/fs.nim:1866`) follows a final symlink and permits root
  or the owner. A call can set `atime` and `mtime` to arbitrary 64-bit values,
  or to the current monotonic nanosecond clock when the pointer is null.

`fs2SetMode`, `fs2SetOwner`, and `fs2SetTimes` (`src/fs2.nim:1454`,
`1472`, `1489`) each snapshot the entry table and bitmap through the existing
transaction helpers, change the field, update `ctime`, persist entries and
bitmap, and restore the snapshot if persistence fails. A hardlink alias routes
to its canonical slot, so changing either name changes the shared metadata.

Timestamps follow a simple, documented policy rather than POSIX's lazy atime:

- creation initializes all three times to the current monotonic clock
  (`setEntryMeta`, `src/fs2.nim:249`);
- writing updates `mtime` and `ctime` (`fs2WriteEntry`, `src/fs2.nim:960`);
- truncation updates `mtime` and `ctime` (`fs2TruncateEntry`,
  `src/fs2.nim:1063`);
- `chmod`, `chown`, `utime`, rename, hard-link creation/removal, and unlink of
  a surviving canonical slot update `ctime`; symlink and directory metadata
  changes route through the same slot;
- reading does **not** change `atime`. Only explicit `utime` and creation set
  it. That avoids turning every `read()` into a metadata write and makes test
  expectations deterministic across remounts.

The clock is the kernel's calibrated monotonic nanosecond source
(`timer.uptimeNs()`), not a wall clock. There is no RTC driver yet, so
timestamps are boot-relative values recorded in the filesystem; after a reboot
they keep the exact persisted numbers they had when written. That is honest for
this milestone: ordering and persistence work, calendar dates do not.

## The stat ABI grows to 64 bytes

The old `SYS_STAT`/`SYS_LSTAT` wire was 16 bytes: `kind` and `size`. There was
nowhere to put the fields this milestone creates. `StatSize` in `src/fs.nim:43`
is now 64 bytes, encoded by `encodeStatWire` (`src/usermode.nim:617`) as eight
little-endian `u64` values:

```text
0  kind      0 file, 1 dir, 3 symlink (existing wire values)
8  size
16 mode      permission bits (0..0777)
24 uid
32 gid
40 atime
48 mtime
56 ctime
```

Existing stat probes (`fsprobe.S`, `linkprobe.c`, `hardlinkprobe.c`) were sized
for 16 bytes, so their buffers and stack offsets were enlarged. The first 16
bytes are unchanged, which let the existing assertions about kind and size
keep working while new tests read the metadata fields.

## Host validation and shell coverage

`tools/boot/katfs2.py` parses the same 128-byte records independently of the
Nim kernel. It now decodes mode, uid, gid, and the three times, rejects bad
padding/reserved bytes, rejects metadata on free slots and hardlink aliases,
and adds four check options:

```text
--expect-mode  path=OCTAL
--expect-owner path=UID:GID
--expect-atime path=DECIMAL_NS
--expect-mtime path=DECIMAL_NS
```

When the path is a hardlink alias, the checker follows `linkTarget` and checks
the canonical slot's metadata. The existing `--expect-link`,
`--expect-hardlink`, `--expect-link-count`, `--expect-sha256`, and summary
format are unchanged.

The initramfs shell (`tools/fixtures/init.c:821`) gains `chmod <mode> <path>`,
`chown <uid> <gid> <path>`, `touch <path>...`, and `id`, with `help` updated.
The shell test drives them in `/work`: it copies a file, changes its mode and
ownership, touches it, prints `id`, confirms `ls` still sees the name, and
removes it. The test's audit assertions now include one chmod, one chown, one
utime, one getuid, and one getgid, and the console byte totals move from 532
to 639.

## What the tests actually demonstrate

`src/permtest.nim` runs in two boots on the same disposable KATFS2 disk. Boot 1
runs kernel-model tests before spawning `/bin/permprobe`:

1. It seeds a synthetic non-root task slot (uid `1000`, gid `100`) and verifies
   default creation metadata: a new file gets `0644`, the caller's owner/group,
   and nonzero creation timestamps.
2. It builds an owner/group/other matrix: owner read/write, owner write-only,
   group read-only, other read-only, and no-access files. Each open is checked
   against the single class selected by the synthetic credentials.
3. It exercises directory semantics: a `0700` directory denies read, search,
   `chdir`, and creation to the non-root task; a `0555` directory denies
   `mkdir`/`unlink`/`rename`/`link`/`symlink`; a `0777` directory allows
   creation, rename, link, mkdir, and rmdir. A `chmod` by a non-owner,
   `chown` by a non-root task, and `utime` by a non-owner all fail with
   `fsPermission`.
4. It checks exact explicit times (`utime 1234 5678`), then writes and
   truncates to prove only `mtime` and `ctime` advance while `atime` stays
   `1234`; a null-times `utime` replaces both.
5. It confirms root bypasses file and directory permissions; archive files
   report synthetic `0555` root ownership and reject `chmod`/`chown`/`utime`
   with `EROFS`; root's `chmod`/`chown`/`utime` work on writable files.
6. It verifies hardlink alias metadata sharing in both directions: `chmod` and
   `utime` through an alias change what the canonical name sees, `lstat` on a
   symlink keeps the symlink's own `0777`/owner record, while `chmod` and
   `utime` through the symlink change the target. Raw entry bytes at offset
   80..128 for the alias slot are all zero.
7. `/bin/permprobe` forks a child that calls `setgid(100)` and `setuid(1000)`,
   then repeats the permission matrix, verifies `setuid(0)` is `EPERM`, checks
   `EFAULT` on metadata paths and time pointers, and tries to `SYS_EXEC` a
   root-owned `0600` copy of `/bin/child`, which returns `EPERM`. The parent
   then `chmod 0755`s the copy and a second dropped child execs it; the child
   fixture runs with the new credentials and exits `42`.
8. It leaves `/persist` (`0750`, `1000:100`), `/persist/file.txt` (`0640`,
   `1000:100`, atime `111`, mtime `222`, content `persisted`), the hardlink
   `/persist/hard`, and the symlink `/persist/sym -> file.txt`.

Boot 2 remounts the same disk and checks the exact persisted directory and
file metadata, the alias's shared metadata, and the symlink's own record. The
non-root owner can still open the persisted file; then it `chmod`s the file to
`0600` and root changes owner to `4321:8765`, restores mode `0640`, and sets
atime/mtime to `333`/`444`. A final non-root open then fails with `EPERM`, and
the host checker validates the final raw image.

Observed command output:

```sh
$ just test-perm
  ok    permission/ownership/timestamp model + ring-3 probe + boot2 persistence + host KATFS2 checks (build/serial-perm-1.bin, build/serial-perm-2.bin)
perm: all variants passed
```

The serial captures contain:

```text
KATANA: BOOT OK
PERMPROBE: ok
PERM: phase1 chmods=28 chowns=19 utimes=8 live=4 blocks=2
KATANA: PERM PHASE1 OK
```

and on remount:

```text
KATANA: BOOT OK
PERM: phase2 chmods=2 chowns=1 utimes=1 live=4 blocks=2
KATANA: PERM OK
```

The `ELF: child argv=execprog,ok` line from the permitted execute test is also
present between those markers. The host-side raw image check reports:

```text
KATFS2: check ok files=2 dirs=1 links=1 usedBlocks=2 freeBlocks=32749
```

with the expected mode/owner/time values for `/persist`, `persist/file.txt`,
and the `persist/hard` alias. `src/fs2test.nim`'s malformed-image corpus grew to
33 cases (metadata padding, high mode bits, free/hardlink metadata, and valid
metadata acceptance), and `just test-fs2` still passes both boots.

The scoped regression run also passed:

```sh
just check && just test-shell &&
just test-fs2 && just test-namespace && just test-symlink &&
just test-hardlink && just test-fs && just test-exec && just test-perm
```

The shell test's transcript now includes `chmod`, `chown`, `touch`, and `id`
and its user audit reports `unlinks=4`, metadata counts of one each, and
console `rxBytes=639 consumed=639`. `just check` reports the ELF contract and a
single `KATANA: BOOT OK`.

## What was verified and what was not

Verified under QEMU/OVMF, host-side raw-image parsing, and kernel model tests:

- KATFS2 metadata layout, padding/reserved validation, zero metadata on free
  slots and hardlink aliases, and descriptor-independent persistence across
  two boots;
- per-task uid/gid defaults, inheritance through spawn/fork, preservation
  across exec, reset on reap, and `getuid`/`getgid`/`setuid`/`setgid` syscall
  behavior including non-root `EPERM`;
- owner/group/other class selection for read/write, ancestor search,
  directory read/create/remove/rename/link, `chdir`, and ELF execute checks,
  plus root bypass;
- `chmod`/`chown`/`utime` errno matrix, follow-symlink rules, `chown` keep
  sentinel, invalid mode `EINVAL`, archive `EROFS`, and `EFAULT` user copies;
- timestamp rules for creation, write, truncate, metadata mutation, rename,
  hardlink link/unlink, and explicit/null `utime`, with hardlink metadata
  sharing;
- the 64-byte stat wire and updated fixture buffers;
- shell builtins, audit counters, extended shell transcript, `/bin/permprobe`
  including non-root execute denial/allowance, no leaked frames/tasks/fds,
  stack canaries, and the host `katfs2.py` metadata checks.

Not implemented or verified:

- no setuid, setgid, or sticky bits, no supplementary groups, no user/group
  name service, no `umask`, and no setgid directory inheritance;
- no `lchown`, `fchmod`, `fchown`, `utimensat`, or `*at` dirfd variants;
- `atime` is not updated automatically on reads, and timestamps are monotonic
  boot-relative values rather than wall-clock calendar time;
- no journaling or crash recovery for torn metadata writes, no block caching,
  and no permission enforcement across a multi-user login shell (the shell
  `id` fixture runs as root; privilege drops are tested via fork in
  `/bin/permprobe`).

## Summary

1. KATFS2 stores mode, uid/gid, and atime/mtime/ctime in formerly reserved
   entry bytes; validation and the host checker independently enforce zero
   padding/reserved bytes and canonical-only metadata for hardlink aliases.
2. Tasks carry numeric uid/gid credentials, and the VFS selects exactly one
   owner/group/other triad during path traversal and each operation, with root
   bypass, parent `w+x` checks for namespace changes, `x` for chdir and exec,
   and synthetic root-owned `0555` metadata for read-only archive entries.
3. `SYS_CHMOD`/`SYS_CHOWN`/`SYS_UTIME` and the 64-byte stat wire expose and
   mutate metadata; creation/write/truncate/metadata/rename/link/unlink update
   timestamps; `src/permtest.nim`, `/bin/permprobe`, shell builtins,
   `tools/boot/test-perm.sh`, and host `katfs2.py` checks verify persistence
   and enforcement.

## Things to try

- Create `/f` as root with mode `0640`, owner `2000:100`. Drop a child to
  `1000:100` and try to read and write `/f`. Which triad is selected, and why
  does the owner `rw` bit not help?
- Make `/d` mode `0711` (owner rwx, other x) and have a non-root task try to
  `ls /d`, `cd /d`, and not create `/d/x`. Which operations succeed, and where
  in `resolvePathForTask` does each failure occur?
- `utime` a nonempty file to `111/222`, then write one byte without truncating
  and stat it. Which timestamp stayed `111`, which changed, and what happens
  to `ctime` if the metadata persist fails mid-transaction?
- Create a hard link `/h2` to `/h1`, `chmod` `/h2`, then inspect the raw KATFS2
  entry bytes for `/h2` at offset 80. Why are they still zero?
- Try `SYS_EXEC` on a writable copy of `/bin/child` with mode `0644` as a
  dropped-uid child, then `chmod 0755` it from root and retry. Which identity
  does the executed child run with, and where does `loadElfPathForTask` reject
  the first attempt?
