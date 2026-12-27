# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — Scheduler policy seam & weighted fair sharing

**Learning goal.** Learn how to separate scheduling mechanism from scheduling
policy in a fixed-pool, single-CPU kernel, and how to implement auditable
weighted fair sharing without dynamic allocation. Introduce a static policy seam
with the existing round-robin picker as a reference policy and one weighted
virtual-runtime policy; let the policy own the next timer deadline so one-shot
preemption is re-armed after every scheduling decision, including a same-task
repick. Policy selection happens once at boot; runtime hot-swap is deliberately
deferred.

**Policy decisions to pin before coding.**
- Mechanism stays in `scheduleFromTrap`: save/restore `ExceptionFrame`, IRQ
  depth/RFLAGS, stacks, and per-task state. The policy only observes task
  transitions and returns the next task plus the next deadline; scheduling still
  runs only on the interrupt/exception return path, never inside an ISR body.
- The policy seam is static and allocation-free: a fixed `SchedPolicyId` enum and
  static dispatch (or a procedure table) over policies built into the kernel.
  No dynamic plugin loading, no runtime policy hot-swap. Selection is accepted
  only before the scheduler starts (before any non-boot task or preemption); a
  selection attempt after start is refused and counted.
- Two policies: `RoundRobin` (existing `pickNextReady` order, kept as the
  regression/reference policy) and `WeightedFair` (weighted virtual runtime).
  Default boot policy is `WeightedFair`; the existing concurrency test selects
  `RoundRobin` explicitly to preserve its deterministic alternation check.
- `WeightedFair` uses per-task `weight` (fixed at spawn, nonzero; no runtime
  weight changes) and `vruntime` advanced from the calibrated monotonic clock
  (`uptimeNs`) scaled by weight. Picking chooses the runnable task with the
  smallest `vruntime` with a deterministic tie-break (task ID). A woken task's
  `vruntime` is floored at the current minimum so sleeping does not bank
  unbounded credit; blocked time is not charged to `vruntime`. All arithmetic
  must saturate or otherwise define overflow behavior; `vruntime` never moves
  backwards.
- The scheduler decision owns timer arming: the policy returns the next deadline
  (a fixed quantum in this milestone) alongside the next task. The timer
  callback only marks preemption pending; the return path clears it and arms the
  next one-shot deadline from the decision result. A same-task repick still
  performs the decision and re-arms. With preemption disabled no scheduler timer
  is armed (normal boot stays tickless).
- Policy state is static and indexed by `TaskId`; weighted-policy fields do not
  live in the core `Task` record. Policy hooks receive spawn/block/wake/exit and
  switch-in/switch-out events so the policy owns its accounting boundary.

**Ordered checkpoints.**
1. Add `src/scheduler.nim` (or a clearly isolated policy module): `SchedPolicyId`,
   policy hook interface (init, spawn, wake, block, exit, switch-out/switch-in,
   decide-next returning `(nextId, deadlineNs)`), static dispatch, boot-time
   selection with start-time refusal and audit counter.
2. Implement `RoundRobin` reproducing current `pickNextReady` behavior exactly
   and `WeightedFair` with per-task weight/vruntime, monotonic-clock runtime
   accounting, wake floor, deterministic tie-break, and overflow rules. Add
   audit counters for policy decisions, same-task repicks, timer re-arms, and
   separate policy-decision vs switch cost (TSC max/last).
3. Rework preemption in `src/tasks.nim`: remove the fixed-quantum
   self-rescheduling callback, have the callback only set pending, arm/cancel the
   one-shot deadline from the scheduling decision (including same-task repick and
   yield), and preserve enable/disable behavior and tickless normal boot.
4. Integrate policy hooks into spawn/block/wake/exit/trap-return paths and add
   spawn-time weight assignment (bounded, default weight) used by tests.
5. Add deterministic policy self-tests (synthetic time, no hardware timers) plus
   QEMU test variant(s) and `tools/boot/test-sched.sh` / `just test-sched`:
   equal-weight deterministic schedule; unequal weights producing proportional
   share within a stated tolerance and satisfying a simple lag bound; no
   starvation across slots; wake floor prevents credit banking; blocked time not
   charged; same-task repick re-arms the timer and preemption continues; timer
   is not armed while preemption is disabled; `RoundRobin` preserves prior task
   ordering; post-start policy selection is refused and counted.
6. Wire test defines/variants, `just test-sched`, interface contract in
   `docs/phase0-contract.md`, and keep every earlier suite green.

**Reproducible commands.**
```sh
just build
just check-elf
just test-sched
just test-tasks
just test-all
```

**Acceptance criterion.**
- Normal boot still prints exactly one `KATANA: BOOT OK\n`, enters the tickless
  idle loop, and arms no scheduler timer.
- `just test-sched` runs both boot-time policies and each boot prints
  `KATANA: SCHED OK\n` exactly once after `KATANA: BOOT OK`, then halts, with no
  `PANIC`, `BOOT FAIL`, `TASK FAIL`, `SCHED FAIL`, `EXC`, or `IRQ` diagnostic.
- The self-test proves: `RoundRobin` matches the previous scheduling order;
  `WeightedFair` gives equal tasks equal share and unequal weights proportional
  share (within the documented tolerance) with no starvation; wake floor bounds
  credit; blocked time is not charged; same-task repick re-arms the timer and
  preemption still fires; disabled preemption arms no timer; policy selection
  after start is refused; policy-decision cost is measured separately from the
  context switch.
- Existing `just test-tasks` still passes, and `just check-elf` still shows no
  FP/SIMD operands, TLS, or dynamic sections.

**Verification checks.**
- `just check` (build, ELF contract, boot smoke).
- `just test-sched`, `just test-tasks`, `just test-all` (all prior milestones
  unchanged).
- Inspect policy symbols with `nm build/kernel.elf` and the disassembly of the
  decision/return path; record observed counters, timer re-arm count, and
  measured decision cost in the tutorial.
- Write `docs/tutorial/07-scheduler-policy-and-fair-sharing.md` from observed
  serial output and register/state evidence.

**Out of scope.** Runtime policy hot-swap or dynamic policy loading, EEVDF-style
eligibility/virtual deadlines, priorities/real-time classes/priority
inheritance, SMP/per-CPU run queues, deferred-work queues, per-task trace rings
and broader observability, stack guard pages/hardening, per-queue wait lists,
user-mode tasks and FP/SIMD context save/restore.

## Later
