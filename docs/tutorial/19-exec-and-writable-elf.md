# 19. Replacing the Program: `exec` and Executables on a Writable Disk

After milestone 18 the shell could copy any bytes onto the KATFS2 data disk and
read them back after a reboot. There was still a strange gap between *storing*
a program and *running* it. `run` went through `SYS_SPAWN`, and the only loader
path took a contiguous pointer into the initramfs archive via `fsNodeData()`.
A file on the writable disk had no such pointer: it lives in sectors behind
`virtio-blk`. You could `cp /bin/execprobe /work/execprobe`, but
`run /work/execprobe` failed because the spawn path refused writable nodes.

This milestone answers two questions at once:

1. How do you load an ELF from a file whose bytes are not contiguous in kernel
   memory, without a heap?
2. How does a running process replace its own image with a different program —
   and what happens to its descriptors, working directory, and the old address
   space if the load fails halfway through?

The answer adds a file-backed `ImageReader` to the existing loader and an
in-place `SYS_EXEC` syscall that switches the active address space only after a
complete load succeeds.

## Loading from a file instead of a pointer

`src/elf.nim` already had the right abstraction. `loadElfWithReader()` takes an
`ImageReader` callback:

```text
proc(ctx: pointer, offset: uint64, dst: ptr uint8, length: uint64): bool
```

The loader asks for 64-byte headers, then page-sized chunks of each `PT_LOAD`
segment, copying them into freshly allocated frames of a new `AddressSpace`.
Until now there were only two contexts: a raw kernel pointer (`kernelReader`)
and a ring-3 pointer copied through `uaccess` (`userReader`).

The new path lives in `src/fs.nim:fsNodeReadAt()`. It resolves the two kinds of
VFS node the kernel already knows about:

```text
node index
  >= 0   archive (KATFS1) entry: copy directly from the embedded .rodata slice
  <= -2  writable (KATFS2) entry: idx = -2 - node, read sectors via fs2ReadEntry
  -1     root directory: -EISDIR
```

Writable reads go through `fs2ReadEntry()`, which loops over 512-byte sectors
using the existing fixed `ioBuf`; no allocation is needed. `src/usermode.nim`
wraps that in `fsImageReader()` and `loadElfPathForTask()`, then exports the
result through `loadElf64Reader()` in `src/elf.nim`. Both `SYS_SPAWN` and
`SYS_EXEC` call the same `loadElfPathForTask()`, so a program on the writable
disk is loaded by exactly the same validation, W^X, and stack-building rules as
an initramfs program.

The size limits line up neatly: `Fs2MaxFileBytes` is `128 * 512 = 65536`, and
`MaxElfImageBytes` is `64 * 1024 = 65536`. A valid ELF padded to exactly 64 KiB
still loads; a malformed, truncated, or empty file fails before returning an
address space. `src/fs.nim` bounds every read against the node's size, and the
loader checks `fsNodeStat()` before reading.

Error mapping is identical for spawn and exec: `errnoForElf()` maps
`elfImageFault` to `-EFAULT`, `elfReadError` to `-EIO`, `elfOutOfMemory` to
`-ENOMEM`, and malformed/unsupported/oversized images to `-EINVAL`; the path
layer maps missing paths to `-ENOENT`, non-files to `-EISDIR`, and initramfs
write refusals to `-EROFS`.

## What `exec` replaces and what it keeps

`SYS_EXEC` is number 17 and has the same argument shape as `SYS_SPAWN`:

```text
SYS_EXEC(path, argv, argc) -> never returns on success; negative errno on failure
```

It is not `spawn` plus `exit`, because those are observably different:

| State | `SYS_EXEC` |
| :--- | :--- |
| Code, data, stack, page tables | replaced by a fresh `AddressSpace` |
| General-purpose registers | cleared to zero |
| `rip`, `rsp`, initial stack | new ELF entry and loader-built argc/argv stack |
| Task id, parent id | unchanged |
| Working directory | unchanged |
| Open descriptors 0..7 (offset, access, unlinked lifetime) | unchanged |
| Scheduler state and weight | unchanged |

There is no `O_CLOEXEC` yet, so all open descriptors survive `exec`, including
a descriptor whose name was unlinked while open. That is what lets the test
probe keep an inherited data file open across the image replacement.

The ordering in `src/usermode.nim` is the whole safety argument for `exec`:

1. Copy the path and argv from user memory with the existing fault-safe helpers.
   A bad pointer returns `-EFAULT` before any process state changes.
2. Resolve the path and load the complete new ELF into a brand-new
   `AddressSpace` while the old one is still active in CR3.
3. If anything fails, destroy the new address space (the loader already frees
   partial page tables/frames on its own error paths) and return the negative
   errno. The old image, registers, fds, and cwd were never touched.
4. On success, `taskReplaceCurrentAddressSpace()` in `src/tasks.nim` switches
   CR3 to the new root, installs it in the task slot, and destroys the old root
   now that it is inactive. The kernel stack and TSS `rsp0` do not change.
5. Rewrite the live trap frame and let the existing `iretq` return path enter
   the new program.

## Rewriting a trap frame safely

The trap entry path in `src/boot/isr.S` saves registers into a normalized
`ExceptionFrame`, then the handler returns a frame pointer that the assembly
pops before `iretq`. Because the CPU crossed from CPL3, the stack also contains
the user `rsp` and `ss` right after the frame:

```text
frame +   0..119   r15..r8, rbp, rdi, rsi, rdx, rcx, rbx, rax
frame + 120        vector
frame + 128        errorCode
frame + 136        rip          <- new entry point
frame + 144        cs
frame + 152        rflags
frame + 160        user rsp     <- new initial stack pointer (loader result)
frame + 168        user ss
```

`rewriteExecFrame()` zeros the 15 GPRs, sets `frame.rip` to the loader's entry
address, and writes `initialRsp` and `UserDataSelectorRpl3` into the two 64-bit
words after the `ExceptionFrame`. The existing assembly then pops the zeros,
skips vector/error code, and executes `iretq`, landing at the new entry point
on the new stack.

The subtle part is CR3. `frame` points into the task's static kernel stack,
which is mapped in every address space because `createAddressSpace()` copies
all kernel PML4 entries and leaves only user PML4 index 1 private. So switching
CR3 in the middle of the syscall does not unmap the frame, the stack, or the
kernel text that is about to finish the return path. The old user frames can
then be freed immediately.

Why not leave the old address space around until the next scheduler switch?
Because the task keeps running and will eventually exit; the scheduler's exit
teardown destroys `tasks[id].aspace`. Replacing it eagerly keeps exactly one
owned address space per task and avoids leaking the old image if the new
program never asks to exit.

## Testing the boundary, the failure path, and a reboot

The model self-test is `src/exectest.nim` (`KatanaExecTest`). Boot 1 starts from
the kernel test task on a freshly formatted `build/data.img`:

- it copies `/bin/execprobe` (13344 bytes, 27 sectors) from the initramfs onto
  the writable disk as `/work/execprobe` and compares the bytes;
- creates a malformed 64-byte file and a 32-byte truncated ELF, and pads a copy
  of the probe to exactly 65536 bytes;
- compares `fsNodeReadAt()` chunks from the archive and writable copies at
  arbitrary offsets crossing sector boundaries;
- loads the writable, archive, and 64 KiB-padded ELFs through
  `loadElfPathForTask()`, checks every failure errno, and checks frame counts
  return to baseline;
- checks that an `ImageReader` length of `MaxElfImageBytes + 1` is rejected
  with `elfTooLarge`.

Then it runs the freestanding probe in three ring-3 modes:

1. `plain` from `/work/execprobe` through kernel `spawnPathForTask()`.
2. `spawn` from `/work/execprobe`: the probe itself calls `SYS_SPAWN` on
   `/work/execprobe` and waits for the child.
3. `chain` from `/bin/execprobe`: opens `/work/execdata.txt` as fd 3, writes
   `EXECDATA`, seeks to 0, reads the first three bytes (`EXE`, leaving offset
   3), changes directory to `/work`, and attempts six failed `SYS_EXEC` calls:
   missing path (`-ENOENT`), directory (`-EISDIR`), malformed ELF (`-EINVAL`),
   bad path pointer (`-EFAULT`), bad argv pointer (`-EFAULT`), and `argc = 9`
   (`-EINVAL`). After each failure it would exit non-zero if the error did not
   match; after all six it verifies fd 3 is still open at offset 3 (`SYS_SEEK`
   with `SEEK_CUR`) and the cwd is still `/work`, then successfully executes
   `/work/execprobe` with `["after","kept","/work"]`.

The post-exec target verifies its new argv, cwd, and the inherited fd 3, reads
`CDATA` from offset 3, sees EOF next, yields once, prints a marker, and exits 0.

Observed boot 1 serial output:

```text
KATANA: BOOT OK
EXEC: probe argc=2 argv=plain,writable cwd=/
EXEC: probe argc=2 argv=plain,spawned cwd=/
EXEC: spawn status=0
EXEC: failures ok
EXEC: after argc=3 argv=after,kept,/work cwd=/work fd=CDATA
EXEC: phase1 entries=3 usedBlocks=28 spawns=1 execs=1 execFaults=6 waits=1
KATANA: EXEC PHASE1 OK
```

The phase summary checks the audit deltas: exactly one successful `SYS_SPAWN`
from the `spawn` mode, one successful `SYS_EXEC`, six failed execs, one
`SYS_WAIT`, three live KATFS2 entries (`/work`, `/work/execprobe`,
`/work/execdata.txt`), and 28 used blocks (27 for the probe + 1 for the data
file). Temporary malformed/truncated/padded files are unlinked before the
summary, and frames, open descriptors, task slots, stack canaries, and TSS
`rsp0` are all back to baseline.

Boot 2 does not rebuild and reuses the same `build/data.img`. It verifies the
persisted `/work/execprobe` byte-for-byte against the initramfs source, checks
`/work/execdata.txt` still contains `EXECDATA`, executes the persisted probe in
`plain` mode, then runs the `chain`/exec path again and prints:

```text
KATANA: BOOT OK
EXEC: probe argc=2 argv=plain,persisted cwd=/
EXEC: failures ok
EXEC: after argc=3 argv=after,kept,/work cwd=/work fd=CDATA
EXEC: phase2 entries=3 usedBlocks=28 spawns=0 execs=1 execFaults=6 waits=0
KATANA: EXEC OK
```

The host then parses the raw disk and checks both persisted content hashes:

```text
$ python3 tools/boot/katfs2.py check build/data.img \
    --expect-sha256 work/execprobe=<execprobe.elf sha256> \
    --expect-sha256 work/execdata.txt=<EXECDATA sha256>
KATFS2: check ok files=2 dirs=1 usedBlocks=28 freeBlocks=32723
```

The interactive shell test was also extended. After copying the probe to the
writable disk, `run /work/execprobe plain spawned` launches it via `SYS_SPAWN`;
then `run /bin/init` starts a nested shell, the nested shell's
`exec /work/missing` reports `exec: no such file or directory: /work/missing
(errno 2)` and keeps running, and its
`exec /work/execprobe plain replaced` replaces the nested shell process with
the probe. The probe prints its line and exits 0; the outer shell's blocked
`SYS_WAIT` wakes, reaps the child, and prints `run: exit status 0`. Observed
summary:

```text
SHELL: summary rxBytes=340 rxIrqs=339 ringOverflows=0 waitBlocks=26 wakeups=26 consumed=340 chdirs=4 spawns=4 waits=4 fsErrors=2 execs=1 execFaults=1
```

## What was verified and what was not

Verified under QEMU/OVMF:

- File-backed ELF loading works from archive slices and writable KATFS2 nodes;
  chunk reads crossing sector boundaries match byte-for-byte; a valid ELF
  padded to 64 KiB loads; malformed/truncated/empty/directory/oversized inputs
  return the documented errors and leak no frames.
- `SYS_EXEC` copies path/argv safely, rejects bad user pointers with `-EFAULT`,
  and on every failure leaves the calling image, fds, cwd, and frame count
  untouched.
- On success the task keeps its id, parent, cwd, and fd table (including an open
  descriptor's offset); the old image is freed; the new image enters with the
  expected argc/argv stack; yield/exit/wait/reap work normally afterward.
- `SYS_SPAWN` also loads writable KATFS2 files; the shell `exec` builtin reports
  missing-file errors and replaces the shell on success; the probe and data
  file survive a reboot and execute from the same disposable disk.
- The host KATFS2 checker verifies the persisted bytes and block accounting;
  `just test-shell`, `just test-fs`, `just test-fs2`, `just test-elf`, and the
  full `just test-all` suite remain green.

Not implemented or verified:

- `fork`/clone, copy-on-write, process groups, signals, job control, pipes,
  redirection, environment strings, `O_CLOEXEC`/`fcntl`, or `argv[0]`
  synthesis.
- Dynamic linking, relocations, PIE/ET_DYN, ELF interpreters, shared libraries,
  demand paging, or user `mmap`.
- Executing a file whose size exceeds `MaxElfImageBytes` (64 KiB) or one with
  permissions/ownership/timestamps checks — KATFS2 has none yet.
- `SYSCALL`/`SYSRET`, FPU/XSAVE context, SMP, kernel threads, or restarting init
  if it exits.

## Reproducible commands

```sh
just build
just test-exec
just test-shell
just test-fs
just test-fs2
just test-elf
just check && just test-all
```

## Summary

1. `src/fs.nim:fsNodeReadAt()` reads any VFS file node at an arbitrary offset;
   `src/elf.nim:loadElf64Reader()` lets the existing ELF loader consume it
   without staging the image in kernel memory.
2. `src/usermode.nim:loadElfPathForTask()` unifies `SYS_SPAWN` and `SYS_EXEC`;
   `SYS_EXEC = 17` loads a new image into a fresh address space, replaces the
   current one only on success, and rewrites the trap frame for `iretq`.
3. `src/tasks.nim:taskReplaceCurrentAddressSpace()` switches CR3, updates the
   task slot, and frees the old image after it is inactive.
4. `tools/fixtures/execprobe.c`, `src/exectest.nim`, and
   `tools/boot/test-exec.sh` verify model, ring-3, cross-boot persistence, and
   host-side KATFS2 content hashes; the shell test covers the new `exec` builtin.

## Things to try

- Change `rewriteExecFrame()` to leave `rax` set to `SysExec` instead of zero.
  Which test still passes, and why is clearing GPRs a security property rather
  than a cosmetic one?
- Make `SYS_EXEC` load the new address space after switching CR3 to the kernel
  root, then switch back. Trace where the old and new user page tables are
  visible at each step; where would a bug leak frames if a later validation
  failed?
- Delete the `destroyAddressSpace(old)` call in
  `taskReplaceCurrentAddressSpace()` and run `just test-exec`. Which phase and
  which frame-count check catches the leak?
- Write a 64 KiB file that is a valid ELF but has a `PT_LOAD` segment whose
  file bytes extend to the final sector. Why does the loader still work without
  a contiguous kernel buffer, and which function bounds the final short read?
- Run `just test-exec` twice in a row without rebuilding. The second run starts
  from a reset data image created by `just build`; remove the format step in
  `mkimage.sh` and see which probe entry makes boot 1 behave like boot 2.
