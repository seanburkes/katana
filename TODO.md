# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — per-task FPU/SIMD state with FXSAVE

### Learning goal

Understand what a CPU context switch must save when user programs can use
floating-point and SIMD registers. The kernel is compiled with
`-mgeneral-regs-only` and never touches x87/SSE itself, but ring-3 programs now
need to execute x87 and SSE instructions instead of raising `#NM` through the
old `CR0.TS` policy. If tasks share the live FPU register file, task A's
`xmm0`/`st0` silently corrupts task B's computation. This slice gives every
task a 16-byte-aligned 512-byte FXSAVE area, enables FXSAVE/FXRSTOR on a
CPUID-verified x87+SSE+SSE2 baseline, saves the outgoing live state and
restores the incoming task on every real switch, gives new tasks a default
x87/SSE image, copies the parent snapshot across `SYS_FORK`, and resets the
state to the default image across a successful `SYS_EXEC`. XSAVE/AVX remain
deferred because the pinned `qemu64` CPU model exposes FXSR/SSE/SSE2 only.

### Ordered checkpoints

1. Add FPU capability and state primitives:
   - add `src/boot/fpu.S` with `katana_fpu_save` (`fxsave (%rdi)`) and
     `katana_fpu_restore` (`fxrstor (%rdi)`) helpers using only memory operands
     so `check-elf` still rejects FP/SIMD register operands in kernel code;
   - add `katana_write_cr4` beside the existing CR accessors in
     `src/boot/paging.S`;
   - add `src/fpu.nim` with CPUID leaf-1 FXSR/SSE/SSE2 checks, CR0/CR4 policy
     (clear TS/EM, set MP, CR4.OSFXSR and CR4.OSXMMEXCPT), a 512-byte
     `FpuStateSize` default template (`FCW=0x037F`, `MXCSR=0x1F80`,
     `MXCSR_MASK=0xFFFF`, zero XMM/x87 data), and save/restore/copy wrappers.
2. Wire per-task state into the scheduler and lifecycle:
   - call `fpuInit()` during boot before `tasksInit()`, failing closed with a
     named boot diagnostic on missing CPU support;
   - allocate 16-byte-aligned 512-byte state areas for all `MaxTasks` slots in
     `src/tasks.nim`; initialize task 0 and every newly spawned kernel/user task
     to the default template;
   - save the outgoing task's live state and restore the incoming task's state
     only on real switches in `scheduleFromTrap()`, leaving same-task trap
     returns untouched;
   - in `taskForkCurrent()`, save the live parent state and copy that snapshot
     to the child; add a current-task reset helper and call it on successful
     `SYS_EXEC` so the new image starts with default FP state;
   - remove the `CR0.TS` setup and no-FP assertions from `src/usermode.nim`;
     update user-mode/fault tests so an x87 `fldz` is no longer expected to
     raise `#NM`.
3. Prove ring-3 execution and isolation:
   - add embedded user payloads in `src/boot/usermode.S` and image accessors
     in `src/usermode.nim` for: two tasks with distinct XMM patterns, x87
     values, and MXCSR control words that verify default startup state, yield
     once, then spin across timer preemption checking all three values every
     iteration; a fork payload whose child verifies inherited state, mutates
     its XMM/x87 state, and whose parent verifies its own state is unchanged
     after `SYS_WAIT`; an exec payload that sets non-default FP state then
     `SYS_EXEC`s `/bin/child`;
   - extend `tools/fixtures/child.S` to verify default XMM0/MXCSR/x87 status
     before its normal argv checks, so the exec-reset path fails closed if the
     new image ever observes stale FP state;
   - add `src/fputest.nim` (variant marker `KATANA: FPU OK`) checking temporal
     isolation under preemption, fork inheritance/isolation, exec reset,
     audit deltas, task reaping, frame accounting, stack canaries, and TSS
     reset; dispatch it from `src/kernel.nim`.
4. Add `tools/boot/test-fpu.sh` + `just test-fpu` and update `test-user`
   expectations for the enabled FPU policy; update `docs/phase0-contract.md`
   and write `docs/tutorial/37-per-task-fpu-state.md` from observed output.

### Reproducible commands

```sh
just check
just test-fpu
just test-user
just test-fork
just test-exec
just test-fs
```

### Acceptance criterion

`just check` is green; `just test-fpu` proves two ring-3 tasks keep distinct
XMM/x87/MXCSR state across cooperative yields and timer preemption, a forked
child inherits the parent's state and cannot corrupt the parent's state, a
successful `SYS_EXEC` resets FP state to the default image checked by
`/bin/child`, and the summary reports real preemption switches with clean task
and frame accounting; `just test-user` passes with `fldz` no longer faulting
and `nm=0`; `just test-fork`, `just test-exec`, and `just test-fs` remain
green with the updated `/bin/child` fixture.

### Verification checks

- Boot policy: CPUID FXSR/SSE/SSE2 present, `CR0.TS` and `CR0.EM` clear,
  `CR0.MP` set, `CR4.OSFXSR` and `CR4.OSXMMEXCPT` set, and kernel disassembly
  has no FP/SIMD register operands.
- Default state: first entry to each new ring-3 task observes `xmm0 == 0`,
  `MXCSR == 0x1F80`, and clean x87 status; no state leaks from the previous
  task.
- Switching: after a yield and across timer-preempted switches, each task still
  reads back its own 64-bit XMM pattern, x87 double bits, and MXCSR rounding
  budget; `taskAudit.preemptSwitches` advances.
- Fork/exec: fork child starts with the parent's pre-fork snapshot, mutating
  it leaves the parent unchanged after wait; `SYS_EXEC` into `/bin/child`
  observes the default FP image before exiting 42.
- Audit and cleanup: expected `forks`/`execs` deltas, zero user faults, no
  leaked frames/descriptors/tasks, intact stack canaries, and cleared TSS
  `rsp0` after the FPU suite.
- Regression: `just check`, `just test-user`, `just test-fork`,
  `just test-exec`, and `just test-fs` stay green.

### Out of scope

- No XSAVE/XRSTOR, AVX/AVX2/AVX-512, AMX, or dynamically sized xstate areas;
  the pinned `qemu64` model has no XSAVE/AVX and FXSAVE covers x87+SSE.
- No lazy FPU switching (`CR0.TS` fault-on-first-use or FPU-owner tracking),
  signal-frame FP state (`sigreturn`/`ucontext`), or ptrace/debug-register
  state; every real task switch eagerly saves/restores the 512-byte image.
- No kernel-side floating point: the kernel remains compiled with
  `-mgeneral-regs-only` and `check-elf` still rejects FP/SIMD operands; only
  the assembly save/restore helpers touch the state image.
- No new syscall, FP exception delivery policy, or SIMD ABI beyond the
  System V default `MXCSR=0x1F80` and x87 `FCW=0x037F`.

## Later

### Other later work

- Fast system-call path, FPU/XSAVE state, and SMP-safe descriptor/task/filesystem
  locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
