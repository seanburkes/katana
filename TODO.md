# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone: `exec` and executing ELF binaries from writable KATFS2

**Learning goal:** replace a running user process image in place with a freshly
loaded ELF from any VFS file, including a program persisted on the writable
`KATFS2` data disk. Today `SYS_SPAWN` can only stream contiguous read-only
initramfs archive slices through `fsNodeData`; this milestone generalizes ELF
loading to file-backed readers, adds `SYS_EXEC` with atomic failure semantics,
and proves that an ELF copied to the writable disk survives a reboot and runs.

### Ordered checkpoints

1. **File-backed ELF loading from any VFS node**
   - Add a file-node reader path in `src/fs.nim` (for example
     `fsNodeSize`/`fsNodeReadAt`) that serves archive files from their
     contiguous image slice and writable `KATFS2` files through bounded sector
     reads, with exact bounds/IO error reporting. Keep read-only initramfs
     behavior unchanged.
   - Load ELF through the existing `ImageReader` callback in `src/elf.nim` using
     that reader, without requiring the whole file to be contiguous in kernel
     memory and without allocating a new kernel heap. Check the file size before
     parsing (`MaxElfImageBytes` is 64 KiB, matching `Fs2MaxFileBytes`), reject
     directories and oversized/empty files with exact errors, and make every
     failure path free every frame/page table from the partially built address
     space.
   - Route both `SYS_SPAWN` (`spawnPathForTask`) and the new exec path through the
     same file-backed loader so `run` can launch a persisted ELF from the
     writable layer as well as initramfs programs. Map loader/read failures to
     the existing `errnoForElf`/`errnoForFs` ABI (`-EINVAL`, `-EFAULT`, `-ENOMEM`,
     `-EISDIR`, `-ENOENT`, `-EIO`, etc.) and document the exact mapping.

2. **`SYS_EXEC` ABI and in-place address-space replacement**
   - Add `SYS_EXEC = 17` with the same argument shape as `SYS_SPAWN`:
     `exec(path, argv, argc)`. Copy the path and argv with existing
     user-copy helpers before touching process state; reject bad user
     pointers with `-EFAULT`, too many/too-long arguments with the existing
     spawn errors, and missing/non-regular/malformed targets with the
     documented errnos.
   - Build the new `AddressSpace` and initial stack (existing System V-like
     argc/argv/NULL layout) while the old address space is still active. On any
     failure, destroy the new address space and return the negative errno with
     the caller's old image, registers, fds, and cwd completely unchanged.
   - On success, install the new image atomically from the syscall trap frame:
     switch CR3 off the old root, update the task's stored address space, destroy
     the now-inactive old root, and rewrite the return frame to the new entry
     point/initial `rsp` with general-purpose registers cleared to defined
     values. The task keeps its id, parent, scheduler state/weight, cwd, and fd
     table (console fds 0..2 and open file fds, including offsets and unlinked
     open-file lifetimes); there is no `O_CLOEXEC` in this ABI. Preserve the
     no-FP policy (`CR0.TS` stays set).
   - Keep exec single-threaded and trap-only: no kernel/boot-task exec, no
     scheduler teardown of the old image, and no changes to the running task's
     kernel stack/TSS `rsp0`. Add task-layer helpers and audit counters
     (`execs`, `execFaults`, error paths) and verify the trap-return path still
     uses the existing `iretq` frame after CR3 replacement.

3. **Shell and user fixtures**
   - Add a freestanding fixture such as `tools/fixtures/execprobe.c` (or
     equivalent) that runs via `run`, verifies its initial argc/argv and cwd,
     checks an inherited open fd/offset across exec, tests failed execs
     (missing path, directory, malformed ELF, bad path/argv pointer) while
     continuing normally, then successfully execs a target fixture with new
     arguments. Add a small target fixture if needed; existing
     `tools/fixtures/child.S` can serve as a simple argc/argv target.
   - Add a shell `exec <path> [args...]` builtin to `tools/fixtures/init.c`
     that reports an error and keeps the shell on failure, and replaces the
     shell on success. Keep `run` using `SYS_SPAWN` and update `help`.
   - Pack the new fixture(s) into the initramfs (`build-elf-fixtures.sh`,
     `build-initramfs.sh`) and update initramfs entry-count/archive-size
     assertions in the existing filesystem/shell tests.

4. **Self-tests: model, ring-3, and cross-boot persistence**
   - Add `src/exectest.nim` with a compile-selected `KatanaExecTest` variant
     (and, if useful, a `src/execprobe` ring-3 fixture driven by it). Cover:
     - successful file-backed ELF load from a writable `KATFS2` file and from
       the initramfs, including a file at the 64 KiB size boundary and
       rejection of an oversized/malformed/truncated image;
     - `SYS_EXEC` success: old image frames freed, new image mapped with W^X
       permissions, entry/`rsp`/argc/argv correct, cleared GPRs, same task id
       and parent, cwd and all open fd offsets preserved (including an fd to an
       unlinked open file), scheduler/preemption still works, and normal
       `SYS_EXIT`/`SYS_WAIT` reaps the task with the new image's status;
     - `SYS_EXEC` failures leave the old image/register file/fds/cwd and frame
       counts untouched, with exact errno and stack canary/TSS checks;
     - `SYS_SPAWN` from a writable path succeeds with the same file-backed
       loader and descriptor/lease baselines stay clean.
   - Add `tools/boot/test-exec.sh` and `just test-exec` using a fresh formatted
     `build/data.img` built once for two boots: boot 1 copies an ELF fixture to
     the writable disk (via shell `cp` and/or the test), executes it through both
     `run`/`SYS_SPAWN` and `exec`/`SYS_EXEC`, and leaves it plus a marker file;
     boot 2 remounts the same data disk, verifies the persisted file bytes/size,
     and executes the persisted ELF again. The host verifies the raw image with
     `tools/boot/katfs2.py check --expect-sha256` (or an equivalent exact hash
     check) so the persisted program is proven unchanged. Do not perturb the
     fixed entry/file counts asserted by `test-fs2`; each suite starts from its
     own freshly formatted disk.
   - Extend `test-shell.sh`/transcript coverage for copying an ELF to `/work`
     and running it, plus shell `exec` success/failure behavior, while keeping
     `test-fs`, `test-fs2`, and every existing suite green.

5. **Documentation and contract**
   - Update `docs/phase0-contract.md`: `SYS_EXEC = 17` syscall table/ABI,
     file-backed ELF loader and error mapping, exec fd/cwd/register semantics,
     KATFS2 executable-file size limit (64 KiB), initramfs entry count, and the
     `just test-exec` interface-contract row.
   - Add `docs/tutorial/19-exec-and-writable-elf.md` from observed serial
     output, addresses, register/trap-frame state, frame accounting, and
     host-side disk checks. Include the persistence and failed-exec
     experiments.
   - Reset this file to `## Next milestone — not yet specified`.

### Reproducible commands

```sh
just build
just test-exec
just test-shell
just test-fs2
just test-fs
just check && just test-all
```

### Acceptance criterion

- A program ELF copied onto the writable `KATFS2` disk with the shell (`cp
  /bin/<probe> /work/<probe>`) runs from that path in the same boot via `run`
  (`SYS_SPAWN`) and via `exec` (`SYS_EXEC`); after rebooting QEMU with the same
  data disk, the persisted ELF still runs and prints its deterministic
  argv/cwd/fd checks.
- Failed `exec` of a missing path, directory, malformed ELF, or faulting user
  pointer/argv returns the documented negative errno and leaves the calling
  program and its state intact; successful `exec` preserves task identity,
  cwd, and open descriptors while freeing the old image.
- `just test-exec` prints `KATANA: EXEC OK` once (phase markers for both boots),
  the host image check confirms the persisted ELF hash, and `just test-all`
  remains green.

### Verification checks

- Loader rejects malformed/truncated/oversized ELF and directory/empty inputs
  with exact errors and zero leaked address-space frames; archive and writable
  file reads return identical bytes at chunk boundaries.
- Exec failure paths restore baseline frame counts, stack canaries, TSS
  `rsp0`, open-fd counts, and cwd; exec success accounts old address-space
  teardown, reaches the new entry with the expected stack layout and cleared
  registers, and returns to the normal scheduler/trap-return path.
- Two-boot persistence proves the program bytes on the raw KATFS2 image match
  the fixture hash and execute on a fresh QEMU boot; existing smoke boot,
  `test-fs2` counts, and all hardware/queue/DMA-lease baselines are unchanged.

### Out of scope

- `fork`/`clone`, COW/eager address-space duplication, `execve` environment
  variables, `argv[0]` synthesis, `O_CLOEXEC`/`fcntl`, signals, job control,
  pipes/redirection, or shell scripting.
- Dynamic linking, relocations, ELF interpreters/PIE/ET_DYN, shared libraries,
  demand paging, user `mmap`, or writable executable mappings.
- FPU/XSAVE state, `SYSCALL`/`SYSRET` fast syscall path, SMP-safe locking, or
  kernel threads/init restart after exit.
- KATFS2 format changes, rename/link/symlink, `rmdir`, permissions, journaling,
  block caching, or files larger than the existing 64 KiB limit.

## Later

- `fork`/COW process creation, fast system-call path, FPU state, and SMP-safe
  descriptor/task/filesystem locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
