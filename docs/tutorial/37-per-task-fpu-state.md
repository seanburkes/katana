# 37. Per-Task FPU/SIMD State with FXSAVE

Suppose two user programs are doing floating-point arithmetic at the same time.
Task A loads `2.0` into the x87 top of stack and a 64-bit pattern into `xmm0`,
then the timer interrupts it. The kernel switches to task B, which loads `0.5`
and a different `xmm0` pattern. When the timer switches back to A, what does A
read from `st(0)` and `xmm0`?

If the scheduler saves only general-purpose registers, A reads B's numbers.
The CPU has one live x87/SSE register file, and until now Katana deliberately
made that fact safe by setting `CR0.TS`: any ring-3 x87/SSE instruction raised
`#NM`, and the user fault hook killed the offending task. That was honest for a
kernel with no FPU context switch, but it meant user programs could not use
floating point or SSE at all, and the syscall ABI could never grow an FP
argument. This milestone makes the register file part of every task's context:
a CPUID-checked FXSAVE policy, one 16-byte-aligned 512-byte image per task,
eager save/restore on real switches, snapshot inheritance across `SYS_FORK`,
and a default-image reset across `SYS_EXEC`.

The kernel itself still never touches x87 or SSE. It is compiled with
`-mgeneral-regs-only`, and `tools/check/check-elf.sh` still rejects any
`%xmm`, `%mm`, or `%st` operand in `build/kernel.elf`. Only the two tiny
assembly wrappers and the embedded ring-3 test payloads name those registers.

## Turning the FPU on safely

Boot starts with the CPU's FPU policy conservative. The old
`userModeInit()` set `CR0.TS`, which made every x87/SSE instruction trap. The
new `src/fpu.nim` owns the hardware enable sequence instead, and
`kmain()` calls `fpuInit()` after paging and timer setup but before
`tasksInit()` (`src/kernel.nim:99`).

First, `fpuInit()` asks CPUID leaf 1 for the feature bits it needs
(`src/fpu.nim:53`):

```text
  EDX bit 24  FXSR   FXSAVE/FXRSTOR available
  EDX bit 25  SSE    streaming SIMD extensions
  EDX bit 26  SSE2   packed double / 64-bit XMM moves
```

All three must be present, or `fpuInit()` returns a named `FpuError`
(`fpuNoFxsr`, `fpuNoSse`, `fpuNoSse2`) and boot fails with a specific
diagnostic instead of executing an illegal instruction later. The pinned
`qemu64` CPU model in `tools/boot/run-qemu.sh` exposes FXSR/SSE/SSE2; it does
not expose XSAVE or AVX, which is why this milestone uses the fixed 512-byte
FXSAVE image and leaves XSAVE/AVX for a later CPU baseline.

With the features confirmed, the policy writes two control registers
(`src/fpu.nim:63`):

```text
  CR4.OSFXSR      (bit 9)  enable FXSAVE/FXRSTOR and SSE state handling
  CR4.OSXMMEXCPT  (bit 10) unmasked SSE exception -> #XM
  CR0.MP          (bit 1)  monitor coprocessor (set)
  CR0.EM          (bit 2)  x87 emulation (clear — we have real x87)
  CR0.TS          (bit 3)  task switched (clear — no lazy #NM trap)
```

`katana_write_cr4` was added beside the existing CR accessors in
`src/boot/paging.S:43`. `fpuPolicyOk()` (`src/fpu.nim:74`) reads the CPUID
features and live CR0/CR4 back so the self-tests can assert the exact state
instead of trusting a flag variable.

## The 512-byte image the CPU saves for you

`FXSAVE` writes a fixed 512-byte snapshot of the x87 and SSE state to a
16-byte-aligned buffer. The layout that matters to Katana is small:

```text
offset    size   field
0x000     2      FCW    x87 control word           default 0x037F
0x002     2      FSW    x87 status word            default 0
0x004     1      FTW    abridged tag word          default 0x00
0x008     2      FOP    last x87 opcode             0
0x00A     4      FIP/FDP (x87 instruction/data ptr) 0
0x018     4      MXCSR  SSE control/status        default 0x1F80
0x01C     4      MXCSR_MASK                       default 0xFFFF
0x020    160     ST0..ST7 / MM0..MM7 (8 x 16)
0x0A0    256     XMM0..XMM15 (16 x 16)
```

The x87 register contents, the 8-entry x87 tag stack, the SSE `MXCSR`
control/status register, and all sixteen 128-bit `XMM` registers live in that
one page-sized blob. Neither `FXSAVE` nor `FXRSTOR` touches general-purpose
registers, which is why the helpers in `src/boot/fpu.S:10` are just:

```text
  katana_fpu_save(void *area)            fxsave (%rdi)
  katana_fpu_restore(const void *area)   fxrstor (%rdi)
```

Both instructions are memory-operand-only in the disassembly, so the kernel's
"no FP/SIMD register operands" ELF check stays green. The buffer address must
be 16-byte aligned; the state array in `src/tasks.nim:86` carries an explicit
16-byte alignment.

The default image is built in `buildDefaultState()` (`src/fpu.nim:41`) rather
than by executing `fninit` in the kernel. It zeroes all 512 bytes and sets
`FCW = 0x037F`, `MXCSR = 0x1F80`, and `MXCSR_MASK = 0xFFFF`, which is the
image observed from a host `fninit` + default `MXCSR` + `fxsave`:

```text
7f 03 00 00 00 00 00 00  00 00 00 00 00 00 00 00
00 00 00 00 00 00 00 00  80 1f 00 00 ff ff 00 00
00 00 00 00 ... (x87 data and XMM registers zero)
```

Using a written template avoids running any floating-point instruction in the
kernel at boot and gives new tasks a deterministic starting point.

## One state slot per task

`src/tasks.nim` adds a global, 16-byte-aligned array beside the existing task
stack slots (`src/tasks.nim:86`):

```text
  fpuStates[MaxTasks][512]    one aligned FXSAVE image per task slot
```

The helpers at `src/tasks.nim:199` treat it like another piece of task state:
`fpuStatePtr(id)` computes an entry's address, `initTaskFpuState(id)` copies
the default template, and `copyTaskFpuState(dst, src)` copies 512 bytes.
`tasksInit()` refuses to start unless `fpuInitialized()` is true, fills every
slot with the template, restores task 0's image into the live CPU, and then
marks slot 0 running (`src/tasks.nim:283`). Every `taskSpawn` and
`taskSpawnUser` path initializes its chosen slot to the default template
(`src/tasks.nim:381`, `src/tasks.nim:426`), so a newly created task cannot
inherit the previous slot occupant's `MXCSR` or stale XMM bits.

The interesting part is the switch in `scheduleFromTrap()`. A same-task return
does not change tasks at all, so it returns `frame` before reaching the switch
code (`src/tasks.nim:1116`). Only when the scheduler chooses a different
`nextId` does it save the live CPU state into the outgoing task's image and
restore the incoming task's image before returning the new trap frame:

```text
  scheduleFromTrap(frame, preempted)

  cum state -> save state into fpuStates[curId]      (src/tasks.nim:1142)
  set TSS.rsp0 = nxt.kernelStackTop
  switch CR3 to nxt address space
  destroy old address space if cur was tsDone
  restore state from fpuStates[nextId]                (src/tasks.nim:1156)
  return nxt.savedRsp
```

Why "real switch only"? If a timer tick selects the same task again, the live
x87/SSE registers still belong to it. Saving and immediately restoring them
would be wasted work and would also require the compiler to tolerate an
unnecessary `fxsave`/`fxrstor` pair on every timer tick. Doing it only on an
actual task change keeps the fast path untouched. In the switch path the
kernel is inside the trap-return hook with IF clear and never uses x87/SSE
itself, so the outgoing live state is still exactly the user task's state at
the moment `fpuSave()` runs.

The `src/usermode.nim` changes are mostly subtraction: `CR0.TS` is no longer
set in `userModeInit()`, the old no-FP check and FP-fault payload are gone, and
`testUserFaults()` now expects four contained faults (`pf=3 gp=1 nm=0`) instead
of five. A ring-3 `fldz` is now a normal instruction, not a fault.

## Fork inherits a snapshot; exec starts clean

Two process-lifecycle operations need special treatment because they duplicate
or replace a task without going through a normal switch.

`SYS_FORK` runs in the parent's syscall trap context, so the parent's live FPU
registers have not been saved yet. `taskForkCurrent()` calls
`fpuSave(fpuStatePtr(cur))` first and then copies the 512-byte image into the
new child slot (`src/tasks.nim:494`). The parent's live state is unchanged by
`fxsave`, and the child starts from an exact copy of the pre-fork snapshot.
When the parent blocks in `SYS_WAIT`, the normal scheduler path saves the
parent's image again and restores the child's copy; when the child later
mutates `xmm0` or `st(0)`, only the child's slot changes.

`SYS_EXEC` replaces the process image inside the same task. The old program's
FPU state should not leak into the new program, so successful exec calls
`taskResetCurrentFpuState()` (`src/tasks.nim:333`) right after rewriting the
trap frame (`src/usermode.nim:1258`). That copies the default template into
the current task's slot and `fxrstor`s it into the live CPU immediately —
important because the same task returns through `iretq` without an intervening
scheduler switch. If the task is later switched out, its saved image is the
clean default one.

## Proving isolation from ring 3

`src/fputest.nim` is a new self-test variant selected with
`-d:KatanaFpuTest=1` and `just test-fpu`. It runs three phases and reports
`KATANA: FPU OK`.

### Two tasks, three kinds of state, timer preemption

`runStateIsolation()` creates two ring-3 tasks from the same embedded payload
in `src/boot/usermode.S:149`. Each task receives a 32-byte data page:

```text
  +0   expected 64-bit XMM0 pattern
  +8   expected x87 st(0) double bit pattern
  +16  TSC tick budget to spin for
  +24  task-specific MXCSR control value
```

Task A gets `xmm0 = 0x1122334455667788`, `st(0) = 2.0`, and `MXCSR = 0x1F80`.
Task B gets `0x8877665544332211`, `st(0) = 0.5`, and the round-down control
value `0x3F80`. Both payloads first check the fresh-task default image:
`xmm0 == 0`, `fnstsw == 0`, and `MXCSR == 0x1F80`. That check catches a missing
restore on the very first switch into a new task, because the previous task
has already put nonzero values in those registers.

Then each task installs its own state, executes a cooperative `SYS_YIELD`, and
checks the values again. After that it spins for 20 ms, checking `xmm0`, x87
`st(0)` bits (via `fstl` for storing without popping), and `MXCSR` on every
iteration until its TSC budget expires. The kernel enables timer preemption
with a 1 ms quantum before spawning both tasks and requires that
`taskAuditSnapshot().preemptSwitches` actually advanced. Every preemption
forces a save of the running task and a restore of the other; if either half is
missing, a task's pattern or double value changes and the payload exits 91, or
if the default template is not restored, the fresh-task check fails.

### Fork inheritance and isolation

`runForkIsolation()` spawns a payload (`src/boot/usermode.S:222`) that sets
`xmm0 = 0x123456789ABCDEF0` and `st(0) = 2.0`, then calls `SYS_FORK`.

- The child checks that it inherited the parent's pattern and double bits,
  then changes `xmm0` to `0x0FEDCBA987654321` and replaces `st(0)` with `1.0`
  before exiting 0.
- The parent waits for the child with `SYS_WAIT`, verifies status 0, and then
  checks that its own `xmm0` and `st(0)` are still the pre-fork values before
  exiting 0.

The kernel also checks the user audit delta `forks == 1` with no `forkFaults`
and no leaked frames.

### Exec resets to default

`runExecReset()` spawns a payload (`src/boot/usermode.S:294`) that poisons
`xmm0` with `0x1122334455667788`, sets `MXCSR` to `0x3F80`, loads `st(0) = 1.0`,
and then calls `SYS_EXEC("/bin/child", ["child", "fpu"], 2)`. The existing
`tools/fixtures/child.S` fixture now checks the default x87/SSE image at entry
(`tools/fixtures/child.S:19`):

```text
  movq %xmm0, %rax; testq %rax, %rax; jne bad
  stmxcsr 8(%rsp); cmpl $0x1F80, 8(%rsp); jne bad
  fnstsw %ax; testw %ax, %ax; jne bad
```

If `SYS_EXEC` forgot to reset the live state, `/bin/child` would observe the
poisoned XMM/MXCSR/x87 values, print its bad-state line, and exit 93 instead of
42. `runExecReset()` expects status 42, so the test fails closed. The child
fixture change is also safe for all the existing tests that spawn `/bin/child`
directly: a freshly spawned task already starts from the default image.

## Observed run

The scoped test suite is:

```sh
just check
just test-fpu
just test-user
just test-fork
just test-exec
just test-fs
```

The observed `just test-fpu` output was:

```text
$ just test-fpu
  ok    model + ring-3 FPU isolation, fork inheritance, exec reset (build/serial-fpu.bin)
fpu: all variants passed
```

The serial record shows all three phases, the child fixture output from the
exec path, and a preemption-switch count that varied between runs (16 and 17
depending on timing, as expected for timer preemption):

```text
KATANA: BOOT OK
FPU: state ok
FPU: fork ok
ELF: child argv=child,fpu
FPU: exec ok
FPU: summary mode=fxsave preemptSwitches=16
KATANA: FPU OK
```

The updated user-mode suite confirms that an x87 instruction no longer raises
`#NM`:

```text
$ just test-user
  ok    positive: ring-3 write/yield/exit, 4 contained faults, preempted spinners (build/serial-user-1.bin)
  ok    canary: corrupted stack canary fails closed (build/serial-user-2.bin)
user: all variants passed
```

Its summary moved from `faults=5 pf=3 gp=1 nm=1` to
`faults=4 pf=3 gp=1 nm=0`, and the serial log contains only the three `vec=14`
page faults and one `vec=13` privileged-instruction fault. The scoped regression
output was:

```text
$ just check
...
smoke: KATANA: BOOT OK (once) from build/serial-smoke.bin in 6289 ms
check: build 12505 ms, elf 625 ms, boot 6295 ms, total 19425 ms
$ just test-fork
  ok    model + ring-3 fork/COW checks (build/serial-fork.bin)
fork: all variants passed
$ just test-exec
  ok    boot1 model/ring-3 + boot2 persistence + host KATFS2 check (build/serial-exec-1.bin, build/serial-exec-2.bin)
exec: all variants passed
$ just test-fs
  ok    positive: archive validation, VFS errors, ring-3 fd/dir syscalls, path spawn, orphan reap (build/serial-fs-1.bin)
fs: all variants passed
```

`just check-elf` still passes its disassembly check
(`no FP/SIMD register operands in disassembly`). The aligned state array is
visible in the symbol table:

```text
ffffffff80433850 b fpuStates__tasks_u73
ffffffff80190590 b fpuDefaultState__fpu_u53
ffffffff80001144 T katana_fpu_save
ffffffff80001148 T katana_fpu_restore
```

## What was verified and what was not

Verified under QEMU/OVMF with the freestanding build:

- hardware policy: CPUID FXSR/SSE/SSE2 accepted, `CR0.TS/EM` clear, `CR0.MP`
  set, `CR4.OSFXSR/OSXMMEXCPT` set, and `check-elf` sees no FP/SIMD register
  operands in the kernel;
- default state: both ring-3 payloads observed `xmm0 == 0`, clean x87 status,
  and `MXCSR == 0x1F80` on first entry, proving the new-task template is
  restored rather than stale state leaking from the previous task;
- switching: two tasks kept distinct XMM patterns, x87 `st(0)` doubles, and
  MXCSR control values across a cooperative yield and across timer-preempted
  spins (16 preemption switches in the recorded run); the audit count moved and
  the payloads exited 0;
- fork/exec: the fork child observed and mutated inherited state without
  changing the parent after `SYS_WAIT`; the exec path poisoned state, entered
  `/bin/child`, and the child observed the default image before exiting 42;
- cleanup and regression: task/frame accounting, reaping, stack canaries, TSS
  reset, `just test-user`, `just test-fork`, `just test-exec`, and `just test-fs`
  passed; ELF contract checks and boot smoke passed.

Not implemented or verified:

- no XSAVE/XRSTOR, XSAVEOPT, AVX/AVX2/AVX-512, or AMX state; the pinned
  `qemu64` CPU exposes no XSAVE/AVX and only the 512-byte FXSAVE image is
  used;
- no lazy FPU switching (`CR0.TS` fault-on-first-use or FPU-owner tracking);
  every real task switch eagerly saves/restores the image;
- no signal-frame FP state (`sigreturn`/`ucontext`), ptrace/debug-register
  state, or user-space ability to change the x87 control word through a
  syscall; `MXCSR` changes made directly by ring-3 code are saved/restored;
- no kernel-side floating point: the kernel stays compiled with
  `-mgeneral-regs-only` and continues to reject FP/SIMD operands in its own
  disassembly.

## Summary

1. `src/fpu.nim` checks CPUID FXSR/SSE/SSE2, enables `OSFXSR`/`OSXMMEXCPT`
   and clears `CR0.TS`/`EM` while setting `CR0.MP`, and builds a deterministic
   default 512-byte FXSAVE template.
2. `src/tasks.nim` gives every task slot a 16-byte-aligned image initialized to
   that template, saves/restores only on real switches in
   `scheduleFromTrap()`, snapshots the live parent image in `SYS_FORK`, and
   resets the live image in `SYS_EXEC`.
3. `src/fputest.nim` proves ring-3 x87/SSE/MXCSR isolation across yields and
   timer preemption, fork inheritance/isolation, and exec reset through
   `/bin/child`, while the existing user/fork/exec/fs suites stay green.

## Things to try

- Remove `fpuSave(fpuStatePtr(curId))` from `scheduleFromTrap()` and run
  `just test-fpu`. Which task fails first, and does the failure happen after
  the yield or only after a timer preemption?
- Remove `fpuRestore(fpuStatePtr(nextId))` instead. Why does the fresh-task
  default check catch a task that has not run before, even if the previous
  task's pattern happened to be zero?
- Change `taskForkCurrent()` to copy the default template instead of calling
  `fpuSave()` on the parent. Which fork check fails in the child, and what does
  the parent see after `SYS_WAIT`?
- Comment out `taskResetCurrentFpuState()` in the `SYS_EXEC` path. What exit
  status does `/bin/child` return, and which check in `tools/fixtures/child.S`
  reports the stale state?
- Why is `MXCSR_MASK` saved in the FXSAVE image on this CPU, and which fields
  would grow beyond 512 bytes if the CPU exposed XSAVE state components?
