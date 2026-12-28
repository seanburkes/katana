# 16. A Namespace in Read-Only Memory: Initramfs, Descriptors, and Path Spawning

At the end of the previous milestone you could load an ELF image and spawn a
process, but only if the parent handed the kernel a pointer to the image
already sitting in its own memory. That is a fine test harness and a terrible
operating system. A real program needs a name, a place where programs live, and
a way to ask the kernel to read a file without trusting the caller's pointer.
In this milestone Katana answers one question: **how does an immutable byte
image in kernel memory become a file namespace, a set of open files, and
path-based program loading without a heap or a writable disk?**

The answer has three layers. An archive validated at boot gives the kernel a
small tree of directories and files. A fixed descriptor table turns names
into per-task integers with offsets. A path-aware `SYS_SPAWN` ties the
namespace to the ELF loader you already built.

## The initramfs is a recipe, not a filesystem

There is no block device, no inode bitmap, and no journal here yet. The
initramfs is a single read-only byte image built on the host and embedded in
the kernel's `.rodata` segment. `src/boot/initramfs.S` uses `.incbin` to place
`build/initramfs.img` between the symbols `katana_initramfs_start` and
`katana_initramfs_end`. In the built kernel those symbols are:

```text
$ nm -n build/kernel.elf | grep katana_initramfs
ffffffff80036800 R katana_initramfs_start
ffffffff8003e525 R katana_initramfs_end
```

That is `0x7d25` bytes, or 32,037 bytes, holding nine entries. The archive's
layout is deliberately boring, so a freestanding Nim kernel can validate it
with integer reads and no parser library:

```text
offset 0        KATFS1\0\0  version u32  entryCount u32
offset 16       tableOffset u64 (=32)    totalSize u64
offset 32       entry[0] (64 bytes)
                ...
offset 32+64*N  file data (8-byte-aligned starts)
```

Each 64-byte entry is `type u32` (1 = file, 2 = directory), `pathLen u32`,
`dataOffset u64`, `dataLength u64`, and a 40-byte NUL-padded path. The path is
relative to the archive root, has no leading slash, and every explicit
directory such as `data` or `data/nested` appears before its children in the
sorted table. The host builder lives in `tools/boot/mkinitramfs.py`, and
`tools/boot/build-initramfs.sh` stages the fixture ELFs and text files before
`just build` assembles the kernel.

Treating the image as untrusted input is the first lesson. Before the archive
is published, `validateRaw()` in `src/fs.nim:214` checks the magic, version,
entry count, table offset, exact total size, and table bounds. It then checks
every entry's type, canonical path, uniqueness, data range, and—after a
second pass—that each path's parent entry exists and is a directory. The path
rules reject leading, trailing, or doubled slashes, NUL bytes, and `.`/`..`
components inside the archive. `fsInit()` (`src/fs.nim:270`) stores the base
pointer, length, and entry count only after validation succeeds; a failed
boot validation prints `KATANA: BOOT FAIL: ...` and halts instead of exposing a
half-valid namespace.

The self-test mutates a copy of the real archive in twenty-one ways. Each
mutation must return the exact `FsError` and leave `fsReady()` and
`fsEntryCount()` unchanged:

```text
FS: malformed cases=21
```

## Paths are normalized before they are trusted

A path arriving from ring 3 is just another user pointer. `SYS_OPEN`,
`SYS_STAT`, and `SYS_SPAWN` copy the NUL-terminated string into a bounded
stack buffer with the existing `copyStringFromUser()` from
`src/uaccess.nim`; a faulting pointer or an overlong string becomes `-EFAULT`
or `-EINVAL` before any namespace state is touched.

The copied bytes then go through `normalizePath()` (`src/fs.nim:302`). You can
think of it as a stack of components. Leading, trailing, and repeated slashes
are skipped; `.` is ignored; `..` pops the previous component and clamps at
the root. The result is a compact canonical path of at most 39 bytes, or
`fsNameTooLong`. Relative paths resolve against the archive root for now,
because there is no per-process working directory yet.

Resolution itself (`fsResolveBytes()`, `src/fs.nim:346`) walks one component
at a time and looks the prefix up in the entry table. That matters for error
semantics: if an intermediate component is a file, the answer is `ENOTDIR`
(`-20`), not `ENOENT`; a genuinely absent component is `ENOENT` (`-2`). The
root directory is represented by node `-1`, and everything else is an index
into the validated archive table.

`fsNodeStat()` and `fsNodeData()` (`src/fs.nim:380` and `:397`) are the small
kernel-side accessors. A directory has size zero, a file has its
`dataLength`, and asking for the data of a directory returns `fsIsDir`.
`src/fstest.nim` exercises the model directly with paths such as
`/data/../bin/child`, `data//nested/./deep.txt`, `/../../data/hello.txt`,
`/data/hello.txt/x`, and a 45-character path.

## A descriptor is a slot in a fixed table

There is no heap to allocate a `struct file` on, so a descriptor is a small
integer index into a fixed table:

```text
openSlots: array[MaxTasks, array[MaxFdsPerTask, OpenSlot]]
OpenSlot = { inUse, owner: TaskId, node: int, offset: uint64 }
```

`MaxFdsPerTask` is 8. `fsOpenForTask()` (`src/fs.nim:415`) resolves the path,
finds a free slot owned by the calling task, and records the archive node and a
zero offset. A file slot's offset is a byte position; a directory slot's offset
is an entry cursor. `fsCloseForTask()` validates both the slot index and the
owner, so one process cannot close another process's descriptor. `fsCloseAllForTask()`
(`src/fs.nim:562`) clears the whole row when a task terminates, and
`taskTerminateCurrentInTrap` calls it before marking the zombie.

Reading is staged through a 4 KiB kernel buffer, just as `SYS_WRITE` stages
through `writeBounce`. `fsReadForTask()` (`src/fs.nim:442`) copies at most
4 KiB (and at most the file's remaining bytes) into the bounce buffer and
advances the offset. The syscall handler then calls `copyToUser()`. If that
copy faults, the handler calls `fsRollbackForTask()` to restore the offset and
returns `-EFAULT`, so a bad user buffer does not silently consume file data.

Directories are read with `SYS_GETDENTS`. Each returned entry is a 64-byte
fixed record so both assembly fixtures and future C/Nim programs can parse it
without alignment surprises:

```text
offset 0   kind u64        1 = file, 2 = directory
offset 8   nameLen u64     bytes in name, excluding any NUL
offset 16  name[48]        NUL-padded bytes
```

`fsGetDentsForTask()` (`src/fs.nim:531`) finds direct children of the opened
directory node in archive order, starts at the slot's cursor, fills up to
`MaxDirBatch = 16` records, and advances the cursor only by the number of
entries actually returned. The self-test checks both one-entry batches (so the
cursor really advances across calls) and the end-of-directory zero return.
The assembly probe's serial diagnostics are the observable proof:

```text
FS: probe stat ok
FS: probe read ok
FS: probe path ok
FS: probe errors ok
FS: probe dir ok
FS: probe spawn ok
FS: probe ok
```

## The syscall surface and path-based spawn

The `int $0x80` dispatcher in `src/usermode.nim:366` gains five filesystem
numbers and changes the meaning of the old temporary spawn:

| Number | Call | Arguments (`rdi`, `rsi`, `rdx`) | Result |
| :--- | :--- | :--- | :--- |
| 5 | `SYS_SPAWN` | path pointer, argv pointer, argc | child pid or negative errno |
| 6 | `SYS_OPEN` | path pointer, flags (must be 0) | fd or negative errno |
| 7 | `SYS_READ` | fd, user buffer, length | bytes read (0 at EOF) or errno |
| 8 | `SYS_CLOSE` | fd | 0 or errno |
| 9 | `SYS_STAT` | path pointer, user stat pointer | 0 or errno |
| 10 | `SYS_GETDENTS` | dir fd, user buffer, max entries | entries written or errno |

`SYS_STAT` writes 16 user bytes: `kind u64` followed by `size u64`. Error
returns are negative errno values encoded as `uint64`: `-2` ENOENT, `-9`
EBADF, `-14` EFAULT, `-20` ENOTDIR, `-21` EISDIR, `-22` EINVAL, `-24` EMFILE,
and `-36` ENAMETOOLONG. The probe checks those paths, including a double close,
opening a directory with read, an unmapped path pointer, an unmapped stat
pointer, opening a missing file, and spawning a missing path or a directory.

`SYS_SPAWN` at `src/usermode.nim:440` now copies the path, resolves it through
`fsResolveBytes()`, stats it, rejects a directory with `-EISDIR`, and passes
the validated archive file slice directly to `loadElf64Kernel()`. There is no
staging buffer for the ELF because the bytes already live in kernel rodata.
The argv array uses the same bounded `ElfArg` copying as before. The old
`loadElf64User()` reader remains available for the partial-image loader test,
but normal user spawn no longer touches a user image pointer. The existing
`tools/fixtures/parent.S` fixture was updated to spawn `bin/child` by path; a
bad path pointer still returns `-EFAULT`, and `test-elf` stays green.

## Orphans, descriptors, and the idle task

When a user task exits, `taskTerminateCurrentInTrap()` closes its descriptors,
records `tsDone` and `exitStatus`, wakes any waiter, and reparents its children
to task 0, the boot kernel task. Task 0 never calls `SYS_WAIT`, so without a
policy those orphaned zombies would pin task slots forever. Katana makes the
policy explicit in two small pieces:

- `taskReapOrphans()` (`src/tasks.nim:428`) scans for `tsDone` user tasks with
  `parentId == 0`, reaps them, and increments the `orphanReaps` audit counter.
- `tasksInit()` installs `taskIdleReapHook` with `setTimerIdleHook()`. The
  kernel idle loop (`src/timer.nim:391`) calls that hook before going back to
  sleep, so finished orphans are reclaimed when the system is idle.

`tools/fixtures/orphan.S` spawns `bin/child` by path and immediately exits
with status 5 without waiting. The kernel test reaps the orphan parent,
yields until the child finishes, calls `taskReapOrphans()`, and verifies that
exactly one orphan was reaped, the task count is back to one, and frames and
descriptors returned to baseline. The child still prints its argv, proving it
really ran before becoming a zombie:

```text
ELF: child argv=fsprobe,spawned
FS: probe spawn ok
FS: probe ok
ELF: child argv=orphan,kid
```

The filesystem probe also leaves one descriptor open on purpose. After the
probe exits, `fsOpenHandleCount() == 0` proves termination closed it.

## Running it

```sh
just build
just check-elf
just test-fs
just test-elf
just check && just test-all
```

Observed `just test-fs` result:

```text
  ok    positive: archive validation, VFS errors, ring-3 fd/dir syscalls, path spawn, orphan reap (build/serial-fs-1.bin)
fs: all variants passed
```

Observed serial stream from `build/serial-fs-1.bin`:

```text
KATANA: BOOT OK
FS: malformed cases=21
FS: probe stat ok
FS: probe read ok
FS: probe path ok
FS: probe errors ok
FS: probe dir ok
ELF: child argv=fsprobe,spawned
FS: probe spawn ok
FS: probe ok
ELF: child argv=orphan,kid
FS: summary malformed=21 entries=9 opens=6 reads=3 dirReads=5 spawns=2 orphans=1
KATANA: FS OK
```

The summary counters are checked against `userAuditSnapshot()` deltas in
`src/fstest.nim`: the probe performs six successful opens, three reads, five
closes, one stat, five getdents calls returning five entries, eight filesystem
errors, two bad user copies, one path spawn, two spawn failures, one blocking
wait and reap, and the orphan fixture adds the second successful user spawn.
The end-of-test checks also require free frames to return to baseline, the task
table to contain only task 0, all stack canaries intact, and `TSS.rsp0` cleared
for the boot task.

## What was verified and what was not

Verified under QEMU/OVMF:

- The embedded 32,037-byte, nine-entry initramfs validates at boot; twenty-one
  malformed variants (short/oversized header, magic, version, entry count,
  table offset, total size, entry type, empty/too-long/leading-slash/no-NUL/
  dot/dotdot/double-slash/trailing-slash paths, duplicate path, missing parent,
  nonzero directory data, and out-of-range file data offset/length) are
  rejected with exact errors and no state change.
- Path normalization and traversal handle root, clamping `..`, `.` and
  duplicate slashes, relative paths, and distinguish `ENOENT`, `ENOTDIR`,
  `EINVAL`, and `ENAMETOOLONG`.
- The fixed per-task descriptor table supports open/read/EOF/close, rollback
  after a failed copy, `EISDIR` on reading a directory, `ENOTDIR` on getdents
  over a file, directory batching/cursor advancement, `EMFILE` exhaustion, and
  handle cleanup.
- Ring-3 code can open/read/close/stat/getdents, spawn `bin/child` by path,
  block in `SYS_WAIT`, receive exit status 42, and reap it. Spawn reports
  `-ENOENT` for a missing path, `-EISDIR` for a directory, and `-EFAULT` for an
  unmapped path pointer.
- Exiting parents reparent children to task 0; the idle hook reaps the
  finished orphan, increments the orphan audit counter, and returns every
  frame and task slot to baseline.

Not implemented or verified:

- Writable filesystems, block-device-backed storage (the initramfs is embedded
  in kernel rodata, not read through `virtio-blk`), permissions, ownership,
  timestamps, symlinks, hard links, or `SYS_SEEK`.
- Per-process working directories or `SYS_CHDIR`; relative paths currently
  resolve at the archive root.
- `fork`/`exec`, `SYSCALL`/`SYSRET`, FPU state, SMP-safe descriptor/task
  locking, or a user-visible shell.
- A real init process; task 0 is the idle reaper and the kernel still halts
  after self-tests.

## Summary

1. `tools/boot/build-initramfs.sh` and `mkinitramfs.py` build a deterministic
   `KATFS1` archive that `src/boot/initramfs.S` embeds in `.rodata`.
2. `src/fs.nim` validates the archive completely before publishing it,
   normalizes user paths against the root, resolves directories component by
   component, and provides node stat/data access plus a fixed per-task
   descriptor table with bounded read and directory batches.
3. `src/usermode.nim` adds `SYS_OPEN`, `SYS_READ`, `SYS_CLOSE`, `SYS_STAT`,
   and `SYS_GETDENTS` with kernel bounce buffers and errno mapping, and changes
   `SYS_SPAWN` to take a path into the initramfs.
4. `src/tasks.nim` and `src/timer.nim` close descriptors on termination and
   reap finished orphaned user tasks from the idle loop, with audit counters.
5. `src/fstest.nim` and `tools/boot/test-fs.sh` prove the validation, model,
   ring-3 syscall, path-spawn, and orphan paths under QEMU.

## Things to try

- Flip one byte in `build/initramfs.img` (or compile with a temporary fixture
  path containing `..`) and run `just test-boot`. Which validation error fires
  first, and does the kernel still reach `KATANA: BOOT OK`?
- Open `/data/hello.txt` normally, then change `SYS_READ`'s bounce buffer to
  pass the user pointer directly to `fsReadForTask()`. Run `just test-fs` with
  a bad user buffer: what happens to the file offset after the `-EFAULT`?
- Make `fsGetDentsForTask()` advance the cursor by `maxEntries` instead of the
  number of entries actually written. Walk `/data` one entry at a time; where
  does the listing skip or stop?
- Spawn `bin/orphan` from a user program and exit the parent immediately
  instead of waiting. Which task ID gets the orphan, and when does
  `orphanReaps` change if you remove the hook from `timerIdleLoop()`?
- Add a `SYS_CHDIR` that stores an `int` node index per `Task` and resolve
  relative paths from it. Which normalization case (`..` above the working
  directory) changes behavior?
