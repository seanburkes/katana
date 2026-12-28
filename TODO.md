# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — Read-only initramfs and filesystem syscalls

**Learning goal:** learn how a kernel turns a validated immutable byte image into
a namespace of files and directories, exposes it through file descriptors, and
loads programs by path without giving up user-pointer safety or ownership
discipline.

**Scope and ordered checkpoints:**

1. Define and generate a bounded, deterministic Katana initramfs archive
   (`tools/boot/build-initramfs.sh` + archive builder) embedded in kernel
   `.rodata` via `src/boot/initramfs.S`. It contains explicit directories and
   files, including the existing child ELF, new filesystem-probe and orphan
   fixtures, and text files for read/stat tests.
2. Add `src/fs.nim`: pure archive validation (header, table, paths, parents,
   data ranges), kernel-side path normalization and traversal (`.`, `..`,
   duplicate/trailing slashes, root-relative resolution), node stat/data
   access, and a fixed per-task descriptor table with open/read/close/stat/
   directory-iteration operations. No dynamic allocation or heap.
3. Extend the `int $0x80` ABI with `SYS_OPEN`, `SYS_READ`, `SYS_CLOSE`,
   `SYS_STAT`, and `SYS_GETDENTS`, using kernel bounce buffers and fault-safe
   user copies. Replace the temporary image-pointer `SYS_SPAWN` with
   path-based `SYS_SPAWN(path, argv, argc)` that resolves the path through the
   initramfs and streams it into the existing ELF loader.
4. Define the orphan policy: when a parent exits, living children are
   reparented to task 0, and the kernel idle loop reaps finished orphaned user
   tasks. Close all task descriptors on termination and expose orphan-reap
   auditing.
5. Add `src/fstest.nim` and `tools/boot/test-fs.sh` proving: malformed archive
   rejection with state unchanged, path normalization and lookup errors,
   descriptor table exhaustion and cleanup, user-mode filesystem syscalls,
   path spawn/wait/reap, orphan reaping, frame/task/task-slot cleanup, and
   stack canaries. Update the existing ELF parent fixture to spawn by path.
6. Update `docs/phase0-contract.md` and write
   `docs/tutorial/16-fs-initramfs.md` from observed output and code addresses.

**Reproducible commands:**

```sh
just build
just check-elf
just test-fs
just test-elf
just check && just test-all
```

**Acceptance criterion:** `just test-fs` passes under QEMU/OVMF with exactly one
`KATANA: BOOT OK` and one `KATANA: FS OK`, the probe's read/stat/directory/
error/path-spawn diagnostics appear once each, and all pre-existing suites stay
green (with `test-elf` updated for path-based `SYS_SPAWN`). No frame, task-slot,
descriptor, or canary leak remains.

**Verification checks:** archive validation mutations return the expected
`FsError` without changing global filesystem state; path and fd model tests
check error code mapping; serial output proves ring-3 open/read/close/stat/
getdents and path spawn/wait/reap; task audit shows expected spawn/wait/reap
and orphan-reap deltas; `freeFrameCount()` returns to baseline; `taskCount()`
returns to 1; `taskAllStackCanariesIntact()` and `tssRsp0() == 0` hold.

**Out of scope:** writable filesystems, block-device-backed storage, inode
numbers/permissions/ownership, per-process working directories (`SYS_CHDIR`),
`fork`/`exec`, `SYSCALL`/`SYSRET`, FPU state, `cp`/`rm`, and a user shell.

## Later
