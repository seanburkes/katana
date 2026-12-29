# 38 — The Fast System-Call Path

## The crux

Every time a ring-3 program asks the kernel for anything — write a byte, yield
the CPU, fork a process, open a file — the CPU has to change privilege levels,
save enough of the caller to find its way back, run kernel code on a kernel
stack, and then return to user mode. The quick path we have been using, a
software interrupt (`int $0x80`), works, but it was designed for calling
interrupt handlers, not for making millions of system calls a second. It goes
through the IDT, pushes a full hardware interrupt frame, and comes back through
`iretq`.

x86-64 added a pair of instructions aimed specifically at this transition:
`syscall` and `sysretq`. They are much more direct — and correspondingly they
leave more work to the kernel. They do not switch stacks, they do not push a
frame, and they do not validate your destination. How much of that
responsibility can we take on inside Katana while keeping one syscall
dispatcher, one saved context format, and the old `int 0x80` path alive?

## What the hardware does, and what it does not

Before writing any code, it helps to know exactly what the CPU promises.

`syscall`, executed at CPL 3, does four things:

1. Saves the next instruction pointer in `RCX`.
2. Saves the current `RFLAGS` in `R11`.
3. Loads `CS` and `SS` from `IA32_STAR`, and loads `RFLAGS` masked by
   `IA32_FMASK`.
4. Sets `RIP` from `IA32_LSTAR`.

That is it. `RSP` still points at the user stack. `DS/ES/FS/GS` are still user
selectors (irrelevant in 64-bit mode except for the stack segment, which was
loaded with the kernel `SS`). No registers are pushed. No memory is written.
No IDT gate is consulted. `IF` is cleared because we ask `FMASK` to clear it;
otherwise the CPU could take an interrupt while still standing on the user
stack before our first kernel instruction ran.

`sysretq` is the mirror image. It loads `RIP` from `RCX`, `RFLAGS` from `R11`,
and computes `CS`/`SS` from the upper 16 bits of `IA32_STAR`:

- `CS = STAR[63:48] + 16 | 3` (our user code selector, `0x33`)
- `SS = STAR[63:48] + 8 | 3` (our user data selector, `0x2b`)

It does not change `RSP`. So before `sysretq` the kernel must put the user stack
pointer in `RSP` itself. It also means `RCX` and `R11` are clobbered by the
instruction pair; a program using the fast ABI must treat them as scratch.

Notice the selectors we already had in `src/exceptions.nim` were chosen with
this in mind. The kernel code/data pair is `0x08`/`0x10`, and the user
code/data pair is `0x30`/`0x28`. Setting the `STAR` kernel base to `0x08` gives
`syscall` `CS=0x08`, `SS=0x10`; setting the user base to `0x20` gives `sysretq`
`CS=0x33`, `SS=0x2b` — exactly the descriptors GDT slots 5 and 6 already hold.

## Programming the MSRs

The contract lives in four model-specific registers, set up once during boot
in `src/fastsyscall.nim:fastSyscallInit` (lines 69–80), after
`exceptionsInit()` has loaded the GDT so `STAR` refers to real descriptors:

| MSR | Address | Value in Katana | Why |
| :--- | :--- | :--- | :--- |
| `IA32_EFER` | `0xC0000080` | existing value or bit 0 (`SCE`) | enable `SYSCALL`/`SYSRET` |
| `IA32_STAR` | `0xC0000081` | `(0x20 << 48) | (0x08 << 32)` | kernel/user selector bases |
| `IA32_LSTAR` | `0xC0000082` | `katana_syscall_entry` | entry RIP on `syscall` |
| `IA32_FMASK` | `0xC0000084` | `0x47700` | clear TF, IF, DF, IOPL, NT, AC |

The `FMASK` value matters. `IF` and `DF` are obvious; clearing `AC` prevents
alternating stack accesses from faulting during kernel entry, `TF` stops a
single-step trap from firing on the first kernel instruction, and masking `NT`
and `IOPL` keeps ring-3 flags from leaking into kernel state. `src/fastsyscall.nim`
also checks CPUID extended leaf `0x80000001` EDX bit 11 before touching the
MSRs and fails boot with a named diagnostic if the CPU lacks the feature. A
later `fastSyscallPolicyOk()` reads every MSR back and compares it against the
expected values; both the self-test and boot use it rather than trusting that
a write stuck.

There is one subtlety worth calling out: CPUID tells us the instruction
exists, but we must not assume the MSR write was accepted. Reading back `EFER`,
`STAR`, `LSTAR`, and `FMASK` is the cheap verification step.

## The missing pieces: a stack and a frame

The rest of Katana assumes one thing: when a syscall handler runs, it has a
pointer to a normalized `ExceptionFrame` (160 bytes) followed by the user
`rsp`/`ss` tail (16 more bytes). That layout drives the dispatcher, the
scheduler's context switch, blocking syscalls, `fork`, `exec`, signals, and
the return router. We do not want a second context format just for the fast
path.

`syscall` gives us neither the kernel stack nor the frame. So
`src/boot/fastsyscall.S:katana_syscall_entry` (line 74) builds them:

1. Save the user `rsp` into a static single-CPU slot,
   `katana_syscall_user_rsp`.
2. Load `katana_syscall_stack_top` into `RSP`. This is a kernel global kept in
   lockstep with TSS `rsp0`: every call to `setTssRsp0` in
   `src/exceptions.nim` updates both. Since the scheduler already sets TSS
   `rsp0` to the next task's `kernelStackTop` on every real switch, the
   syscall path automatically gets the right kernel stack.
3. Subtract 176 bytes and write the saved GPRs, selectors, and return state
   into the standard `ExceptionFrame` shape on the kernel stack.
4. Put `SyscallVector` (`0x80`) in `vector` and the magic value
   `FastSyscallMarker` (`0x4b4154414e414653`) in `errorCode`. On `int $0x80`
   frames `errorCode` is zero for valid gates (or a real hardware error code
   on faults), so the marker is free to use as a return-method tag.
5. Set `rip` from the CPU's saved `RCX`, `rflags` from `R11`, `cs` to `0x33`,
   and the tail to the saved user `rsp` and `ss=0x2b`.
6. Call the existing `katanaExceptionDispatch(frame)` and replace `RSP` with
   the returned frame pointer.

Here is the frame on the kernel stack, with the `syscall`-specific fields
called out:

```text
kernelStackTop -> +-------------------------------+
                  | (unused top of the 16 KiB)    |
                  |                               |
          rsp --->| r15 r14 r13 r12 r11 r10 r9 r8 |  offsets   0..56
                  | rbp rdi rsi rdx rcx rbx rax   |  offsets  64..112
                  | vector = 0x80                 |  offset  120
                  | errorCode = FastSyscallMarker |  offset  128
                  | rip = saved RCX               |  offset  136
                  | cs  = 0x33                    |  offset  144
                  | rflags = saved R11            |  offset  152
                  | user rsp                      |  offset  160
                  | user ss = 0x2b                |  offset  168
                  +-------------------------------+
                  | call/return stack grows down  |
```

The dispatcher itself does not know or care whether the frame came from
`int $0x80`, `SYSCALL`, or a fault. `src/usermode.nim:userSyscallDispatch`
immediately bumps the total `syscalls` audit counter and, when `errorCode`
equals `FastSyscallMarker`, bumps a separate `fastSyscalls` counter
(`src/usermode.nim` lines 693–696). Everything after that — `SYS_WRITE`,
`SYS_FORK`, `SYS_WAIT`, `SYS_EXEC`, signals — sees the same shape it always
did.

## Returning through the right door

Returning is a little trickier because the same scheduler may switch away from
a fast syscall frame and later resume a different task that entered through an
interrupt. We cannot blindly return every trap through `sysretq`, and we must
not return an `int $0x80` frame through `sysretq` either.

So `src/boot/isr.S` now ends every ISR and syscall at one shared router,
`katana_trap_return` (line 463). It checks `frame.errorCode` for the marker:

- Not marked: the original path — pop the saved GPRs, drop `vector` and
  `errorCode`, `iretq`.
- Marked: pop the GPRs, then load the user `rsp` from the tail, load `rflags`
  from the frame into `R11`, load `rip` into `RCX`, increment the
  `katana_sysret_count` counter, and `sysretq`.

The marked branch uses `RCX` and `R11` as its own scratch registers to avoid
clobbering any restored general-purpose register — a legitimate trick only
because the fast ABI already declares those two registers clobbered. The exact
sequence is visible in the disassembly (see the verification section below):

```asm
    movq 40(%rsp), %rcx     /* user rsp */
    xchgq %rcx, %rsp        /* rsp = user stack, rcx = frame + 120 */
    movq 32(%rcx), %r11     /* frame.rflags */
    movq 16(%rcx), %rcx     /* frame.rip */
    incq katana_sysret_count(%rip)
    sysretq
```

At that point `%rsp` points at `frame + 120` (after the 15 GPR pops), so
`frame.rflags` is at `+32`, `frame.rip` at `+16`, and the user stack pointer at
`+40`. The `xchg` both loads the user stack pointer and leaves `RCX` pointing
at the remaining frame fields in kernel memory, which stay readable until the
`sysretq`.

## Keeping the old paths intact

The design rule was: add a path, do not break the old one. The consequences
show up in just a few places:

- **Legacy `int 0x80` stays.** Its DPL-3 gate is still installed in
  `exceptionsInit`, and the self-test asserts the gate is still present at DPL
  3. The built-in assembly payloads in `src/boot/usermode.S` stay on
  `int $0x80`; the freestanding C fixtures (`init.c`, the probes) switched
  their `syscall3` inline assembly from `int $0x80` to `syscall`, so the shell
  and file/fork/exec tests naturally exercise the fast path. Both instructions
  are two bytes long (`cd 80` and `0f 05`), which matters below.
- **Blocking retries still work.** `SYS_WAIT`, `SYS_READ` on a terminal, and
  pipe waits block by rewinding `frame.rip` two bytes to re-execute the syscall
  instruction after wakeup. Because `syscall` is also two bytes, one rewind
  rule works for both entry paths. A parked fast frame keeps its marker, so
  when the scheduler resumes it the router returns through `sysretq` to the
  instruction before the original call, and the retried syscall runs again.
- **Fork copies the marker.** `initForkUserTaskFrame` in `src/tasks.nim`
  (line 263) copies the parent frame and keeps `src.errorCode` instead of
  zeroing it. A child forked from a fast syscall therefore returns through
  `sysretq` too; a child forked from `int $0x80` keeps zero and returns through
  `iretq`. The two return-method tags travel with their frames.
- **Exec rewrites the same frame.** `rewriteExecFrame` already replaces
  `rip`, zeros the GPRs, and points the tail at the new stack. It does not
  touch the marker, so a fast `SYS_EXEC` returns through `sysretq` straight
  into the new ELF entry point, while an `int $0x80` exec still uses `iretq`.
- **Timer preemption is unaffected.** `syscall` enters with `IF` clear through
  `FMASK`, so no timer interrupt can arrive mid-handler. When `sysretq`
  restores user `RFLAGS` (including `IF=1`), the timer can fire in user mode
  as usual and enters through the normal ISR/`iretq` path. The self-test checks
  that two fast-path spinner tasks are preempted and still exit through fast
  syscalls.

Only one CPU exists in this milestone. The user-stack scratch slot and stack
top are single globals, which is safe because `FMASK` clears interrupts on
entry and the scheduler updates the stack top during task switches. SMP would
need per-CPU storage (or GS-based per-CPU access) before this could be reused.

## Verifying the contract

The reproducible command for the milestone is:

```sh
just check && just test-fastsyscall
```

`just check` rebuilds the kernel, verifies the ELF contract (including that
the kernel still contains no FP/SIMD register operands), and boots the normal
image. The new self-test builds with `-d:KatanaFastSyscallTest=1` and runs
`src/fastsyscalltest.nim`. Its observed serial output is:

```text
KATANA: BOOT OK
FAST: fast write ok
FASTSYSCALL: probe ok
LEGACY: int80ok
FAST: fork write ok
FASTSYSCALL: fork ok
ELF: child argv=child,fast
FASTSYSCALL: exec ok
F1 startF2 startF1 done
F2 done
FASTSYSCALL: preempt ok
FASTSYSCALL: summary fastEntries=19 sysret=15 preemptSwitches=14
KATANA: FASTSYSCALL OK
```

The exact summary counts are part of the test: the direct probe performs four
fast entries (unknown syscall, write, yield, exit) and three `sysretq`
returns; the fork/wait phase performs eight entries and seven returns
including the duplicated fork frame and the blocked wait retry; exec adds one
entry and one return; and the two preempted spinners add six entries and four
returns. The legacy `int $0x80` probe adds three `syscalls` but zero
`fastSyscalls` and zero `sysretq` returns. The self-test also checks that the
`int 0x80` gate remains at DPL 3, that all MSR values still read back
correctly after the test, that task/frame counts return to baseline, that the
stack canaries are intact, and that TSS `rsp0` is cleared.

The binary checks confirm the entry and router assembled as intended:

```text
$ nm -n build/kernel.elf | grep -E 'katana_syscall_entry|katana_trap_return|katana_sysret_count'
ffffffff80001170 T katana_syscall_entry
ffffffff80001d94 T katana_trap_return
ffffffff800e63a0 B katana_sysret_count
```

```text
ffffffff80001170 <katana_syscall_entry>:
ffffffff80001170:  mov    %rsp,0xe5219(%rip)       # katana_syscall_user_rsp
ffffffff80001177:  mov    0xe521a(%rip),%rsp       # katana_syscall_stack_top
ffffffff8000117e:  sub    $0xb0,%rsp
...
ffffffff800011d8:  movabs $0x4b4154414e414653,%rax
ffffffff800011e2:  mov    %rax,0x80(%rsp)          # errorCode marker
...
ffffffff8000122e:  call   ffffffff8001b3d0 <katanaExceptionDispatch>
ffffffff80001233:  mov    %rax,%rsp
ffffffff80001236:  jmp    ffffffff80001d94 <katana_trap_return>
```

```text
ffffffff80001d94 <katana_trap_return>:
ffffffff80001d94:  movabs $0x4b4154414e414653,%rax
ffffffff80001d9e:  cmp    %rax,0x80(%rsp)
ffffffff80001da6:  je     ffffffff80001dc5
...
ffffffff80001dc5:  pop    %r15
...
ffffffff80001ddc:  mov    0x28(%rsp),%rcx
ffffffff80001de1:  xchg   %rsp,%rcx
ffffffff80001de4:  mov    0x20(%rcx),%r11
ffffffff80001de8:  mov    0x10(%rcx),%rcx
ffffffff80001dec:  incq   0xe45ad(%rip)        # katana_sysret_count
ffffffff80001df3:  sysretq
```

A GDB session against the same test build catches the first `syscall` from the
probe payload at the entry stub. The registers show the hardware contract in
action: `CS`/`SS` are already the kernel selectors, `RCX` holds the user return
RIP, `R11` holds the user RFLAGS, and `RSP` is still the user stack:

```text
(gdb) hbreak *0xffffffff80001170
Breakpoint 1, katana_syscall_entry () at src/boot/fastsyscall.S:75
(gdb) info registers rip rsp rax rcx r11 rdi rsi rdx cs ss
rip  0xffffffff80001170  <katana_syscall_entry>
rsp  0x8000002ff0
rax  0x7fffffff
rcx  0x8000000083
r11  0x206
rdi  0xdeadbeef
rsi  0x123456789
rdx  0xcafebabe
cs   0x8
ss   0x10
```

That first trap is the deliberate unknown-syscall probe: `rax` is
`0x7fffffff`, the arguments are the sentinel values, and `rcx=0x8000000083` is
the instruction after the payload's `syscall`. The stub has not yet executed
its first instruction, so `rsp` is still the user stack.

The scoped regressions also passed after the C fixtures moved to `syscall`:

```sh
just test-user && just test-fork && just test-exec && just test-fs && just test-fpu
```

```text
user: all variants passed
fork: all variants passed
exec: all variants passed
fs: all variants passed
fpu: all variants passed
```

## What was verified and what was not

Verified under QEMU/OVMF:

- CPUID feature check and MSR programming/readback (`EFER.SCE`, `STAR`,
  `LSTAR`, `FMASK`), plus the legacy `int 0x80` gate still at DPL 3.
- Ring-3 `syscall` round trips with exact fast-entry and `sysretq` counters,
  `RCX`/`R11` clobber-only ABI, GPR preservation, and `RFLAGS` restoration
  including `CF` and `IF`.
- Blocking `SYS_WAIT` retry from a `syscall` frame, fork child return through
  `sysretq`, `SYS_EXEC` return into `/bin/child`, and timer preemption of fast
  spinner tasks.
- Legacy `int $0x80` non-regression (probe plus assembly fixtures), and the
  C-fixture-based shell/fs/fork/exec/fpu suites on the new path.
- ELF checks still pass: no undefined symbols, no TLS, no FP/SIMD operands;
  GDB stopped at the actual `LSTAR` target with ring-3 state still on the user
  stack.

Not implemented or verified:

- no performance benchmark, cycle comparison, or claim that `syscall` is
  faster in Katana yet; the milestone proves mechanism and correctness, not
  measured latency;
- no per-CPU syscall scratch/stack state or SMP safety (the two globals in
  `src/boot/fastsyscall.S` assume one CPU);
- no explicit canonical-address check on the `sysretq` target or `RSP` before
  return; frames are constructed from kernel-validated code/stack addresses and
  `rewriteExecFrame`, so a malformed user frame is not expected to reach the
  router, but a hostile kernel-memory corruption is not separately defended;
- no 32-bit compatibility mode, no `sysretl`/`sysenter` path, no fast-path
  argument registers beyond the existing `rdi/rsi/rdx` ABI, and no filtering
  of user `RFLAGS` beyond `FMASK` on entry;
- `SYS_EXEC` still keeps the old image's `iretq`/`sysretq` choice based on the
  marker in the rewritten frame; future signal-frame work will need to define
  how user-visible saved flags interact with both return instructions.

## Summary

1. `src/fastsyscall.nim` verifies CPUID extended SYSCALL support, programs
   `EFER.SCE`, `STAR`, `LSTAR`, and a `0x47700` `FMASK`, and checks all four
   MSRs by readback.
2. `src/boot/fastsyscall.S` turns a `SYSCALL` entry into the existing 176-byte
   `ExceptionFrame` (with a marker in `errorCode`) on the task kernel stack;
   `src/boot/isr.S`'s shared `katana_trap_return` uses that marker to pick
   `sysretq` versus `iretq`.
3. `src/fastsyscalltest.nim` proves fast-path ABI, legacy coexistence,
   blocking retry, fork/exec transitions, timer preemption, audit counts, and
   cleanup; the C fixtures now use `syscall` while assembly payloads retain
   `int $0x80` regression coverage.

## Things to try

- Remove the `errorCode` marker write in `src/boot/fastsyscall.S`. Which
  self-test check fails first, and what happens to the probe's user stack
  pointer on return?
- Change `FMASK` to clear only `IF` (remove `TF`/`DF`/`AC` from `0x47700`).
  Run the self-test with a debugger single-stepping the entry stub: which trap
  arrives before the kernel's first instruction, and why is `AC` worth
  clearing?
- Delete the line in `initForkUserTaskFrame` that preserves `src.errorCode`.
  The fork self-test's total `sysret` count changes by one. Which return path
  did the child take instead, and why does the count still work out?
- Change `SYS_WAIT`'s rewind from `frame.rip - 2` to `frame.rip - 3` and run
  just the fork phase. Does the retried syscall land on a valid instruction,
  and what does that tell you about making the rewind depend on the entry
  path?
- Add a `SYS_GETPID` call to the fast probe and check what happens to the
  exact `fastEntries=19 sysret=15` summary. Which counter changes, and why
  does a return value still arrive in `RAX` after the GPR pops?
