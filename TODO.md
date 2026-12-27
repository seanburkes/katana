# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — Concurrency & IPC

**Learning goal.** Learn how a kernel owns execution contexts and passes bounded
messages between them: define what a saved task context contains, who owns each
task stack and when it is reclaimed, and how a timer interrupt can preempt a task
without corrupting interrupt state. Then add fixed-capacity message queues with
explicit acquire/release ordering and task blocking/wakeup.

**Policy decisions to pin before coding.**
- Kernel tasks own only general-purpose register state; the kernel is compiled
  `-mgeneral-regs-only` (already enforced by `check-elf` disassembly), so no task
  may use FP/SIMD state. User-mode FP/SIMD save/restore is out of scope and must
  be defined before any ring-3 task is added.
- Task stacks are static, fixed-size BSS slots. A task owns its stack until it
  exits; a completed slot may be reused only after transition to `tsDone`.
- All task switches happen on the interrupt/exception return path: save the full
  `ExceptionFrame` pointer, pick the next ready task, and return the frame pointer
  the assembly restores with `iretq`. Scheduling never happens inside an ISR body.
- Interrupt guard depth and saved outer RFLAGS become per-task state saved and
  restored at switch time, so a task may block while holding `irqLock()`.
- Message queues are single-producer/single-consumer bounded rings (power-of-two
  capacity, fixed slot array) using release stores and acquire loads for published
  indices. Blocking send/receive sleeps a task on the queue and wakes waiters under
  an IRQ guard to close lost-wakeup races.

**Ordered checkpoints.**
1. Extend `ExceptionFrame` with exported GPR fields, make
   `katanaExceptionDispatch` return the frame pointer to resume, add the
   `0x22` software yield vector and task-fail closed handling, and make assembly
   restore from the returned pointer.
2. Add `src/tasks.nim`: fixed task table (`MaxTasks = 6`, task 0 is the boot task)
   and static 16 KiB stacks, synthetic initial `ExceptionFrame`, cooperative
   `taskYield`, `taskExit`, per-task IRQ state, spawn/reuse rules, and audit
   counters for yields, blocks, exits, and switches.
3. Add timer-driven preemption in `src/tasks.nim`: a self-rescheduling one-shot
   timer callback sets a pending flag; dispatch switches between ready tasks on
   timer-IRQ return after EOI. Keep normal boot tickless by enabling preemption
   only explicitly.
4. Add `src/ipc.nim`: bounded SPSC `MessageQueue`, acquire/release assembly
   helpers, nonblocking `mqTrySend`/`mqTryRecv`, blocking `mqSendBlocking`/
   `mqRecvBlocking` with `taskBlockOn`/`taskWakeAll`, status/error cases.
5. Add `src/concurrency.nim` and `tools/boot/test-tasks.sh` covering: queue
   unit ordering/full/empty/wrap/invalid cases; cooperative round-robin order
   with local state and guard depth preserved across yields; stack-slot reuse
   after exit and spawn-capacity refusal; two CPU-bound tasks making interleaved
   progress under timer preemption; blocked producer/consumer FIFO delivery and
   wake counts; yield-in-IRQ audit refusal.
6. Wire `tasksInit()` into `src/kernel.nim`, test variant selection
   (`KatanaTaskTest=1`), `just test-tasks`, and the Interface Contract table in
   `docs/phase0-contract.md`. Keep every earlier suite green.

**Reproducible commands.**
```sh
just build
just check-elf
KATANA_NIM_DEFINES="-d:KatanaTaskTest=1" just build
just test-tasks
just test-all
```

**Acceptance criterion.**
- Normal boot still prints exactly one `KATANA: BOOT OK\n`, enters the tickless
  idle loop, and arms no scheduler tick.
- `just test-tasks` prints `KATANA: TASK OK\n` exactly once after `KATANA: BOOT OK`,
  then halts, with no `PANIC`, `BOOT FAIL`, `TASK FAIL`, `EXC`, or `IRQ` diagnostic.
- The self-test proves: deterministic cooperative alternation; full GPR/stack
  state and per-task IRQ guard depth survive a context switch; completed task
  stacks are reused only after exit and spawn refuses past capacity; timer
  preemption makes two non-yielding tasks see each other's progress and increments
  preempt-switch accounting; blocking SPSC queue delivers all messages in FIFO
  order, observes full/empty blocks, wakes waiters, and wraps its ring; yield from
  an IRQ handler is refused and counted.
- `just check-elf` still shows no FP/SIMD register operands and no TLS/dynamic
  sections.

**Verification checks.**
- `just check` (build, ELF contract, boot smoke).
- `just test-tasks`.
- `just test-all` (prior milestones unchanged: exceptions, memory, paging,
  interrupts, time, irqsafety, tasks).
- Inspect `nm build/kernel.elf | grep -E 'taskStacks|katanaTaskStart|katana_task_trap'`
  and the disassembly of the task switch/trap path; record observed output in
  the tutorial.

**Out of scope.** User-mode tasks/ring-3 stacks, FP/SIMD context save/restore,
ring-3 syscalls, SMP/per-CPU scheduling or locking, priority/inheritance,
dynamic stack allocation, multiple producers/consumers on one queue, closing
queues, and capability enforcement of stack/message ownership.

## Later
