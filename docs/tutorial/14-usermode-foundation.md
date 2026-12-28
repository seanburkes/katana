# 14. Crossing the Privilege Line: User Mode, Address Spaces, and Trap Recovery

Imagine handing a program a pointer and hoping it reads only what it was
supposed to read. In kernel mode, that hope is the entire contract: the CPU
does not check whether an address belongs to you, because there is no "you" yet.
Every kernel task we have built so far runs at privilege level 0 (CPL 0), can
execute `cli`, and shares one page-table root. A bug in a test worker can
overwrite the scheduler's task table, and a stray `out` instruction can talk to
hardware.

User mode changes the question from "does this code behave?" to "what can the
CPU prevent this code from doing?" Ring 3 cannot touch kernel pages, execute
privileged instructions, or disable interrupts. To get anything useful done, it
must ask the kernel through a controlled gate. And when it asks—or misbehaves,
or gets interrupted—the kernel has to arrive on a stack it can trust, save the
exact instruction pointer and registers, decide whether to resume or terminate
*that one task*, and return without corrupting everyone else.

This milestone builds that boundary and proves it under QEMU: five different
ring-3 faults are contained to their offending task, a minimal syscall ABI
works, two spinning user tasks are preempted by the timer, and the address
spaces they leave behind return every physical frame.

## One root is not enough

A four-level x86-64 page table is indexed by a 48-bit virtual address: bits
47:39 choose the PML4 entry, 38:30 the PDPT entry, 29:21 the PD entry, 20:12 the
PT entry, and the low 12 bits index a 4 KiB frame. A single PML4 has 512 entries;
each entry owns 512 GiB of virtual address space. Katana's kernel currently
uses:

- PML4 index 0 for the 64 GiB kernel VA arena at `0x0000004000000000` (MMIO,
  framebuffer, APIC, VirtIO BARs),
- PML4 indices 256 through 511 for the higher-half kernel image and HHDM.

Index 1, spanning `0x0000008000000000` to `0x000000FFFFFFFFFF`, was unused. That
is where user space goes. `src/paging.nim` now defines
`UserPml4Index = 1` and a fixed 512 GiB `UserAddressSpaceLimit`.

An address space is just a PML4 root frame. `createAddressSpace()`
(`src/paging.nim:448`) allocates a zeroed frame and copies every kernel entry
from the boot root, except index 1. It does not deep-copy the kernel's lower
tables: copying the PML4 entries shares the PDPT/PD/PT pages by reference, so
kernel mappings stay consistent across every address space. A user address
space therefore looks like:

```text
  PML4 index 0    -> shared kernel VA arena (0x0000004000000000..)
  PML4 index 1    -> owned user subtree (0x0000008000000000..)
  PML4 256..511   -> shared kernel image + HHDM
```

A user mapping has to set the U/S bit on **every** level of the walk, not just
the leaf PTE. If an intermediate entry says U/S=0, the CPU walks the table for
CPL 0 but raises a protection fault for CPL 3 even if the leaf says U/S=1. The
`nextTable` helper in `src/paging.nim` now receives a `user` flag and sets
`FlagPresent|FlagWritable|FlagUser` on newly created intermediate entries (and
promotes an existing shared ancestor only inside the user subtree).
`leafFlags` adds `FlagUser` to the leaf, so a user code page is
`Present|User|NX-clear` and a user data/stack page is `Present|Writable|User|NX`.

`mapAddressSpacePage()` (`src/paging.nim:492`) refuses addresses outside index 1,
requires `user: true`, and still enforces the earlier W^X and write-back cache
rules. The existing kernel `mapPage()` deliberately still rejects `user: true`
with `pgUserUnsupported`, because the kernel root has no user subtree.

### Switching roots and saying "this translation changed"

The CPU translates through whichever PML4 is in CR3. `switchAddressSpace()`
(`src/paging.nim:473`) writes CR3 only when the requested root differs from the
current one; that also flushes the non-global TLB entries on this single CPU.
`currentAddressSpaceRoot()` reads CR3 back and masks the low control bits.

Mapping a page into a non-active address space needs no invalidation. Mapping
or unmapping a page in the *active* one does. `invalidateRange()`
(`src/paging.nim:278`) is the single-CPU TLB seam: it validates a page-aligned
range and issues `invlpg` for each page. `mapPage`, `remapPage`, `unmapPage`,
and `mapAddressSpacePage` all route their flushes through it. Today it is still
a loop of single-page invalidations; the interface is what a later range-batch
or remote-shootdown implementation will plug into.

Destroying an address space is a nest of ownership questions. For this
milestone every user leaf is owned by the address space that mapped it, so
`destroyAddressSpace()` (`src/paging.nim:569`) walks only PML4 index 1, frees
every present leaf frame and every page-table frame in that subtree, clears the
user PML4 entry, and frees the root. It refuses with
`pgAddressSpaceActive` if the root is still in CR3. The model test in
`src/usertest.nim` creates two address spaces, maps the *same* virtual address
to two different frames, switches between roots, checks that the loaded value
changes from A to B, verifies the unmapped VA does not exist in the kernel root,
and finally checks `freeFrameCount()` returns to its starting value after
teardown.

## The hardware enters the kernel for you

Suppose ring-3 code executes `int $0x80`, or the timer fires while it is
looping. The CPU cannot keep using the user stack: the user stack is untrusted
memory in the user's own address space, and the kernel has to push its own
frame somewhere safe. The 64-bit Task State Segment (TSS) holds `rsp0`, the
kernel stack pointer loaded on a CPL 3 -> CPL 0 transition. Katana's TSS was
already present for the double-fault IST; `setTssRsp0()` (`src/exceptions.nim:199`)
writes offset 4 of that structure.

The task table now records a `kernelStackTop` for every task. When
`scheduleFromTrap()` switches to a task, it calls `setTssRsp0(nxt.kernelStackTop)`
before returning its saved frame, then `switchAddressSpace()` to the task's root
(or the kernel root for a kernel task). A ring-3 trap pushes the hardware frame
on that task's static kernel stack, so the saved register frame lives in the
same 16 KiB BSS stack the scheduler already owns.

The layout matters. On a CPL 3 interrupt, hardware pushes five 64-bit fields:
`ss`, `rsp`, `rflags`, `cs`, `rip`. Then the assembly stub pushes a normalized
error code and vector, and `katana_isr_common` pushes the 15 general-purpose
registers. The C `ExceptionFrame` (`sizeof == 160`) covers the registers through
`rflags`; for a user trap, two more qwords (`rsp`, `ss`) sit immediately after
it:

```text
higher address
  +160  user ss          (pushed by CPU on CPL3 -> CPL0)
  +168  user rsp         (pushed by CPU)
  +0    rflags           \
  +8    cs                |
  +16   rip               |  ExceptionFrame (160 bytes)
  +24   error code        |  pointer passed to Nim dispatcher
  +32   vector            |
  +40.. r15..rax         /
lower address
```

`initUserTaskFrame()` (`src/tasks.nim:139`) builds exactly that initial image at
`kernelStackTop - 176`. The tail is `rsp = UserStackTop` and
`ss = UserDataSelectorRpl3 (0x2B)`, the register frame has
`rip = UserCodeVa`, `cs = UserCodeSelectorRpl3 (0x33)`, `rdi = arg`, and
`rflags = 0x202` (IF=1). The next `iretq` in the existing trap-return path
performs the privilege drop for free; no new exit assembly path is needed.

The GDT grows two DPL-3 descriptors for user data at index 5 (selector `0x28`,
RPL 3 form `0x2B`) and 64-bit user code at index 6 (selector `0x30`, RPL 3 form
`0x33`). The IDT gate for vector `0x80` is built with type `0xEE` (interrupt
gate, DPL 3) instead of `0x8E`; the other gates stay DPL 0. Calling `int $0x80`
from CPL 3 therefore enters the same normalized ISR path as every other vector,
but the CPU first switched stacks through TSS `rsp0`.

Why `int 0x80` instead of the faster `syscall`/`sysret` pair? `SYSCALL` uses
MSRs (`STAR`, `LSTAR`, `FMASK`) and a custom register convention, and its return
path makes it much easier to accidentally return with the wrong RFLAGS or
user selectors. The interrupt gate reuses the frame layout, register save/restore,
and scheduler return hook we already verified. The syscall numbers and entry
path are isolated in `src/usermode.nim`, so a fast path can replace it later.

## Syscalls, fault containment, and the scheduler

`katanaExceptionDispatch()` (`src/exceptions.nim:419`) special-cases vector
`0x80` before the external-IRQ handler table: it skips telemetry, calls the
installed `syscallHandler`, then returns through the normal
`finishDispatch`/trap-return hook. A syscall is *not* an IRQ, so it does not
send an APIC EOI. `registerIrqHandler(0x80, ...)` is refused like the yield
vector.

The syscall ABI in `src/usermode.nim:228` is deliberately tiny:

- `rax = 1` (`SYS_WRITE`): copy up to 256 bytes from `rdi` length `rsi` to COM1.
  The kernel first verifies that the range lies in the user arena, every page
  is present and has the U/S bit, and the current CR3 is the calling task's
  address space. It writes one byte at a time with a bounded loop and returns
  the byte count (or `SysErr = 0xFFFFFFFFFFFFFFFF`).
- `rax = 2` (`SYS_EXIT`): terminate the current user task.
- `rax = 3` (`SYS_YIELD`): ask the scheduler to make a decision on trap return.

User writes go straight to COM1 (`serial.writeByte`), so the console's explicit
framebuffer policy from milestone 13 is untouched. The syscall path runs with IF
clear because the IDT gate is an interrupt gate.

Faults are the other half of the boundary. In `katanaExceptionDispatch`, a CPU
exception from `(frame.cs and 3) == 3` no longer prints a kernel diagnostic and
halts. It calls `userFaultHook(frame, vector)`. `userFaultHook`
(`src/usermode.nim:262`) records the vector, RIP, and CR2 (for `#PF`), prints a
bounded `USER: FAULT ...` line, and calls `taskTerminateCurrentInTrap()`
(`src/tasks.nim:327`). That marks only the running user task `tsDone`, increments
the existing exit audit, and sets a trap-schedule flag. The existing
`taskTrapReturnHook` sees the flag, runs `scheduleFromTrap()`, and switches to a
runnable task.

Kernel-origin exceptions still take the old fail-closed path: they print
`KATANA: EXC` and halt. If a user fault arrives with no fault hook installed,
the kernel prints `KATANA: USER EXC ... UNHANDLED` and halts rather than guessing.

There is a subtle ordering rule in `scheduleFromTrap()`. A terminating user task
still has a saved frame on its kernel stack and still owns an address space.
The scheduler must first choose the next task, set TSS `rsp0`, and switch CR3 to
the next root; only then can it call `destroyAddressSpace()` on the old task's
root. Destroying the root before the CR3 write would free page tables the CPU is
still translating through.

## A policy for state we do not save

Kernel tasks are built with `-mgeneral-regs-only`, and `check-elf` rejects any
FP/SIMD operand in the kernel disassembly. Ring-3 code is not compiled with that
flag restriction, so a user program could execute `fldz` or `movaps`. Katana
does not yet own per-task XSAVE/FPU state. One bad option is to leave the
registers live: task A's `xmm0` becomes task B's `xmm0`. Another is to trap every
use only after a lazy switch; that needs a handler that actually saves state.

For this milestone the policy is explicit: `userModeInit()`
(`src/usermode.nim:280`) sets `CR0.TS` (bit 3). Any ring-3 x87/SSE/AVX
instruction raises `#NM` (vector 7), and the user fault hook terminates that
task. The "FP use" test blob is two bytes, `D9 EE` (`fldz`), stored in
`.rodata.userprog` beside the other user payloads, so the kernel's executable
sections still contain no FP operands. Per-task XSAVE state remains a gate for
a later milestone; it will have to clear TS only once it actually knows how to
save and restore the state.

## Guarding the stacks the kernel trusts

Each kernel task stack is a 16 KiB array in BSS. A stack overflow would run off
the low end into the next static object, and there was no detector. `tasks.nim`
now writes two 64-bit canary words at the bottom of every non-boot task stack on
spawn and checks them at the top of every `scheduleFromTrap()`. A mismatch calls
`taskFail("stack canary corrupt")` and halts. This is a canary rather than a
hardware guard page because the kernel image is mapped linearly and unmapping one
4 KiB page inside the BSS would require splitting the kernel's huge mapping; a
guard page can follow once stack allocation is page-owned.

The canary check is verified positively (all task canaries are intact after the
user-mode workload) and negatively (`-d:KatanaUserTest=2` spawns a kernel task
that corrupts its own canary and yields). The negative boot stops with:

```text
KATANA: BOOT OK
KATANA: TASK FAIL: stack canary corrupt
```

## The ring-3 payloads and what actually happened

The user programs are tiny, position-independent blobs in
`src/boot/usermode.S`, linked inside `.rodata.userprog`. They are copied byte for
byte into freshly allocated user RX frames at `UserCodeVa =
0x0000008000000000`; their data page is at `+0x1000` and stack page at
`+0x2000` (top `+0x3000`). `userCreateTask()` (`src/usermode.nim:173`) creates
the address space, copies code/data into owned frames, maps an empty stack page,
and calls `taskSpawnUser()`. On any failure it destroys the partially built
address space instead of leaking frames. `taskSpawnUser()`
(`src/tasks.nim:235`) transfers address-space ownership to the task slot.

The linker addresses of the blobs in the kernel image are around
`0xffffffff80024800` (`nm -n build/kernel.elf`):

```text
ffffffff80024800 R katana_user_probe_start
ffffffff80024830 R katana_user_spin_start
ffffffff80024890 R katana_user_fault_kernel_start
ffffffff800248a0 R katana_user_fault_code_start
ffffffff800248c0 R katana_user_fault_unmapped_start
ffffffff800248d0 R katana_user_fault_priv_start
ffffffff800248e0 R katana_user_fault_fp_start
```

After the copy, the same bytes execute at `0x0000008000000000`. The probe does
`SYS_WRITE`, `SYS_YIELD`, `SYS_EXIT`, in that order. The test run
(`just test-user`) observes:

```text
KATANA: BOOT OK
RING3: probe ok
USER: FAULT vec=14 rip=0x000000800000000a cr2=0xffffffff80000000
USER: FAULT vec=14 rip=0x000000800000000a cr2=0x0000008000000000
USER: FAULT vec=14 rip=0x000000800000000a cr2=0x0000008000100000
USER: FAULT vec=13 rip=0x0000008000000000
USER: FAULT vec=7 rip=0x0000008000000000
T1 startT2 startT1 done
T2 done
USER: syscalls=9 writes=5 yields=1 exits=3 faults=5 pf=3 gp=1 nm=1
KATANA: USER OK
```

Read that fault list carefully; each line proves a different piece of the
privilege boundary:

- `cr2=0xffffffff80000000`: a ring-3 load from the kernel's higher-half image
  base faults because no user-accessible mapping exists there.
- `cr2=0x0000008000000000`: writing to the user code page faults even though
  the address is user-mapped, because the leaf is readable/executable but has
  the Writable bit clear.
- `cr2=0x0000008000100000`: an unmapped user-range address faults instead of
  silently wrapping or falling through.
- `vec=13`: `cli` at CPL 3 raises `#GP`; the I/O privilege level is zero, so the
  instruction is not allowed.
- `vec=7`: `fldz` raises `#NM` because `CR0.TS` is set. No user task gets to
  silently own the FPU registers.

All five tasks reach `tsDone` and are rescheduled away; none prints a
`KATANA: EXC` or halts the kernel. The three `#PF` entries report the same
`rip=0x000000800000000a` because all three fault blobs share the same
`movq (%rax), %rax` instruction offset after their `movabs`.

The spinner test enables timer preemption with a 1 ms quantum and spawns two
ring-3 tasks whose code writes an 8-byte start tag, spins on `rdtsc` for 30 ms,
writes an 8-byte done tag, and exits. Neither calls `yield`. The output

```text
T1 startT2 startT1 done
T2 done
```

shows the second task starting before the first finishes, and the test also
requires `preemptSwitches` and `preemptTicks` to increase. This is the timer
interrupt arriving while CPL 3 is active, taking TSS `rsp0`, switching CR3 to
the other user address space, and later resuming the first task's user frame.
No syscall is involved in that switch.

After both spinner tasks finish, the kernel is back on the boot root, all task
canaries are intact, `TSS.rsp0` is back to 0, and the frame allocator has
returned to its pre-test count.

## Running it

```sh
just build
just check-elf
just test-user
```

`just check-elf` still rejects FP/SIMD operands in executable code, undefined
symbols, TLS, and writable-executable segments. `just test-user` runs both
variants and prints:

```text
  ok    positive: ring-3 write/yield/exit, 5 contained faults, preempted spinners (build/serial-user-1.bin)
  ok    canary: corrupted stack canary fails closed (build/serial-user-2.bin)
user: all variants passed
```

The fast regression check and the pre-existing suites also pass:

```sh
just check
just test-paging
just test-tasks
just test-sched
just test-exceptions
```

The existing paging test still expects `pgUserUnsupported` when asking the
kernel root for a user mapping, and the deliberate `#GP`/`#PF`/`#DF` exception
tests still halt on kernel-origin exceptions as before.

## What this milestone verified and what it did not

Verified under QEMU/OVMF:

- Two address-space roots share kernel mappings but map the same user VA to
  different frames; `CR3` switching observes the difference; `invalidateRange`
  validates its range and reloads the TLB; destroying an active root is refused;
  destruction returns every frame to the allocator.
- `int 0x80` enters a DPL-3 IDT gate, dispatches `SYS_WRITE`/`SYS_YIELD`/`SYS_EXIT`
  from CPL 3, and returns through the existing `iretq` path.
- Ring-3 `#PF` (unmapped, write-protected, kernel address), `#GP` (`cli`), and
  `#NM` (`fldz` with `CR0.TS`) terminate only the offending task.
- Timer preemption switches between two CPL-3 tasks without their cooperation.
- Every non-boot static stack has a checked canary; corruption fails closed.
- Normal boot remains one `KATANA: BOOT OK`; `just test-all` stays green.

Not implemented or verified:

- Per-task XSAVE/FPU/SIMD state; user code that uses FP remains fatal by design.
- `SYSCALL`/`SYSRET`, PCID/ASID, non-global TLB optimization, and TLB shootdown
  on another CPU (there is no SMP yet).
- `copy_from_user`/`copy_to_user` with page-fault fixup for concurrent unmapping;
  syscalls validate page tables under IF=0 on a single CPU and assume the user
  mapping does not change underneath them.
- `fork`/`exec`, demand paging, shared user mappings, COW, a process API, or a
  user-facing `load_elf` path; test payloads are raw byte blobs.
- Hardware guard pages for kernel stacks (canaries only), and user-visible
  console policy (syscall output still goes to COM1).

## Summary

1. `src/paging.nim` adds address-space roots over PML4 index 1, user mappings
   with U/S on every level, `switchAddressSpace()`, `invalidateRange()`, and
   subtree/leaf ownership teardown.
2. `src/exceptions.nim` adds DPL-3 user code/data GDT entries, a DPL-3 `int 0x80`
   syscall gate, TSS `rsp0` programming, and a user fault hook path while
   keeping kernel exceptions fail-closed.
3. `src/tasks.nim` adds user task frames with the CPU-pushed `rsp`/`ss` tail,
   per-task kernel stack tops for TSS `rsp0`, CR3 switching and deferred
   address-space destruction in the scheduler, trap-context termination, and
   stack canaries.
4. `src/usermode.nim` and `src/boot/usermode.S` provide the syscall ABI, user
   fault containment, the `CR0.TS` no-FP policy, and small ring-3 test payloads.
5. `src/usertest.nim` and `tools/boot/test-user.sh` prove the address-space
   model, ring-3 syscalls, five contained faults, timer preemption, canary
   detection, and frame-clean teardown.

## Things to try

- Remove the `FlagUser` propagation in `nextTable()` for one intermediate level
  and run `just test-user`. Which fault vector appears on the first user access,
  and which CR2 value is reported?
- Change the syscall gate descriptor back to `0x8E` (DPL 0) and see what
  `int $0x80` from CPL 3 reports. Why does the CPU reject the instruction before
  the handler runs?
- Add a `SYS_WRITE` test with a buffer that crosses from the user data page into
  the unmapped next page. Why must `validUserRange()` check every page in the
  range rather than only the starting pointer?
- Spawn two user tasks with the same VA mapped to different data pages and have
  each write a different byte through that VA. Which page does each task see,
  and what happens to the other task's frames after one exits?
- Set `CR0.TS` to 0 (and add XSAVE/XRSTOR or save the x87 state) in a scratch
  build. What breaks first if two user tasks both `fldz` before the scheduler
  switches between them?
