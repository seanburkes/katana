# Concurrency, Scheduling & IPC Research Notes

Working research log for task scheduling, context ownership, preemption, and
inter-task message passing. This is not a roadmap commitment: the near-term
targets below are the shortlist most relevant to Katana now, while the
far-horizon table records directions that need a concrete prerequisite first.

Last prioritized: 2026-12-27.

## Current Katana baseline

`docs/tutorial/06-concurrency-and-ipc.md` leaves us with a deliberately small
single-CPU concurrency foundation:

- A fixed pool of `MaxTasks = 6` tasks with static 16 KiB BSS stacks; task 0 is
  the boot context and completed slots may be reused only after `tsDone`.
- Cooperative `taskYield`/`taskExit` through software trap vector `0x22`, and
  timer preemption through a self-rescheduling one-shot APIC deadline callback
  that sets a pending flag checked only on ISR return.
- One unified context-switch path: `katanaExceptionDispatch` returns the
  `ExceptionFrame` pointer that assembly restores with `iretq`; interrupt
  guard depth and saved RFLAGS are saved/restored per task.
- Bounded single-producer/single-consumer message queues (`MaxMessageQueueCapacity
  = 8`, power-of-two capacity) with explicit `store_release`/`load_acquire`
  index helpers and blocking send/receive using `irqLock`, `taskBlockCurrent`,
  and a global-scan `taskWakeAll`.
- Kernel tasks own only general-purpose registers: `-mgeneral-regs-only` is
  enforced by `check-elf` disassembly; no FP/SIMD context exists yet.
- The scheduler policy seam and weighted fair policy are implemented
  (`docs/tutorial/07-scheduler-policy-and-fair-sharing.md`), and the
  user-mode foundation now adds CR3-switched per-task address spaces, a DPL-3
  `int 0x80` syscall gate, TSS `rsp0` kernel stacks, contained ring-3 faults,
  stack canaries, and a `CR0.TS` no-FP policy (`docs/tutorial/14-usermode-foundation.md`).
- No SMP/per-CPU run queues, no deferred-work queue, no per-queue wait list,
  no page-owned stack guard pages, and no XSAVE/FPU context save yet.

Good near-term targets must fit this single-CPU, fixed-pool, freestanding-Nim
world, remain testable under QEMU with `just test-tasks` or a sibling self-test,
and avoid importing Linux-scale policy/framework machinery before the mechanism
seam is justified.

## Prioritization lens

Rank research against these goals first:

1. **Simplicity & verifiability** — small state machines, explicit invariants,
   deterministic self-tests, and no hidden allocation or wakeup paths.
2. **Isolation & ownership** — who owns a stack, a context frame, a queue
   endpoint, a waiter, or a wakeup right; avoid raw unmediated access.
3. **Determinism & latency** — bounded ISR work, predictable quantum and
   wake-to-run latency, tail latency, and observable missed re-arms.
4. **Extensibility & scalability** — a scheduler policy seam and per-CPU-ready
   runqueue shape before SMP/user-space scheduling delegation.

Secondary lenses for later: energy/oversubscription trade-offs, heterogeneous
accelerator scheduling, formal proof engineering, and real-time/mixed-criticality
priority protocols. Workload-specific database/GPU/LLM scheduler papers are
context unless their mechanism maps to a small kernel seam.

Suitability legend:

- **High** — directly useful in the current single-CPU fixed-pool kernel; small
  testable seam now.
- **Medium** — needs one adjacent feature (per-queue wait lists, user mode,
  deferred work, priorities, or SMP) before it becomes concrete.
- **Low** — needs a missing architectural pillar (ring 3, address spaces, SMP,
  device DMA, capability enforcement) or new hardware; keep as a design
  constraint, not a task.

## Near-term targets (ranked)

| Rank | Target | Horizon | Suitability now | First seam in Katana |
| ---: | :--- | :--- | :--- | :--- |
| 1 | Scheduler policy seam + auditable fair scheduling (virtual runtime/weights) | Next 1–2 milestones | High | Replace hardcoded `pickNextReady` round-robin in `src/tasks.nim` with an explicit `Scheduler`/`RunQueue` seam; add per-task vruntime/weight and re-arm invariants |
| 2 | State-machine model tests for task/waiter/queue transitions and wakeups | Next milestone | High | Extract a pure task/queue state model from `tasks.nim`/`ipc.nim`; exhaustively explore small configs and inject deterministic preemption points |
| 3 | Per-queue wait lists, FIFO wake-one, MPMC/fairness and endpoint ownership | Next 1–2 milestones | Medium–High | Replace `taskWakeAll` global scan with per-queue waiter tokens; add closed/revoked states and test fairness before capability enforcement |
| 4 | Deferred-work queue and wake-to-run latency contract | With first real deferred consumer | Medium–High | Move unbounded/device completion work out of ISR callbacks into a bounded deferred queue drained by a task; timestamp IRQ-to-task-wake |
| 5 | ~~Task context and stack hardening (canary, user-frame ABI, no-FP policy)~~ (done in milestone 14); page-owned guard pages + XSAVE remain | Done / next | High | Static stack canaries, TSS `rsp0` user frames, user-fault containment, and `CR0.TS` landed; next step is real XSAVE/FPU ownership and guard pages when user processes arrive |
| 6 | Per-task scheduling/wait observability and tail-latency accounting | Next milestone | High (low cost) | Allocation-free per-task transition ring: runnable→running, block, wake, preempt, off-CPU duration, wake-to-run latency |

### 1. Scheduler policy seam and auditable fair scheduling

**Idea.** Stop hardcoding round-robin in `pickNextReady`. Introduce a small
policy boundary: per-CPU runqueue state plus policy operations for enqueue,
dequeue, pick-next, tick/quantum expiry, block/wake, and timer deadline
re-arming. Start with a weighted virtual-runtime policy (stride or an
EEVDF-style eligibility/lag model) and keep round-robin as a reference policy.
Make the invariant surface explicit: each runnable task's lag/eligibility,
quota accounting, and the exact condition that arms the next one-shot deadline
(including the "same task repicked" fast path).

**Why Katana.** Round-robin proves the switch mechanism but has no fairness
accounting, weights, deadlines, or wakeup-preemption rule. Every future feature
— interactive latency, priority classes, real-time budgets, user-space
scheduling delegation — wants a policy seam. ASTERINAS shows that a tiny
`safe Rust` OS framework can expose `Scheduler` and `RunQueue` trait injection
without giving up TCB minimality; the formal-scheduling work gives reusable
proof patterns for FIFO/stride/CFS-style policies; and the Linux EEVDF hrtick
fix is a concrete reminder that one-shot re-arm on repick is a real bug class.
Katana already has the one-shot deadline queue, so measuring and testing these
invariants is cheap here.

**Concrete probes.**

- Define a narrow `SchedulerPolicy`/`RunQueue` interface in Nim (static
  dispatch or small procedure table, no dynamic plugin loading) around the
  existing task table; keep `pickNextReady` behavior available as the baseline
  policy for regression tests.
- Add per-task `weight`, `vruntime`/`deadline`, and `sliceUsed` fields; advance
  virtual time only from the calibrated TSC clock and account for off-CPU time
  on wake.
- Write a deterministic virtual-clock test: tasks with equal/unequal weights,
  sleeping/waking tasks, and same-task repick at quantum expiry; assert lag
  bounds, no starvation, and that the next timer deadline is re-armed after
  every decision (including pick == current).
- Measure context-switch and policy-decision TSC cost separately; keep ISR
  scheduling decision inside the return path bounded and branch-light.
- Borrow EEVDF eligibility/lag semantics only as far as they can be stated in
  a short invariant/property list; do not import Linux's full cgroup/load-balance
  machinery.

**Reading.**

- **Asterinas: A Linux ABI-Compatible, Rust-Based Framekernel OS with a Small
  and Sound TCB** — ATC 2025, [arXiv:2506.03876](https://arxiv.org/abs/2506.03876).
  OSTD exposes `Scheduler` and `RunQueue` traits for safe policy injection while
  keeping the privileged TCB minimal; good model for separating mechanism from
  scheduling policy.
- **A Comparative Formal Verification Framework for General-Purpose CPU
  Scheduling in Rocq** — [arXiv:2611.37651](https://arxiv.org/abs/2611.37651) —
  2026. Machine-checks FIFO, SJF, Lottery, MLFQ, Stride, and CFS-style
  virtual-runtime schedulers and identifies reusable minimum-key, layered-
  priority, and ticket-interval proof patterns; useful checklist for which
  invariants a small policy exposes.
- **Restoring Fair Hrtick Re-arming After Same-Task Repicks in the Linux EEVDF
  Scheduler** — [arXiv:2611.19893](https://arxiv.org/abs/2611.19893) — 2026.
  A real one-shot timer re-arm bug in a virtual-deadline scheduler; directly
  analogous to Katana's self-rescheduling preemption tick when the picked task
  is unchanged.
- **AKTS: Sub-Microsecond Kernel Policy Switching for Language-Model Agents** —
  [arXiv:2609.12276](https://arxiv.org/abs/2609.12276) — 2026. Pre-verifies a
  policy library once, then switches via an index in ~920 ns p50; future
  context for safe policy switching, not a near-term requirement.
- **Unfair by design: eBPF-based scheduling of mixed database workloads** —
  [arXiv:2605.02377](https://arxiv.org/abs/2605.02377) — 2026. Shows EEVDF
  fairness assumptions can disadvantage bursty time-sensitive tasks and that
  placement/wakeup policy matters beyond the pick function.

**Gate to promote.** Promote immediately: the current round-robin picker is the
seam to replace. Keep policy state allocation-free and add one policy at a time;
defer policy hot-swapping, eBPF-style extensibility, and cross-core load
balancing until the single-CPU policy invariants and measurements are stable.

### 2. State-machine model tests for tasks, waiters, and wakeups

**Idea.** Treat the scheduler/queue interaction as a small explicit state machine
and test it exhaustively or semi-exhaustively before adding more concurrency
features. Model task states (`ready`, `running`, `blocked`, `done`), wait
registration, send/receive transitions, queue full/empty, IRQ guard nesting,
and timer pending bits. Explore interleavings under a deterministic schedule
injector so a preemption or wake can be forced between any two transitions, not
only when QEMU happens to interrupt at the right instruction.

**Why Katana.** The current kernel already has subtle cross-cutting state:
a task can block while holding an IRQ guard, a wake can race with a block
attempt, a timer tick can fire during a send/receive retry, and task slots are
reused only after exit. Our self-test exercises representative paths, but it
does not prove the absence of lost-wakeup or stale-waiter states. Converos
found exactly this class of bug (stale wait queues) in Asterinas concurrency
modules using practical model checking; RustMC/MachCSL show incremental paths
for verifying concurrent Rust/xv6 kernels; SECT and recent kernel concurrency
fuzzing show how much leverage comes from controlling scheduling points rather
than adding random stress.

**Concrete probes.**

- Extract a pure, allocation-free Nim model of the task table, queue indices,
  and waiter ownership (no hardware/Nim `volatile` in the model) that mirrors
  `tasks.nim`/`ipc.nim` transitions. Drive it with BFS/DFS over small bounds
  (`MaxTasks = 3`, queue capacity 1–2) on the host or in a test build.
- Define invariants to check after every step: `tsBlocked` implies a valid
  waiter registration; `tsReady`/`tsDone` imply no waiter; a single owner per
  SPSC endpoint; queue count equals `tail - head`; block/wake cannot both lose
  a wake and leave zero runnable tasks (except deliberate no-ready failure);
  guard depth and saved flags are restored exactly across switches.
- Add a compile-time or test-only deterministic preemption hook at named
  scheduler/queue operations (before publish, after check before block, during
  wake scan) and run the same scenarios at each injection point.
- Keep the model-to-code correspondence reviewable: small functions, explicit
  state enum, and tests that fail with the exact transition sequence.

**Reading.**

- **CONVEROS: Practical Model Checking for Verifying Rust OS Kernel
  Concurrency** — ATC 2025,
  [USENIX](https://www.usenix.org/conference/atc25/presentation/tang). Applies
  model checking to synchronization primitives and wait queues in Asterinas,
  finding bugs such as waiters on stale/outdated wait queues.
- **Automated Verification of Real-World Concurrent Rust (RustMC)** —
  [arXiv:2502.06293](https://arxiv.org/abs/2502.06293) — 2025. Tool paper on
  making concurrent Rust verification practical; context for model extraction
  and annotating concurrency primitives.
- **Extending concurrent separation logic to the hardware level to verify the
  xv6 OS kernel on RISC-V with AI agents (MachCSL)** —
  [arXiv:2609.04043](https://arxiv.org/abs/2609.04043) — 2026. Models
  `push_off`/`pop_off`, spinlocks, context switching, and hardware-level
  reasoning in a real teaching kernel; good source for the exact invariants
  Katana should state even without a full proof.
- **Concurrency Testing in the Linux Kernel via eBPF (SECT)** — USENIX Security
  2026, [arXiv:2504.21394](https://arxiv.org/abs/2504.21394) — 2025/2026.
  Embeds scheduling policies and preemption-safe instrumentation points into
  the kernel dispatch path; borrow the "control the interleaving" idea in a
  tiny compile-time form.
- **Efficient Concurrency Fuzzing for Linux Kernel Data Race Detection** —
  [arXiv:2610.30813](https://arxiv.org/abs/2610.30813) — 2026. Decouples
  concurrent input generation from interleaving exploration; context for later
  fuzzing once the model-test harness exists.

**Gate to promote.** Promote now as a small model/self-test exercise; do not
turn it into a general verification framework or eBPF-style instrumentation
project until the state machine and wait-queue API have stabilized for at least
one milestone. Full proof work (MachCSL/Converos-style) is a later semantic
layer over this seam.

### 3. Per-queue wait lists, FIFO wake-one, MPMC fairness and endpoint ownership

**Idea.** Replace the global-scan `taskWakeAll` and single-producer/single-
consumer-only queue with explicit waiter objects per queue, wake-one/FIFO wake
policy, closed/revoked endpoint states, and an ownership boundary for queue
endpoints. Keep the bounded SPSC ring as the lock-free hot path; add MPMC or
request/reply semantics behind an explicit protocol (atomic slot claim or a
short guarded critical section), and make fairness/backpressure observable. For
the long term, represent endpoints as capability-like tokens owned by a task or
component rather than raw pointers.

**Why Katana.** The current `taskWakeAll` scans every task and wakes all waiters
on the same pointer; that is simple and safe for one producer/consumer, but it
does not give deterministic wake order, per-queue isolation, or backpressure
fairness. The multi-queue/multi-server future needs a waiter protocol with
liveness/fairness properties. Recent work provides both a formal specification
pattern (CSP/FDR for a spin-free FIFO-fair claim/release protocol for
cooperatively scheduled runtimes) and verification techniques for message-
passing programs; safeL4/LionsOS-style systems show why endpoint ownership and
zero-copy ownership transfer should be tied to capability rights rather than
assuming every task may touch every queue.

**Concrete probes.**

- Add a fixed-capacity `WaitList` per queue (intrusive task links or bounded
  array of task IDs) with `wait(queue, deadline?)` inserting at tail,
  `wakeOne()` returning the oldest waiter, and `wakeAll()` only for broadcast
  semantics. Keep the IRQ guard protocol and test lost-wakeup interleavings
  from target 2.
- Define explicit queue states: `open`, `closing`/`closed`, `invalid`; make
  `mqSendBlocking`/`mqRecvBlocking` return a closed status and wake all waiters
  on close. Test double close, send-after-close, recv-after-close, waiter
  removal on timeout/cancel.
- Add fairness telemetry: per-queue wake count, contention blocks, max waiter
  depth, and measured wake-to-run latency; compare wake-one vs wake-all.
- Keep SPSC lock-free; prototype an MPMC ring with capacity-bounded atomic
  slot acquisition (or guarded fallback) and test ABA/overflow/wrap cases under
  the model harness. Do not silently weaken SPSC invariants.
- Define an `Endpoint`/`QueueCap` ownership token shape now (who may send,
  receive, close, or revoke); full capability enforcement waits for domains,
  but negative tests can reject obvious misuse (closing another owner's
  endpoint, revoking twice, using a stale endpoint slot).

**Reading.**

- **Fair Kernel-Lock-Free Claim/Release Protocol for Shared Object Access in
  Cooperatively Scheduled Runtimes** —
  [arXiv:2510.10818](https://arxiv.org/abs/2510.10818) — 2025. Spin-free,
  kernel-lock-free mutex using a lock-free wait queue; formally shown FIFO-fair
  and linearizable in CSP/FDR, with the fairness oracle reusable for coroutine
  runtimes.
- **Prophecy-Based Automated Verification of Message-Passing Programs** —
  [arXiv:2606.28066](https://arxiv.org/abs/2606.28066) — 2026. Encodes future
  channel contents and causal timestamps into CHCs, sound and complete for
  assertion-failure freedom in Rust-like message-passing programs; a model for
  reasoning about channel ordering/causality.
- **Verifying Correctness of Shared Channels in a Cooperatively Scheduled
  Process-Oriented Language** —
  [arXiv:2510.11751](https://arxiv.org/abs/2510.11751) — 2025. Models shared
  channel implementations in ProcessJ with FDR and finds that channel
  correctness depends on runtime scheduling/resources, not just the channel
  code — directly relevant to blocking send/receive liveness.
- **safeL4: Rethinking Safe-Language-Based Single Address Space Microkernels**
  — ASPLOS 2027, [arXiv:2610.35999](https://arxiv.org/abs/2610.35999) — 2026.
  Object-capability system for fine-grained resource access and a message-
  passing mechanism based on zero-copy ownership transfer; reports primitives
  averaging 1.9x faster than seL4.
**Gate to promote.** Implement per-queue wait lists and closed states now as a
scheduler/queue cleanup milestone; add MPMC/fairness only with the model-test
harness and a real multi-producer workload. Endpoint capability enforcement is
gated on a capability/domain design and should not claim security before then.

### 4. Deferred-work queue and wake-to-run latency contract

**Idea.** Define the split between hardirq/ISR work and task-context work now
that tasks exist: a bounded, allocation-free deferred queue (or small set of
queues) that an ISR can enqueue into, a drain point or dedicated task context,
explicit EOI-vs-enqueue ordering, queue-full/backpressure behavior, and direct
wakeup of the target task. Measure the full chain: interrupt entry → EOI →
deferred enqueue/drain → task becomes runnable → first task instruction.

**Why Katana.** Timer callbacks currently run inside `timerIrq` before EOI and
are required to be short and interrupt-disabled; future VirtIO completions and
longer wakeup work cannot live there. The existing interrupt research logged
this as a pre-scheduler target; now that tasks exist, the missing piece is the
parent task-context drain path and wakeup-latency contract. Recent Linux I/O
measurement work decomposes wait times across completion, interrupt, wakeup,
and scheduling; it is a reminder that "short ISR" alone does not bound what an
application observes. Direct wake from ISR (PREEMPT_RT-style flattening) and
deferred drain are different latency/throughput trade-offs and should be
selectable/measurable rather than assumed.

**Concrete probes.**

- Add a fixed-capacity `DeferredQueue` of work items (callback+ctx or task
  wake token) with IRQ-safe enqueue, explicit full/drop/overflow counters, and
  no dynamic allocation; drain it from task context at a documented point (a
  kernel worker task or scheduler idle/hook).
- Move one existing bounded timer callback case to deferred execution and
  compare TSC-measured latency from IRQ entry to callback completion against
  the current in-ISR path.
- Assert ordering: EOI is sent before returning to interrupted task; deferred
  item is visible before `sti; hlt` can sleep; a wake enqueued while the
  target is running does not lose the request; a second interrupt cannot
  corrupt the queue.
- Add wake-to-run observability: timestamp task state transitions at
  ISR/wake and at first instruction after switch; expose wake-to-run, preempted
  off-CPU time, and deferred queue depth in test output.
- Document policy: what may run in ISR vs deferred task, whether direct wake is
  allowed for latency-critical events, and how starvation/queue-full is
  handled.

**Reading.**

- **Behind a Simple Read: Understanding Work and Waiting in the Linux I/O
  Stack** — [arXiv:2610.10137](https://arxiv.org/abs/2610.10137) — 2026.
  Decomposes buffered-read work, completion-interrupt wakeup chains, waiting
  policies, and cross-layer prediction error; useful framing for measuring
  completion→wakeup→schedule latency instead of only handler time.
- **Scheduling Analysis of UAV Flight Control Workloads using Raspberry Pi 5
  Using PREEMPT_RT Linux** —
  [arXiv:2604.19275](https://arxiv.org/abs/2604.19275) — 2026. Compares
  deferred SoftIRQ paths with PREEMPT_RT direct activation; reported 88%
  worst-case latency reduction from flattening activation (from the interrupt
  research log; workload-specific but the path difference is the point).
- **The NIC should be part of the OS** —
  [arXiv:2501.10138](https://arxiv.org/abs/2501.10138) — 2025. Far-horizon
  context for device notification/co-design; keep device-specific notification
  policy behind the deferred/wake seam rather than in the scheduler core.

**Gate to promote.** Promote when the first consumer needs work beyond a short
ISR callback (timer callback migration, VirtIO completion, or task wakeup from
a device interrupt). Until then, keep timer callbacks bounded and document the
current in-ISR contract.

### 5. Task context and stack hardening

**Idea.** Make context ownership and stack safety explicit before the task
model expands. Every stack gets an ownership record and an overflow/underflow
trap (guard page or canary + bounds check on switch/exit); the saved-context
ABI (GPRs, flags, IF, IRQ guard depth, eventual FP/SIMD area) gets a direct
test that would catch any field ordering or restore mistake; decide the
FP/SIMD policy in code/documentation before ring 3 or any code path that can
emit FP/SIMD instructions. Stack reclamation and task-slot reuse become
observable and testable lifecycle transitions.

**Why Katana.** The current static BSS stacks are adjacent in memory with no
guard page, so an overflowing task silently corrupts a neighbor; `iretq` frame
construction already needed a subtle extra RSP/SS tail that caused a real
double fault during development; and `-mgeneral-regs-only` is a policy, not yet
a context-save mechanism. ASTERINAS/OSTD shows how a small framework manages
frame ownership and injects policy safely; Converos/MachCSL show the value of
explicit state/ownership invariants around context and locks. These are cheap
hardening steps now, while XSAVE/user stacks are a future gate.

**Concrete probes.**

- Reserve an unmapped guard page on each side (or at least the low end) of
  task stacks via the existing paging API/HHDM layout, or add a canary word at
  the stack boundary and check it in `scheduleFromTrap`/`taskExit`; instrument
  overflow/underflow counters and fail closed in tests.
- Add a dedicated context-save test that loads distinct values into all
  callee/caller-saved GPRs across a yield and preemption, verifies RFLAGS/IF
  and per-task IRQ depth restoration, and checks the synthetic initial frame
  tail (`RSP`/`SS`) explicitly so the ABI is tested rather than only implied.
- Define a `TaskContext` layout with an explicit reserved area for future
  `XSAVE`/`FXSAVE` state and flags; keep it zero/unused until ring 3, and add a
  check that kernel tasks never use FP/SIMD (`check-elf` already scans
  disassembly).
- Add lifecycle tests: spawn→run→block→wake→exit→reuse across all slots,
  corrupted canary detection, double exit rejection, and stack-address
  disjointness; log slot generation IDs so stale task IDs cannot alias a
  reused slot.

**Reading.**

- **Asterinas: A Linux ABI-Compatible, Rust-Based Framekernel OS with a Small
  and Sound TCB** — ATC 2025,
  [arXiv:2506.03876](https://arxiv.org/abs/2506.03876). Frame and task lifetime
  management behind safe APIs with a small privileged TCB; useful ownership
  discipline for stacks/contexts even outside Rust.
- **CONVEROS: Practical Model Checking for Verifying Rust OS Kernel
  Concurrency** — ATC 2025,
  [USENIX](https://www.usenix.org/conference/atc25/presentation/tang). Explicit
  state/ownership models of task and lock primitives; supports adding
  generation tags and invariants before relying on them.
- **Extending concurrent separation logic to the hardware level ... (MachCSL)**
  — [arXiv:2609.04043](https://arxiv.org/abs/2609.04043) — 2026. Lock and CPU
  state ownership across context switches; reinforces testing guard depth and
  IF restoration explicitly.
- **CapBuddy: Efficient Physical Memory Management for Microkernels** —
  [arXiv:2611.13036](https://arxiv.org/abs/2611.13036) — 2026. Capability-
  guarded physical-memory management; future reference if stacks become
  capability-owned or dynamically allocated.

**Gate to promote.** Promote stack guard/canary and context ABI tests now. Defer
XSAVE/FP save-restore implementation and user/kernel stack separation until the
first ring-3 task or address-space switch; keep the reserved layout/policy note
as a gate condition.

### 6. Per-task scheduling and wait observability

**Idea.** Give each task a tiny bounded trace of state transitions and counters:
last/aggregate times spent runnable-waiting-to-run, running, blocked/off-CPU,
voluntary yield, preempted, wake source, and context-switch duration. Make the
record allocation-free and switch-safe (no printing or formatting in the switch
path); expose snapshots in the self-test/tutorial. This is the measurement
substrate for every scheduler/wakeup policy claim above.

**Why Katana.** We currently have global switch/block/preempt counters and
ISR-level telemetry, but no way to tell whether a policy improves wake-to-run
latency, causes long off-CPU gaps, or wakes the wrong task. VarMRI shows tail
latency is often about burstiness/attribution, and the I/O wait-chain work shows
the same for completion→wakeup→scheduling. Shared-ring observability work
(uringscope) also reminds us that fast shared-memory protocols become invisible
unless event reconstruction is designed in from the start.

**Concrete probes.**

- Add a fixed ring of `TaskTraceSample` (task ID, from-state, to-state, TSC,
  reason/waiter ID) per task or globally with compile-selected test config;
  record only scalar stores/fences in the switch/wake path.
- Derive counters: wake-to-run latency (wake timestamp → first runnable task
  instruction), run slice length, voluntary vs preempted switch count,
  block count/time, nested guard depth at block, and timer re-arm count.
- Add deterministic assertions in self-tests: no negative time deltas, trace
  pointer/sequence monotonic, run slice length within quantum tolerance when
  preemption enabled, blocked time not counted as running.
- Keep trace reads through a snapshot under an IRQ guard; never format from ISR
  context and never let a full ring block or allocate.
- Use the same trace to verify the same-task-repick timer re-arm case from
  target 1 and the deferred wake path from target 4.

**Reading.**

- **Long-term Monitoring of Kernel and Hardware Events to Understand Latency
  Variance (VarMRI)** — [arXiv:2601.10572](https://arxiv.org/abs/2601.10572) —
  2026. Attributes tail-latency variance to interrupt preemption and burstiness;
  reinforces recording state-transition timelines rather than only averages.
- **Behind a Simple Read: Understanding Work and Waiting in the Linux I/O
  Stack** — [arXiv:2610.10137](https://arxiv.org/abs/2610.10137) — 2026. Shows
  why completion/wakeup/scheduling wait chains need explicit decomposition to
  explain latency.
- **uringscope: Portable, Low-Overhead Observability for io_uring** —
  [arXiv:2606.15137](https://arxiv.org/abs/2606.15137) — 2026. Reconstructs
  request lifecycles across shared-memory rings and detects submission-boundary
  hazards; a lightweight model for making ring/queue state transitions
  reconstructible.

**Gate to promote.** Promote immediately; it is low-cost and directly improves
verification of targets 1–4. Do not turn it into a general tracing subsystem
with formatting, file output, or dynamic buffers yet.

## Far-horizon targets and watch list

| Direction | Representative recent work | Suitability now | Gate before revisiting |
| :--- | :--- | :--- | :--- |
| **User-mode tasks, address spaces, and FP/SIMD context save** | Asterinas/OSTD [arXiv:2506.03876](https://arxiv.org/abs/2506.03876); safeL4 [arXiv:2610.35999](https://arxiv.org/abs/2610.35999); `XSAVE`/user-stack policy is a prerequisite for ring 3 | Low now; High as first ring-3 milestone | User/kernel stack split, address-space switch (`CR3`/PCID decision), syscall entry/exit path, and `XSAVE`/`XRSTOR` plus `CR0.TS` policy. Keep task context layout reserved now. |
| **User-space scheduling delegation, M:N threads, threadlets** | USF/SCHED_COOP [arXiv:2601.20435](https://arxiv.org/abs/2601.20435); Computation Is Fast, Use Threadlet! SOSP 2026 [accepted list](https://sigops.org/s/conferences/sosp/2026/accepted.html); Grouper [arXiv:2609.14123](https://arxiv.org/abs/2609.14123); AKTS [arXiv:2609.12276](https://arxiv.org/abs/2609.12276) | Low now; Medium after ring 3/processes | Processes with user threads and a syscall ABI; decision on kernel preemption vs cooperative user scheduling hints. USF's lock-holder/lock-waiter preemption and scalability-collapse analysis is a strong input to that policy. Keep scheduler policy seam (target 1) and per-task observability (target 6) ready. |
| **SMP, per-CPU run queues, cross-core wakeups and multikernel IPC** | Nanvix multikernel [arXiv:2604.11669](https://arxiv.org/abs/2604.11669); Akira agile specialization [arXiv:2611.08511](https://arxiv.org/abs/2611.08511); Grouper group core handoff [arXiv:2609.14123](https://arxiv.org/abs/2609.14123); fair claim/release protocol [arXiv:2510.10818](https://arxiv.org/abs/2510.10818) | Low now | AP bring-up, per-CPU task/runqueue state, IPI and TLB shootdown design, and a decision on global lock vs message passing. Avoid global `wakeAll` scan shape as the permanent API; keep task/queue ownership records per-CPU-ready. |
| **Microkernel IPC architecture, zero-copy ownership transfer, capability mediation** | safeL4 [arXiv:2610.35999](https://arxiv.org/abs/2610.35999); Asterinas/OSTD [arXiv:2506.03876](https://arxiv.org/abs/2506.03876); Akira AEU/CLU/BIU [arXiv:2611.08511](https://arxiv.org/abs/2611.08511); LionsOS [arXiv:2501.06234](https://arxiv.org/abs/2501.06234); CapBuddy [arXiv:2611.13036](https://arxiv.org/abs/2611.13036) | Low–Medium (design now) | Domains/protection boundaries or drivers outside the kernel, a capability model with revocation semantics, and shared-memory ownership rules. ASTERINAS/safeL4/Akira are architecture inspirations; do not turn Katana into a full microkernel before there are domains to isolate. |
| **Async I/O shared rings (io_uring-style SQ/CQ) and kernel/user queues** | `High-Performance DBMSs with io_uring` [arXiv:2512.04859](https://arxiv.org/abs/2512.04859); uringscope [arXiv:2606.15137](https://arxiv.org/abs/2606.15137); Harvest Season for SLUB io_uring vulnerabilities [arXiv:2609.37608](https://arxiv.org/abs/2609.37608) | Low now | User/kernel shared memory, syscall ABI, DMA/device ownership, and a threat model for ring resize/flush/deferred work. Borrow SQ/CQ publication and observability ideas, not the Linux implementation surface; our SPSC ring is the small precursor. |
| **Priority/weighted real-time scheduling, priority inheritance, mixed-criticality** | Fair Kernel-Lock-Free Claim/Release [arXiv:2510.10818](https://arxiv.org/abs/2510.10818); USF/SCHED_COOP [arXiv:2601.20435](https://arxiv.org/abs/2601.20435); Grouper [arXiv:2609.14123](https://arxiv.org/abs/2609.14123); Linux EEVDF hrtick bug [arXiv:2611.19893](https://arxiv.org/abs/2611.19893) | Low–Medium after priorities | Real-time/priority classes, blocking mutexes, and a workload with deadlines; implement priority inheritance only after the wait-queue/fairness protocol (target 3) exists and can be modeled. Watch lock-holder/wait-waiter preemption effects. |
| **Full formal verification of scheduler/IPC concurrency** | MachCSL xv6 [arXiv:2609.04043](https://arxiv.org/abs/2609.04043); Converos ATC 2025 [USENIX](https://www.usenix.org/conference/atc25/presentation/tang); RustMC [arXiv:2502.06293](https://arxiv.org/abs/2502.06293); Rocq scheduler framework [arXiv:2611.37651](https://arxiv.org/abs/2611.37651); Prophecy message passing [arXiv:2606.28066](https://arxiv.org/abs/2606.28066); modular Rust async responsiveness [arXiv:2610.09198](https://arxiv.org/abs/2610.09198) | Medium long-term | A small stable task/queue API with explicit invariants and model harness (target 2), plus a chosen proof target. Start with executable state-model invariants; prove one primitive before claiming scheduler verification. |
| **Kernel concurrency fuzzing / race and liveness detection** | SECT [arXiv:2504.21394](https://arxiv.org/abs/2504.21394); efficient concurrency fuzzing [arXiv:2610.30813](https://arxiv.org/abs/2610.30813); XRust logical races in Rust drivers [arXiv:2610.27325](https://arxiv.org/abs/2610.27325); Lion/modular async liveness [arXiv:2610.09198](https://arxiv.org/abs/2610.09198) | Medium | QEMU test harness with controllable preemption/syscall interleavings and a stable self-test variant ABI; start with deterministic injection points in target 2, then consider fuzzing as a separate tooling milestone. |
| **Thread lifecycle microarchitecture / OS-hardware co-design** | Computation Is Fast, Use Threadlet! SOSP 2026 (accepted list above); Hyperflux cross-VM core elasticity [arXiv:2608.12633](https://arxiv.org/abs/2608.12633) | Low (hardware/VM context) | Need to see whether ordinary kernel task creation/reuse is actually a bottleneck in Katana workloads; do not co-design hardware before measuring software stack/task switch cost. |

## Other relevant papers surveyed (context)

- **Akira: Towards Operating System Architecture for Agile Specialization** —
  [arXiv:2611.08511](https://arxiv.org/abs/2611.08511) — 2026. Separates
  component interfaces/isolation requirements (AEU), communication control
  (CLU), and isolation bridges (BIU); source of the contract-isolation and
  cross-boundary IPC design question, not a near-term kernel framework.
- **Nanvix: A Multikernel OS Design for High-Density Serverless Deployments** —
  [arXiv:2604.11669](https://arxiv.org/abs/2604.11669) — 2026. Splits
  ephemeral per-application execution state from tenant-shared I/O services;
  useful eventual model for per-core/micro-VM isolation and forwarding IPC.
- **AgentsOS: A Bare-Metal Rust OS Kernel for Multi-Agent Systems** —
  [arXiv:2612.15688](https://arxiv.org/abs/2612.15688) — 2026. Watches
  scheduling/process startup costs at high task concurrency; context only, not
  a design target for Katana's single-CPU kernel yet.
- **RSInfer: microkernel-based unit isolation with reload-surviving zero-copy
  shared-memory IPC** — [arXiv:2612.05815](https://arxiv.org/abs/2612.05815) —
  2026. Application-specific isolation/channel design; context for future
  component isolation and shared-memory ownership.
- **Locked In, Leaked Out: Measuring Isolation via Kernel Locks** —
  [arXiv:2507.21248](https://arxiv.org/abs/2507.21248) — 2025. Kernel locks as
  an isolation/attack-surface measurement lens; motivates keeping ownership and
  lock scope explicit as tasks/queues grow.
- **Efficient Spinlocks for Confidential Virtual Machines** —
  [arXiv:2612.14544](https://arxiv.org/abs/2612.14544) — 2026. Context for
  lock design under confidential-computing overheads; not relevant until SMP +
  CVM targets exist.
- **Efficient Concurrency Fuzzing for Linux Kernel Data Race Detection** —
  [arXiv:2610.30813](https://arxiv.org/abs/2610.30813) — 2026; **XRust:
  Detecting Logical Races in Rust Linux Drivers** —
  [arXiv:2610.27325](https://arxiv.org/abs/2610.27325) — 2026. Later tooling
  inspiration for driver/queue race detection.
- **Modular Responsiveness Verification of Rust Async Runtimes** —
  [arXiv:2610.09198](https://arxiv.org/abs/2610.09198) — ESOP 2027 preprint.
  Eventual-progression proof technique for async runtimes; relevant if Katana
  later grows an async executor/task runtime with wait queues and fairness.
- **Computation Is Fast, Use Threadlet!: Efficient Threading for μs-Scale
  Computing via OS/Hardware Co-Design** — SOSP 2026 accepted; see
  [SOSP 2026 accepted papers](https://sigops.org/s/conferences/sosp/2026/accepted.html).
  Context for decoupling blocking concurrency control from heavyweight thread
  creation; revisit after user-mode thread costs are measured.

## Open tensions to watch

- **Round-robin fairness vs weighted/EEVDF policy.** Round-robin is simple and
  verifiable, but ignores weights, sleeping time, and wakeup urgency; EEVDF/
  virtual-runtime fairness adds eligibility/lag and one-shot re-arm edge cases
  (the Linux hrtick fix is a concrete bug). Keep a reference policy and model
  tests, and measure the policy decision cost before adding more classes.
- **Cooperative vs timer preemption.** Cooperative scheduling makes shared-state
  reasoning easier and recent user-space work (SCHED_COOP) shows reductions in
  lock-holder/lock-waiter preemption interference, but CPU-bound tasks and
  isolation still need timer preemption. Katana should keep the kernel timer
  preemption guarantee and treat cooperative hints/delegation as policy, not a
  replacement.
- **Wake-all vs wake-one/FIFO.** Global wake-all scan is simple and avoids
  missed wakeups with one waiter, but thundering-herd and unfair ordering hurt
  as queues multiply. Per-queue waiter lists and FIFO fairness need careful
  lost-wakeup/stale-waiter modeling; the CSP/FDR claim/release protocol is a
  reference, not a reason to skip the model harness.
- **Lock-free SPSC vs MPMC complexity.** SPSC rings with release/acquire are
  small enough to reason about; MPMC adds slot-claim races, ABA/wrap, and
  memory-order proof burden. Keep SPSC as the hot path and gate MPMC on a
  concrete multi-producer consumer workload and model tests.
- **Shared rings are fast but invisible and security-sensitive.** io_uring-style
  rings reduce copies and syscalls, but resize/flush/deferred-work races and
  shared-memory ownership create bugs; observability has to be designed with
  the ring. Katana's release/acquire ring and dedicated test script are a good
  base, but capability-style ownership and trace visibility must arrive before
  exposing queues to user mode.
- **Deferred work is a latency/throughput trade.** Pushing work out of ISR
  boundaries keeps latency bounded; intermediate queues/threads add variable
  wake latency, while direct wake can cut tail latency at the cost of more ISR
  work. Decide and measure the policy at the wake seam before device drivers
  encode it.
- **Static stacks are simple but fragile.** Fixed BSS stacks avoid allocator
  complexity but need guard pages/canaries and clear reclamation rules; dynamic
  or capability-owned stacks are a future gate behind user mode/many-task
  workloads.
- **Verification investment should follow mechanism stability.** Converos/
  MachCSL/Rocq/Prophecy show what full verification can catch, but a large proof
  before the scheduler/queue API stabilizes will be stale. Use the small state
  model and explicit invariants now; promote a proof target only after one
  policy and wait-list protocol survive a milestone.
- **Policy extensibility vs kernel TCB.** ASTERINAS's trait injection, sched_ext,
  and AKTS policy switching point toward programmable scheduling, but each adds
  policy API/verifier surface. Katana should first add one narrow in-kernel
  policy seam and keep policy code untrusted-free until there is a measured need
  for runtime switching.
