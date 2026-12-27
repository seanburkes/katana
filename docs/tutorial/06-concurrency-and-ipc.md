# 06 — Cooperative tasks, timer preemption, and bounded message queues

## The question

Everything Katana has run so far has been one linear call stack. Interrupts
can preempt that stack, run a handler, and return, but there is still only one
thing the kernel is *doing*. The next question is not "how do we run two
functions at once?" — it is **whose execution state is saved, where does it
live, and who is allowed to switch it?**

A task is more than a function pointer. It needs a stack that survives being
descheduled, a saved register frame that can be resumed with `iretq`, an owner
that knows when the stack may be reused, and a rule about which CPU state is
*not* part of the task. Once tasks exist, they need a way to hand each other
bounded messages without spinning forever or losing wakeups. This milestone
builds those pieces in two stages, matching the roadmap:

1. **Cooperative tasks first.** Build a fixed pool of tasks with static stacks
   and a single context-switch path through the existing interrupt return,
   so yielding, exiting, and later preemption all use the same saved frame.
2. **Timer preemption second.** Arm a one-shot timer callback that sets a
   pending flag; when the timer ISR returns, the scheduler may redirect the
   return frame to another ready task. Scheduling decisions happen only on the
   ISR-return path, never inside a handler body.
3. **Bounded IPC last.** Add fixed-capacity single-producer/single-consumer
   queues with explicit acquire/release publication and blocking send/receive
   that parks a task until a waiter wakes it.

Normal boot still prints exactly one `KATANA: BOOT OK\n` and enters the
tickless idle loop. The scheduler tick is armed only when a test explicitly
enables preemption.

## The context-switch contract

### What must survive a switch?

Katana is compiled freestanding with `-mgeneral-regs-only`, and
`just check-elf` rejects any FP/SIMD register operand in the disassembly.
That gives us a deliberate, testable policy: **kernel tasks own only
general-purpose registers and their stack; there is no FP/SIMD task state.**
Before ring-3 tasks exist, that policy will have to grow an `XSAVE`/`XRSTOR`
area and CR0.TS handling, but adding unused FP save code now would be a
speculative abstraction. The policy is written at the top of `src/tasks.nim`.

The saved register picture is already the one the interrupt stubs build. In
`src/exceptions.nim:38`, `ExceptionFrame` now exports every GPR field as well
as `vector`, `errorCode`, `rip`, `cs`, and `rflags`. The common ISR in
`src/boot/isr.S:447` previously restored `%rsp` from `%r12` (its saved frame
copy). Now it restores from the dispatcher's return value:

```asm
movq %r12, %rdi
call katanaExceptionDispatch
movq %rax, %rsp          /* may point to a different task's frame */
```

`katanaExceptionDispatch` (`src/exceptions.nim:342`) returns the frame pointer
to resume. Normally that is the same frame it was given; for a scheduler switch
it is another task's saved frame. Because the ISR's normal epilogue pops the
15 saved GPRs, drops the normalized vector/error words, and executes `iretq`,
switching tasks is just choosing a different stack pointer at that point.

```
higher addresses
+---------------------------+
| SS   (0x10)               |  <- long-mode iretq pops these too
| RSP  (entry stack)        |
| RFLAGS                    |
| CS   (0x08)               |
| RIP  (resume/task entry)  |
| errorCode                 |
| vector                    |
| rax ... r15               |  <- saved frame pointer = task.savedRsp
+---------------------------+
lower addresses
```

One subtlety showed up immediately in QEMU's interrupt log: a synthetic frame
that ended after `rflags` returned with `RSP=0`. The long-mode interrupt return
consumed two more qwords (RSP and SS) after RFLAGS. Existing ISR frames already
had those words because the CPU pushed them on entry; `initTaskFrame`
(`src/tasks.nim:95`) writes them explicitly after the `ExceptionFrame`, sets
the entry stack so `%rsp % 16 == 8` like a called function, and points RIP at
the exported bootstrap `katanaTaskStart` (`src/tasks.nim:84`). The bootstrap
reads the task's entry and argument from the task table, calls the entry, and
enters `taskExit`.

### Where the scheduler lives

`src/tasks.nim` owns a fixed table of `MaxTasks = 6` tasks and 16 KiB static
stacks in BSS. Task 0 is the boot context; spawned tasks get IDs 1–5. Stacks
are never allocated dynamically, and a completed `tsDone` slot can be reset
and reused only after its task has exited — the stack lifetime is explicit.

Yielding uses a software trap, vector `0x22` (`YieldVector` in
`src/exceptions.nim:32`). `katana_task_trap` in `src/boot/apic.S:126` is one
`int $0x22; ret` instruction. The dispatcher special-cases `YieldVector` like
an internal trap: no external handler lookup, no APIC EOI, no telemetry sample.
`registerIrqHandler` refuses to let anyone claim it and counts that refusal in
`yieldVectorRegistrations`.

Both cooperative yield and timer preemption funnel through
`taskTrapReturnHook` (`src/tasks.nim:317`) and `scheduleFromTrap`
(`src/tasks.nim:287`):

```
taskYield() / taskExit() / timer IRQ with preemptPending
        |
        v
int $0x22 / ISR return -> katanaExceptionDispatch (restores IRQ context to 0)
        |
        v
finishDispatch -> trapReturnHook
        |
        +-- YieldVector: scheduleFromTrap(frame, false)
        +-- TimerVector + pending: scheduleFromTrap(frame, true)
        |
        v
save current task: savedRsp = frame, IRQ depth/RFLAGS
mark running -> ready (unless blocked/done)
pick next ready task in round-robin order
restore next task's IRQ depth/RFLAGS
return next.savedRsp to assembly
```

`taskBlockCurrent` (`src/tasks.nim:197`) and `taskExit` set the current task's
state before trapping. A blocked or done task is saved but not made ready;
`taskWakeAll` (`src/tasks.nim:214`) scans the small table and flips matching
`tsBlocked` tasks back to `tsReady`.

### Per-task interrupt guard state

The previous milestone made `irqLock()`/`irqUnlock()` nesting-aware with a
global depth and saved outer RFLAGS. That is not enough once a task can block
while holding a guard: the next task must begin with its *own* IRQ bookkeeping,
not inherit the blocked task's depth. `exceptions.nim` therefore exports
scheduler-internal `irqRawDepth`, `irqRawSavedFlags`, and `irqSetRawState`.
At every switch, `scheduleFromTrap` saves the outgoing task's depth/flags into
its `Task` record and loads the incoming task's values. The guard object lives
on the task's stack and its depth check still matches when the task resumes;
the blocking path in `mqSendBlocking` relies on this directly.

A yield attempted from interrupt context is not a context switch. `taskYield`
checks `irqInInterruptContext()` first, increments `yieldInIrqCountValue`, and
returns; the self-test verifies this with a self-IPI handler.

### Timer preemption without a tick

`taskEnablePreemption(quantumNs)` (`src/tasks.nim:249`) schedules a one-shot
timer deadline callback; `schedTickCallback` sets `preemptPending = true`,
increments the tick audit, and reschedules itself with
`timerScheduleAfter(quantumNs, ...)` while preemption remains enabled. When the
timer ISR returns, `taskTrapReturnHook` sees `TimerVector` plus the pending
flag and calls `scheduleFromTrap(frame, true)`. The timer handler has already
sent EOI before the dispatcher restores interrupt context and switches, so no
task is resumed with an in-service LAPIC vector still outstanding.

Normal boot never calls `taskEnablePreemption`, so no scheduler tick is queued
and the timer remains stopped in the idle loop. `taskDisablePreemption` cancels
the current one-shot token and clears pending state; after the preemption test
the self-test asserts `timerPendingCount() == 0` and `timerArmedState() == false`.

## Bounded message queues with explicit ordering

### A single-producer/single-consumer ring

`src/ipc.nim` defines `IpcMessage` and a fixed-capacity `MessageQueue`. Capacity
must be a power of two between 1 and `MaxMessageQueueCapacity = 8`; indices are
monotonic `uint32` values and the slot is `index and mask`. Producer `tail` and
consumer `head` are owned by their respective ends, so the queue is SPSC rather
than pretending to be a general multi-producer structure.

Publication is explicit in `src/boot/apic.S:134`:

```asm
katana_store_release_u32:
    movl %esi, (%rdi)
    mfence
    ret

katana_load_acquire_u32:
    movl (%rdi), %eax
    lfence
    ret
```

On x86-64 the hardware memory model is already strong, but the load/store
helpers make the ordering contract visible and stop the compiler from moving
the message payload across the index publication. `mqTrySend`
(`src/ipc.nim:58`) reads `head` with acquire, rejects when
`tail - head >= capacity`, writes the payload, then publishes `tail + 1` with
release. `mqTryRecv` (`src/ipc.nim:69`) acquires `tail`, rejects when
`head == tail`, reads the slot, and release-publishes `head + 1`. Wrapping is
free because the subtraction is modulo 2^32 and capacity stays far below the
half-range.

### Blocking without a lost wakeup

`mqSendBlocking` (`src/ipc.nim:80`) and `mqRecvBlocking` (`src/ipc.nim:94`) run
the check-and-sleep loop under `irqLock()`:

1. Try the operation inside the guard.
2. On success, `taskWakeAll(addr q)` wakes any tasks blocked on the queue,
   unlock, and return.
3. On `mqFull`/`mqEmpty`, call `taskBlockCurrent(addr q)` while still holding
   the guard, then unlock after resuming and retry.

The guard is what closes the race. A timer interrupt cannot run between
observing "queue full" and marking the task blocked because interrupts are
masked for that whole interval; the sleeping task's guard state is saved per
task, and the task that frees space later wakes all waiters under its own
guard. If a wake arrives before the task blocks, the producer/consumer cannot
have run in between. The tradeoff is a full table scan in `taskWakeAll`; with
at most five worker tasks that is appropriate now, and a wait list can replace
it when the pool grows.

## What the self-test proves

`src/concurrency.nim` is compiled in only when `KatanaTaskTest=1` and runs
before the normal idle loop. It checks, in order:

1. **Queue unit cases:** invalid capacities, uninitialized `mqInvalid`,
   full/empty statuses, FIFO payload order, count consistency, and wrap-around
   over repeated bursts.
2. **Cooperative round robin:** two workers each yield six times, recording
   their ID in a shared sequence and checking a stack-local marker and local
   array across every switch. One worker also holds an `irqLock()` guard across
   a yield and verifies guard depth and IF state afterward. The sequence must
   alternate `1, 2` and the two stack-local addresses must differ.
3. **Slot lifetime:** five workers fill the pool, a sixth spawn is refused and
   counted, all five exit, and a new spawn reuses a done slot.
4. **Timer preemption:** preemption is enabled with a 4 ms quantum, two workers
   spin on the TSC for 40 ms without yielding, and each records whether it saw
   the other's progress. The test requires both to finish, both to observe the
   peer, non-zero preempt-switch and tick counts, and the timer disarmed after
   disabling preemption.
5. **Blocking IPC:** a producer and consumer move 16 messages through a
   capacity-2 queue in exact FIFO order; both must accumulate blocked waits,
   the queue must be empty at the end, and neither may report an error.
6. **IRQ contract:** registering the yield vector is refused and counted; a
   self-IPI handler calling `taskYield()` increments the refused-yield audit
   without switching tasks.

## Observed evidence

Reproducible commands from the milestone worktree:

```sh
just check
just test-tasks
just test-all
```

Observed results:

```text
$ just test-tasks
tasks: KATANA: TASK OK (once) from build/serial-tasks.bin

$ just test-all
exceptions: all vectors passed
interrupts: all variants passed
irqsafety: KATANA: IRQSAFE OK (once) from build/serial-irqsafety.bin
memory: KATANA: MEM OK (once) from build/serial-memory.bin
paging: all variants passed
tasks: KATANA: TASK OK (once) from build/serial-tasks.bin
time: KATANA: TIME OK (once) from build/serial-time.bin

$ just check
...
  ok    no FP/SIMD register operands in disassembly
...
smoke: KATANA: BOOT OK (once) from build/serial-smoke.bin in 2047 ms
check: build 1800 ms, elf 181 ms, boot 2057 ms, total 4038 ms
```

Actual task object addresses and symbols from the built kernel:

```text
$ nm build/kernel.elf | grep -E 'katanaTaskStart|katana_task_trap|taskStacks|katanaExceptionDispatch'
ffffffff80005ac0 t katanaExceptionDispatch
ffffffff80001077 T katana_task_trap
ffffffff8000a480 t katanaTaskStart
ffffffff8005b8b0 b taskStacks__tasks_u43
ffffffff8000107a T katana_store_release_u32
ffffffff80001080 T katana_load_acquire_u32
```

The 96 KiB stack pool starts at `0xffffffff8005b8b0`; ids 1 and 2 therefore
own stacks at `0xffffffff8005f8b0` and `0xffffffff800638b0`. A QEMU `-d int`
trace of the self-test showed the boot task trapping from
`SP=ffff80000dbd4d28` and the two workers trapping from the distinct task
stacks, e.g. `SP=ffffffff800637f8` and `SP=ffffffff800677f8`. Timer IRQs
during the preemption phase arrived at `IP=ffffffff80001067`
(`katana_rdtsc`) and `IP=ffffffff80004c40` (the preemption spin loop), with
`v=20` vector 0x20 and `SP=ffffffff80063870` / `ffffffff80067870`, showing the
two CPU-bound workers actually being interrupted and resumed through their own
stacks.

## Deliberately not verified

Out of scope for this milestone: ring-3 tasks and user stacks, FP/SIMD
save/restore (`XSAVE`/`XRSTOR`, CR0.TS), system calls, SMP/per-CPU scheduling
and locks, priorities or inheritance, dynamic stack allocation, multi-producer
or multi-consumer queues, queue close semantics, and capability enforcement of
stack/message ownership. The scheduler is single-CPU and uses global IRQ
masking around brief metadata updates; it is not a claim about multikernel
correctness.

## Summary

1. `ExceptionFrame` exposes the full saved context, and
   `katanaExceptionDispatch` now returns the frame pointer that assembly
   restores — making cooperative yield, exit, and timer preemption one
   mechanism on the ISR return path.
2. `src/tasks.nim` provides a fixed task pool, static stack lifetime, a
   software yield vector `0x22`, per-task interrupt-guard state, timer
   preemption driven by the existing one-shot deadline queue, and audit
   counters for switches, blocks, yields, exits, and refused yields in IRQ
   context.
3. `src/ipc.nim` implements bounded SPSC rings with release/acquire index
   publication, blocking send/receive with no lost wakeups, and a fixed
   capacity that rejects misuse explicitly.
4. `just test-tasks` and `just test-all` pass, while `just check` confirms the
   ELF still has no FP/SIMD operands, TLS, dynamic sections, or undefined
   symbols.

## Things to try

- Change `MaxTasks` from 6 to 2 and rerun `just test-tasks`. Which phase fails
  first, and does the failure message tell you it was capacity rather than a
  scheduling deadlock?
- Add a third busy worker to the preemption phase and count how many times
  each task is switched out per 40 ms. How does the 4 ms quantum trade off
  against progress granularity?
- Replace `mfence`/`lfence` in `katana_store_release_u32` /
  `katana_load_acquire_u32` with plain moves and inspect the generated Nim C
  around `mqTrySend`. Which compiler reordering are the helpers preventing?
- Make `taskWakeAll` wake only one waiter and reason about a capacity-2 queue
  with two producers. Where does the single-producer ownership invariant stop
  saving you?
- Move the timer preemption switch before `apicEoi()` in the timer handler and
  see what breaks in the IPI/self-test path. Why is EOI-before-switch part of
  the contract?
