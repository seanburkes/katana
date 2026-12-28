# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone: `fork` and copy-on-write address spaces

**Learning goal:** duplicate a running ring-3 process so parent and child
resume at the same instruction with private virtual memory, while sharing
physical pages copy-on-write until either side writes. This introduces real
frame ownership (reference counts), user PTE software state, write-fault
handling for both ring-3 stores and kernel `uaccess` copies into user memory,
and the process semantics that shell pipelines, redirection, and job control
will later build on: shared open-file descriptions, inherited cwd, task
identity/parenting, and wait/reap behavior.

### Ordered checkpoints

1. **Frame reference accounting and release semantics**
   - Add per-frame ownership metadata to `src/memory.nim` for tracked frames.
     `allocFrame()` returns a frame with reference count 1; add explicit
     retain/release primitives (`retainFrame`, `releaseFrame`, and read-only
     diagnostics such as `frameRefCount`) with overflow checked and invalid
     aligned/reserved/DMA-leased frames rejected. `releaseFrame()` returns the
     frame to the free pool only when the last reference drops; `freeFrame()`
     must refuse to free a frame whose reference count is not exactly 1 so
     accidentally freeing a shared leaf fails closed.
   - Initialize/clear reference metadata with the existing bitmap in
     `memoryInit`/reservation paths, define `freeFrameCount()` consistently
     (frames with at least one live reference), and preserve existing
     double-free, zeroing, alignment, and DMA-lease rejection behavior.
   - Update address-space teardown in `src/paging.nim` so user leaf mappings
     are released through the reference-counted API, while private
     page-table pages and address-space roots remain exclusively owned and
     freed normally. Every loader/exec/task failure path that destroys a
     partially built or old address space must keep frame accounting exact.

2. **Copy-on-write address-space cloning and write-fault resolution**
   - Add a paging operation that clones a user address space from a parent:
     copy only the private user PML4 subtree (index 1), allocate distinct
     intermediate page tables, and retain every present user leaf frame.
     Writable leaves become shared read-only in both parent and child and get
     a software COW PTE flag (for example bit 9, explicitly defined and
     excluded from physical-address extraction/validation); original
     read-only leaves (code/rodata) stay shared without the COW flag and keep
     their executable/read-only permissions. Kernel PML4 entries are shared
     exactly as `createAddressSpace()` already does; no page-table page is
     ever shared.
   - Flush the parent's TLB entries for every PTE whose writable bit was
     cleared before returning to user mode; the child is not active so its
     translations need no flush. On any clone failure, tear down the partial
     child (releasing only its retained references), restore parent PTE
     permissions/COW bits and invalidate affected parent translations so a
     failed fork leaves the parent's memory behavior unchanged, and leak no
     frames/refcounts.
   - Resolve COW on a user write fault in the exception/user-fault path:
     match vector 14 with error-code Present+Write+User, `CR2` in the user
     arena, current task a ring-3 user task with its address space active,
     and a present user non-writable PTE carrying the COW flag. Allocate a
     fresh frame, copy the full 4 KiB page through the HHDM, install it with
     writable restored (preserving NX/cache/user and clearing COW), invalidate
     that page's TLB entry, and release the old shared frame. Retry the
     faulting instruction without terminating the task. On allocation failure
     leave the PTE unchanged and terminate only the faulting task with a
     deterministic fault status and no leaked references.
   - Writes to read-only non-COW pages (such as executable code) and absent
     pages keep the existing fatal ring-3 fault behavior. Handle ring-0 write
     faults into user COW pages from `uaccess` paths (`SYS_READ`/`SYS_GETCWD`/
     `SYS_GETDENTS`/any `copyToUser` destination): break COW and retry the copy
     before the existing fixup-to-`-EFAULT` recovery, or if resolution fails
     let the existing fault-fixup path report `-EFAULT` without a partial PTE
     update. Do not let COW handling weaken the fail-closed kernel-fault rule
     outside user writes.

3. **`SYS_FORK = 18` task semantics and shared open-file descriptions**
   - Add `SYS_FORK = 18` to the `int 0x80` ABI with no arguments: parent
     returns the child's positive `TaskId`, child returns 0, and any failure
     returns a negative errno to the parent only. Use the existing resource
     error convention (`-ENOMEM` for frame, task-slot, or description-table
     exhaustion; define any other exact mapping and document it). `fork` is
     callable only from a ring-3 user task in syscall trap context; reject
     invalid contexts without side effects. Add audit counters for successful
     forks, failed forks, COW breaks, and COW failures without changing the
     meaning of existing `spawns`/`execs` counters.
   - Add a task-layer fork helper that reserves a task slot and its static
     kernel stack/canary, clones the live parent syscall trap frame (all
     general-purpose registers, `rip`, `rflags`, user `rsp`, `cs`, `ss`) onto
     the child stack at the normal TSS `rsp0` layout, sets the child frame's
     `rax=0`, sets the parent's return `rax=pid`, inherits the parent's
     scheduler weight/policy accounting via `schedPolicyOnSpawn`, sets
     `parentId=parent`, inherits cwd, and marks the child `tsReady` only after
     every resource is installed. Parent state stays `tsRunning`; its other
     registers/stack frame/mappings are not altered except for the fork return
     value and COW read-only markings. The child resumes after `int 0x80` on
     the shared user stack and can `SYS_EXIT`/`SYS_WAIT`/`SYS_EXEC` normally;
     parent exit reparents children to task 0 and orphan reaping works.
   - Redesign the VFS descriptor table in `src/fs.nim` around shared
     open-file descriptions with reference counts (fixed-capacity, no heap):
     each description holds `node`, `offset`, and `access`; task fd slots
     (0..7 console/file semantics as today) reference descriptions. Fork
     duplicates the task's fd slots and increments description references, so
     parent and child share offsets and an unlinked file's FS2 tombstone lives
     until the last description closes. `SYS_READ`/`SYS_FWRITE`/`SYS_SEEK` in
     one process advance the shared offset seen by the other; `close`/exit
     decrements only that task's reference, and FS2 entry retention/release
     happens once per description rather than once per fd. Keep `exec`
     descriptor preservation and existing close-on-exit behavior; extend the
     task↔fs hooks with fork/rollback support and a bounded description pool
     with exact exhaustion errors and `fsOpenHandleCount()` accounting.
   - Make fork atomic under the scheduler/IRQ lock: clone the address space
     and fd/cwd state, reserve the task slot, and publish the child as ready
     only when all steps succeed. On failure unwind in reverse order (close
     child fd references, clear child cwd, destroy the cloned address space
     releasing retained frames, release the task slot, restore any parent COW
     modifications) leaving parent state, frame counts, task slots, stack
     canaries, TSS `rsp0`, and open-description counts exactly at baseline.

4. **Ring-3 fixtures, kernel model tests, and shell integration**
   - Add a freestanding fixture such as `tools/fixtures/forkprobe.c`
     (existing `-mcmodel=large -mgeneral-regs-only` fixture flags, packed into
     the initramfs with entry-count/size assertions updated) that exercises:
     - parent/child return values from `SYS_FORK`, execution after fork with
       inherited argc/argv/cwd, and independent cwd changes;
     - COW isolation on both data and stack pages: child changes globals and
       stack locals and parent observes pre-fork values (and vice versa),
       read-only code stays executable/shared, and multiple/nested forks share
       a page until each process writes;
     - `uaccess` COW path: after fork, `SYS_GETCWD` and `SYS_READ`/file reads
       copy into the COW stack/data page and succeed;
     - shared open-file description: fork with an open descriptor (including
       an unlinked `/work` file), child advances offset and parent sees the
       advance, one side closes while the other still reads, and FS2 tombstone
       lifetime/release is correct;
     - fork + exec: child calls `SYS_EXEC` successfully while parent waits and
       reaps; failed `SYS_EXEC` in the child leaves the child alive and the
       parent unaffected; fork failure paths return exact errnos without
       corrupting the parent;
     - child fault/exit containment, wait/reap status, orphan reparenting, and
       the existing no-FP `#NM` policy still terminating only the offending
       task.
   - Add `src/forktest.nim` with a compile-selected `KatanaForkTest` variant
     covering allocator refcount/release edges (double release rejected,
     overflow rejected, DMA-leased frame release rejected, frame baseline
     restored), model clone/COW/PTE flag/refcount/TLB expectations, partial
     clone failure cleanup, task-slot/description exhaustion, and ring-3
     fixture execution. Verify parent/child page-table roots differ while
     kernel entries match, private intermediates are not shared, COW breaks
     produce a fresh physical frame and release the old one, code leaves stay
     shared/read-only, stack canaries/TSS `rsp0`/CR3 invariants hold, and
     parent/child teardown in either order returns all frames, tasks, fds,
     and descriptions to baseline.
   - Add `tools/boot/test-fork.sh` and a `just test-fork` target following the
     existing self-test scripts: build with `-d:KatanaForkTest=1`, boot under
     QEMU, require deterministic `FORK:` diagnostics plus exactly one
     `KATANA: FORK OK`, fail on panic/boot-fail/other-suite diagnostics or
     timeout, and keep the shell able to launch the fixture with `run`.
     Update any initramfs entry-count/size expectations in existing tests and
     keep `test-shell`/`test-exec`/`test-fs`/`test-fs2` green.

5. **Documentation and contract**
   - Update `docs/phase0-contract.md`: frame reference-count/COW PTE rules,
     software COW flag, user and kernel-uaccess `#PF` resolution, `SYS_FORK =
     18` ABI/errno/task semantics, shared open-file descriptions, initramfs
     entry count, and the `just test-fork` interface-contract row. Note that
     `exec` frees/releases the old image's references without disturbing a
     parent or sibling sharing those frames, and that FP/SIMD remains
     unsupported.
   - Add `docs/tutorial/20-fork-and-cow.md` from observed serial output,
     actual PTE flags, physical frame numbers/refcounts, CR3 roots, trap-frame
     values, and frame/fd accounting. Explain the crux (what does it mean for
     two processes to have the same virtual memory?), build diagrams for the
     shared leaf/private page-table hierarchy, COW fault path, shared
     open-file description, and failure unwind; include reproducible commands,
     verified/not-verified list, summary, and experiments.
   - Reset this file to `## Next milestone — not yet specified` once complete.

### Reproducible commands

```sh
just build
just test-fork
just test-exec
just test-shell
just test-fs
just test-fs2
just check && just test-all
```

### Acceptance criterion

- A ring-3 fixture uses `SYS_FORK`, receives 0 in the child and a positive
  task id in the parent, and both run to completion with correct wait/reap
  statuses. After fork, writes in either process are invisible to the other
  on data and stack pages, read-only code remains shared and executable, and
  `uaccess` syscalls writing into COW user pages succeed; after both processes
  exit/reap, frame counts, refcounts, open descriptions, task slots, and stack
  canaries return to baseline.
- Parent and child share an open-file description's offset and unlinked-file
  lifetime; closing/exiting one leaves the other's descriptor valid. Fork +
  `exec` works, child faults only kill the child, and fork failures return
  exact errnos with no leaked frames, task slots, or file descriptions.
- `just test-fork` prints deterministic `FORK:` lines and exactly one
  `KATANA: FORK OK`; host-side/ELF checks remain clean and `just test-all`
  stays green.

### Verification checks

- Allocator: `allocFrame` starts at refcount 1; retain/release transitions
  are exact; double release, refcount overflow, and release of reserved,
  unaligned, or DMA-leased frames are rejected; freeing a shared leaf via the
  exclusive path fails closed; `freeFrameCount` returns to its pre-test value.
- Paging/COW: cloned writable leaves are present, user, non-writable, COW
  marked, and retained in both spaces; read-only code leaves are shared
  without COW; parent TLB entries are invalidated; COW break maps a new frame
  with preserved W^X/NX/cache permissions, releases the old reference,
  invalidates the TLB, and non-COW read-only/absent faults still fail closed.
- Task/fs: child frame matches parent except `rax=0`; parent frame gets the
  child id; child has its own kernel stack/canary and TSS `rsp0`; scheduler
  picks both tasks normally; shared description offsets/tombstones are exact;
  every failure and teardown path restores all baselines.
- Regression: `just check && just test-all` pass, existing `test-exec`,
  `test-fs2`, `test-shell`, `test-elf`, `test-user`, and `test-uaccess`
  counters/diagnostics are unchanged except for intentional new audit fields.

### Out of scope

- `vfork`/`clone` flags, threads/shared address spaces, copy-on-read/demand
  paging, user `mmap`/`brk`/heap growth, swap, or page replacement.
- Pipes, redirection, `dup`/`dup2`/`fcntl`, `O_CLOEXEC`, process groups,
  sessions, signals, job control, background shell syntax, environment
  strings, or `argv[0]` synthesis.
- Fast `SYSCALL`/`SYSRET`, FPU/XSAVE or `#NM` policy changes (`CR0.TS` stays
  set), SMP-safe locking/multicore, or kernel threads.
- Dynamic linking, relocations, PIE/ET_DYN, ELF interpreters, shared
  libraries, permissions/ownership/timestamps, KATFS2 format changes,
  rename/link/symlink/`rmdir`, journaling/crash recovery, or block caching.

## Later

- Fast system-call path, FPU/XSAVE state, and SMP-safe descriptor/task/filesystem
  locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Signals/job control, pipes/redirection, and dynamic linking/ELF interpreters.
