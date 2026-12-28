# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — user-mode foundation

**Learning goal:** cross privilege boundaries safely. Move from kernel-only tasks
sharing one address space to unprivileged tasks with isolated address-space roots,
a controlled trap/syscall entry, and recoverable user faults.

**Ordered checkpoints**

1. **Address-space objects and TLB seam (`src/paging.nim`).**
   - Add an explicit address-space root type: create a per-space PML4 that shares
     the kernel half and kernel low-half VA arena, but keeps a dedicated user PML4
     slot (index 1, `0x0000008000000000..0x000000FFFFFFFFFF`).
   - Map user pages with the U/S bit propagated through every intermediate level,
     enforce the existing W^X and cache-policy rules, and reject user mappings in
     the kernel root.
   - Add `invalidateRange` and CR3 switch helpers; destroy an inactive address
     space by walking and freeing only its user subtree and owned leaf frames.
   - Model test: two address spaces map the same user VA to different frames and
     observe different contents after CR3 switches; destruction returns every
     frame to the frame allocator.

2. **Task context hygiene and user frames (`src/tasks.nim`, `src/exceptions.nim`).**
   - Add user code/data GDT descriptors (DPL 3), an `int 0x80` syscall gate at
     DPL 3, and per-task TSS `rsp0` updates on every switch into a user task.
   - Extend the saved trap frame for user tasks with the CPU-pushed `rsp`/`ss`
     tail, validate the frame layout with static checks, and add a stack canary at
     the low end of every static kernel stack checked on trap return.
   - Adopt an explicit no-FP/SIMD policy: set `CR0.TS` so any ring-3 x87/SSE/AVX
     use delivers `#NM` until XSAVE state management exists.
   - Preserve existing kernel-task behavior and make teardown free a finished
     user task's address space only after switching CR3 away from it.

3. **Ring-3 entry, syscalls, and user fault containment (`src/usermode.nim`,
   `src/boot/usermode.S`).**
   - Add a minimal syscall ABI: `SYS_WRITE` (validated user buffer to COM1),
     `SYS_YIELD`, and `SYS_EXIT`.
   - Add a user fault hook: ring-3 `#PF`, `#GP`, `#UD`, `#NM`, etc. terminate only
     the offending task, record vector/rip diagnostics, and reschedule instead of
     halting the kernel. Kernel-origin exceptions keep the existing fail-closed
     behavior.
   - Add tiny position-independent user probe/spinner/fault payloads copied into
     mapped user frames.

**Checkpoints / increments**

- Increment A: paging address spaces + CR3/invalidate-range + model test build
  and boot with existing suites still green.
- Increment B: GDT/TSS/syscall gate, user task frame, canary, CR0.TS, and a user
  task that writes, yields, and exits.
- Increment C: user fault containment variants and preemption of two spinning
  ring-3 tasks under the timer.
- Negative variant: a deliberately corrupted stack canary halts with
  `KATANA: TASK FAIL: stack canary corrupt`.

**Reproducible commands**

```sh
just build
just check-elf
just test-user
just check && just test-all
```

**Acceptance criterion**

`just test-user` passes its positive and canary-negative variants, the normal
boot remains exactly one `KATANA: BOOT OK`, and all pre-existing self-tests stay
green. The positive boot proves: ring-3 write/yield/exit syscalls complete; five
ring-3 faults (`#PF` kernel read, `#PF` code write, `#PF` unmapped read, `#GP`
privileged instruction, `#NM` FP use) are contained per task; two spinning user
tasks interleave under timer preemption; address spaces map distinct frames at
the same VA and tear down without leaking frames.

**Verification checks**

- `tools/check/check-elf.sh` still passes (including no FP/SIMD in kernel code).
- `tools/boot/test-user.sh` asserts expected `USER:` diagnostics, syscall/fault
  summaries, `KATANA: USER OK` once, and the canary-failure variant.
- `just test-paging`, `just test-tasks`, `just test-sched`, `just test-exceptions`,
  and the rest of `just test-all` remain green.

**Out of scope**

- XSAVE/FPU state ownership, `SYSCALL`/`SYSRET` fast path, PCID/TLB shootdowns,
  copy-on-write/`fork`/`exec`, filesystem, and dynamic user-program loading.
- User-space drivers, IOMMU, capabilities, and SMP.
- Multiple user segments per address space beyond the fixed probe layout.

## Later
