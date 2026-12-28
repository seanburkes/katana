# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — fault-safe user copies and ELF process lifecycle

**Learning goal:** make every kernel read or write of user memory recoverable
when the user page is absent or protected, then turn an ELF64 executable image
into an isolated runnable process with argv, an exit status, and wait/reap.
Move from fixed raw byte blobs to real statically linked programs while treating
every ring-3 pointer as hostile input.

**Ordered checkpoints**

1. **Fault-safe user memory seam (`src/uaccess.nim`, recovery hook in
   `src/exceptions.nim`, small assembly helper in `src/boot/` if needed).**
   - Add a typed access-result enum (`uaOk`, `uaFault`, `uaInvalidRange`) and
     bounded `copyFromUser`, `copyToUser`, and NUL-terminated string copy
     helpers. Bounds-check against the user arena, reject supervisor/non-canonical
     addresses and length overflow, and never trust a user pointer by direct
     dereference.
   - Run each copy with interrupts masked so the active address space and page
     tables cannot change mid-copy on this single-CPU kernel. Access page by
     page; if the CPU raises `#PF` while a user-copy operation is active, the
     exception path must recover to the copy's error return instead of printing
     `KATANA: EXC` or halting. Faults outside an active copy stay fail-closed.
   - Document partial-copy semantics: a failed `copyToUser` may leave earlier
     bytes written, while a failed `copyFromUser` returns no usable data.
     Syscalls that expose data (`SYS_WRITE`) copy to a bounded kernel buffer
     first so a bad pointer cannot emit partial output.
   - Replace `validUserRange` and the raw dereference in `SYS_WRITE`: copy up to
     4 KiB across page boundaries into a kernel bounce buffer, emit only after
     a complete successful copy, and return a signed errno-style error on
     failure. Preserve the existing write audit counters plus error counters.

2. **ELF64 parser and loader (`src/elf.nim`).**
   - Parse a length-bounded in-memory ELF64 little-endian x86-64 `ET_EXEC`
     image through an accessor that can read either a kernel pointer (tests) or
     a user pointer through `copyFromUser` (syscall). Validate the ELF header,
     program-header table bounds, entry point, and every `PT_LOAD` segment with
     overflow-safe arithmetic: `p_filesz <= p_memsz`, segment range inside the
     user arena, `p_vaddr mod PageSize == p_offset mod PageSize`, no W+X
     segment, no overlapping mappings or stack-window collision.
   - Load segments into a fresh `AddressSpace`: map fresh owned frames with
     per-page user permissions derived from `p_flags` (writable vs NX), copy
     `p_filesz` bytes, and zero the remainder through `p_memsz` (including
     partial page tails). Reject images with no loadable segment or a bad
     program-header table without leaking frames or tables.
   - Build the initial user stack at a fixed `UserElfStackTop` window (separate
     from the fixed probe layout), mapped writable/NX. Lay out the System V-style
     initial stack: `[argc][argv[0]..argv[argc-1]][NULL]`, with argument strings
     above it and `rsp` 16-byte aligned at the entry point. `envp`/auxv are not
     populated in this milestone. Extend user task setup to accept an explicit
     initial user `rsp` rather than only a stack top.
   - Build the ELF parser and loader with the pinned host clang/lld into
     self-contained kernel test fixtures (a tiny real ELF64 program and a
     malformed-image corpus) using fixed user VAs, freestanding flags, and no
     FP/SIMD. Acceptance depends on loading actual toolchain-linked ELF images,
     not hand-built header bytes alone.

3. **Process lifecycle, argv delivery, and syscalls (`src/tasks.nim`,
   `src/usermode.nim`, `src/scheduler.nim`).**
   - Record per-task `exitStatus` and `parentId`; task IDs are process IDs.
     Keep user tasks in a zombie/done state until reaped: address space teardown
     still happens as soon as the scheduler switches away, but the task slot and
     exit status remain until `taskReap`. Preserve existing kernel-task slot
     reuse; update existing user-test helpers to reap their tasks. Reject or
     define waiting on non-children; reparent live children to task 0 if a
     parent exits first.
   - Syscall ABI additions (existing register convention `rax` number,
     `rdi/rsi/rdx/rcx` arguments, `int 0x80`):
     - `SYS_WRITE = 1`: bounce-buffered user copy to COM1, returns byte count
       or negative errno.
     - `SYS_EXIT = 2`: `rdi` is the full 64-bit status; record it and mark the
       user task zombie/done. User faults also terminate the task with a
       documented fault-status encoding (e.g. high bit set plus vector).
     - `SYS_YIELD = 3`: unchanged.
     - `SYS_WAIT = 4`: `wait(pid, statusOutVa)`; only direct children, block
       the caller through the scheduler if the child has not exited (no busy
       spin), copy the child's status to user memory with `copyToUser`, reap
       the child, and return its pid or a negative errno. A bad status pointer
       fails without killing the kernel.
     - `SYS_SPAWN = 5`: `spawn(imageVa, imageLen, argvVa, argc)` loads an ELF
       image from the caller's address space, copies bounded argv strings into
       kernel-owned storage, creates a child process with the given initial
       stack, and returns the child pid or a negative errno. Treat this
       buffer-based spawn as a bridge until a filesystem exists; document it as
       temporary rather than the final path-based API.
   - Define signed errno-style return values (e.g. `-EFAULT`, `-EINVAL`,
     `-ECHILD`, `-ENOMEM`) while keeping the existing `SysErr` value meaningful
     for unknown syscalls. Add spawn/wait/reap/error audit counters and serial
     summary lines.

**Checkpoints / increments**

- Increment A: `src/uaccess.nim`, kernel `#PF` recovery during active copies,
  migrated `SYS_WRITE`, and the fault-safe copy self-test; all existing suites
  remain green.
- Increment B: ELF64 validation/loader, fixture build and malformed corpus,
  initial argv stack, and `taskSpawnUser` explicit initial `rsp`.
- Increment C: exit status, zombie/reap state, blocking wait/wake, `SYS_EXIT`/
  `SYS_WAIT`/`SYS_SPAWN`, and a parent ELF spawning a child ELF that prints
  argv and returns a checked status.

**Reproducible commands**

```sh
just build
just check-elf
just test-uaccess
just test-elf
just check && just test-all
```

Add executable `tools/boot/test-uaccess.sh` and `tools/boot/test-elf.sh` with
matching `just test-uaccess` / `just test-elf` targets so `just test-all`
discovers them.

**Acceptance criterion**

`just test-uaccess` proves: a multi-page user copy succeeds; unmapped,
read-only, supervisor, non-canonical, zero-length, and wrapping ranges are
handled correctly; a real kernel-mode `#PF` during an active user copy recovers
to the error path and execution continues; ordinary kernel exceptions still
fail closed; `SYS_WRITE` with a bad user pointer returns an error without
partial serial output or kernel failure; all pre-existing user-mode tests still
pass.

`just test-elf` proves: a real toolchain-linked ELF64 program loads into a fresh
address space, receives `argc`/`argv` on its initial stack (checked byte for
byte), executes at its ELF entry point, and uses syscalls with the expected
ABI. It spawns an embedded child ELF with argv, the child prints its argv and
exits with status 42, the parent blocks in `SYS_WAIT`, receives child pid and
status 42 through a user pointer, prints a confirmation, and exits with status
7. The kernel harness observes the parent's status 7, verifies the child was
reaped, addresses spaces and frames return to baseline, task slots are reusable,
CR3 is back on the kernel root, stack canaries are intact, and `TSS.rsp0` is
cleared. The malformed ELF corpus is rejected with errors and zero frame
leaks; invalid user pointers in spawn/wait arguments return `-EFAULT` without
killing the kernel; wait on a non-child returns an error; a fault-killed child
reports the documented fault status. Normal boot remains exactly one
`KATANA: BOOT OK`, and every existing test suite stays green.

**Verification checks**

- `tools/check/check-elf.sh` still passes with no FP/SIMD operands in kernel
  executable code, no undefined symbols, no TLS, and no W+X segments.
- Test fixtures are built from source with the pinned clang/lld and linked at
  fixed user VAs; ELF validation tests include both positive and negative
  images.
- Test scripts assert exact serial diagnostics and counts, leave QEMU halted
  after the success marker, and fail on unexpected `KATANA:` diagnostics.
- `just test-paging`, `just test-tasks`, `just test-sched`,
  `just test-exceptions`, `just test-user`, and the rest of `just test-all`
  remain green.

**Out of scope**

- Filesystem or initramfs-backed path spawn, open/read/write file syscalls,
  file descriptors, `ls`/`mkdir`/`cp`/`rm`, and shell work.
- Dynamic linking, PIE/ASLR, shared libraries, interpreters, or ELF relocations.
- `fork`/COW, `exec` replacing an address space, threads, process groups,
  sessions, signals, POSIX status encoding, and core dumps.
- Demand paging or lazy segment loading; every mapped segment is resident at
  load. Guard pages, heap/`brk`/`mmap`, or a user allocator.
- `SYSCALL`/`SYSRET`, XSAVE/FPU/SIMD state, PCID/TLB shootdowns, and SMP.
- `envp`/auxv, a user init process, or automatic orphan reaping beyond task-0
  reparenting.

## Later
