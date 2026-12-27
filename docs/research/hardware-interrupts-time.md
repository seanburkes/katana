# Hardware Interrupts & Time Research Notes

Working research log for hardware interrupt delivery, timer/timekeeping, and
related isolation/verification work. This is not a roadmap commitment: the
near-term candidates below are the shortlist most relevant to Katana now,
while the far-future table records directions that need a concrete
prerequisite.

Last prioritized: 2026-12-26.

## Current Katana baseline

`docs/tutorial/04-hardware-interrupts-and-time.md` leaves us with a deliberately
small single-CPU foundation:

- ACPI RSDP/XSDT/MADT validation and one enabled xAPIC BSP.
- Legacy 8259 PICs masked; Local APIC mapped as uncacheable MMIO, software-
  enabled via SVR, with EOI and self-IPI helpers.
- IDT external gates for vectors 32–255, a handler registry, a fail-closed
  unhandled-vector path, and a register-preserving assembly frame.
- Local APIC timer calibrated against polled PIT channel 2, programmed as a
  periodic 100 Hz tick, with interrupt-safe monotonic tick/nanosecond reads.
- Normal boot enters a silent `sti; hlt` idle loop.

Not present yet: SMP/APs, I/O APIC, MSI/MSI-X, PCIe/VirtIO devices, locks or
threads, deferred work, user mode, preemption, TSC/HPET/RTC clock sources, and
any notion of timer deadlines beyond the periodic tick. Good near-term targets
must therefore be testable under QEMU from freestanding Nim, fit the current
single-CPU state, and avoid inventing a general capability/scheduler/VM
framework prematurely.

## Prioritization lens

Rank research against these primary goals first:

1. **Simplicity & verifiability** — bound ISR work, make interrupt state
   explicit, keep invariants testable, and make missed ticks/races observable.
2. **Isolation & security** — interrupt authenticity, explicit IRQ ownership
   and delegation, no raw unmediated vector/MMIO access, and time integrity.
3. **Determinism & tail latency** — bound hardirq latency, separate top halves
   from deferred work, control timer interference, and defend against storms.
4. **Performance & scalability** — coalescing, adaptive polling, IPI
   suppression, and userspace interrupt delivery.

Secondary lenses kept for later: energy/DVFS trade-offs, mixed-criticality
partitioning, and hardware/software co-design. Hardware-only proposals are
watch-list context unless Katana targets that hardware or can model the
mechanism in QEMU.

Suitability legend:

- **High** — directly useful in the current single-CPU kernel; small testable
  seam now.
- **Medium** — needs one adjacent feature (for example VirtIO/DMA, scheduling,
  or a timer queue) before it becomes concrete.
- **Low** — needs a missing architectural pillar (SMP, user mode, VMs,
  compartments) or new hardware; keep as a design constraint, not a task.

## Near-term targets (ranked)

| Rank | Target | Horizon | Suitability now | First seam in Katana |
| ---: | :--- | :--- | :--- | :--- |
| 1 | Interrupt-safety contract + interrupt-aware verification | Next 1–2 milestones | High | Turn raw `irqSave`/`irqRestore` into nesting-aware guards; define what ISR-reachable code may do; add race/deadlock checks to self-tests |
| 2 | One-shot timer queue, tickless idle, missed-tick accounting | Next 1–2 milestones | High | Replace the fixed 100 Hz tick with a software deadline queue driving the APIC one-shot timer and idle wakeups |
| 3 | Interrupt ownership/delegation seam (capability-inspired IRQ objects) | Next 2–3 milestones | High (design), low cost | Replace bare `registerIrqHandler(vector)` with explicit IRQ descriptors: owner, claim, mask/unmask authority, ack/EOI, lifetime |
| 4 | Interrupt telemetry, latency budgets, and storm defense | With device IRQs | High/Medium | Timestamp ISR entry/exit and count per-vector rates; add bounded storm accounting and synthetic overload tests |
| 5 | Deferred-work model: bottom halves vs threaded handlers/direct wake | Before scheduler/preemption | Medium–High | Split a minimal top half from a deferred queue; define wakeup/latency semantics without hidden allocation in IRQ context |
| 6 | Device interrupt delivery + notification policy (I/O APIC, MSI/MSI-X, coalescing, hybrid polling) | With VirtIO milestone | Medium–High | Poll-first VirtIO, then one device IRQ top half; add calibrated coalescing and per-device interrupt/poll mode |
| 7 | Clock-source abstraction and monotonic-time integrity | With scheduler/time work | Medium–High | Keep monotonic time read-only, support multiple clock sources, and account for missed ticks/large gaps instead of silently incrementing |

### 1. Interrupt-safety contract and interrupt-aware verification

**Idea.** As Katana grows past a silent timer tick, every handler, critical
section, and lock needs an explicit contract: which interrupts are masked,
which locks may be held when an ISR can run, which operations are forbidden in
IRQ context, and how a thread flags/restores IF state. Interrupt handlers
create same-CPU concurrency that is invisible in the normal call graph: an ISR
can preempt a lock holder and try to take the same lock, deadlocking even with
no lock-order inversion between threads. Recent work recovers lock-and-IRQ
dependencies from Rust guard lifetimes and kernel code; the verification
community now models interrupts as first-class resources alongside MMIO/DMA.

**Why Katana.** Our new assembly helpers already expose `irqSave`/`irqRestore`,
but there is no nesting-safe guard type, no documented lock+IRQ rule, and no
test that catches an ISR taking a lock held by preempted code. Nim's lack of
Rust-style MIR tooling makes a small annotation/guard discipline more valuable
early than a heavyweight analyzer later. This is also the cheapest target: it
mostly changes APIs and tests, not hardware.

**Concrete probes.**

- Replace raw save/restore pairs in `src/exceptions.nim` with a nesting-aware
  `IrqGuard`/`irqLock` (`push_off`/`pop_off` style) that restores the previous
  IF state instead of assuming interrupts should be enabled.
- Write down the ISR contract in code/docs: no serial output, no frame
  allocation, no unbounded loops, no lock acquisition unless the lock disables
  interrupts or is explicitly IRQ-safe.
- Add a debug/self-test mode that records per-CPU interrupt-disable depth and
  checks for unbalanced restore, EOI without entry, handler registration on an
  exception vector, and wakeups while masked.
- Define an annotation/metadata shape for "may run in IRQ context" and
  "preempts interrupts off"; use it to drive a small source-level audit/test
  before ever running a full static analyzer.
- Keep exception-vector and external-vector paths sharing one frame contract;
  test nested/hardirq preemption once a preemptible kernel loop exists.

**Reading.**

- **Interrupt-Aware Static Detection of Deadlocks in Rust Operating Systems**
  — [arXiv:2611.30713](https://arxiv.org/abs/2611.30713) — 2026. Recovers
  interrupt-sensitive lock dependencies and IRQ-state changes from guard-based
  synchronization across call boundaries.
- **Extending concurrent separation logic to the hardware level to verify the
  xv6 OS kernel on RISC-V with AI agents** — [arXiv:2609.04043](https://arxiv.org/abs/2609.04043)
  — 2026. Models page tables, traps/interrupts, DMA, and `push_off`/`pop_off`
  interrupt-disable ownership in an OS proof.
- **NIChecker: Bounded Verification of Atomicity Violations for
  Interrupt-Driven Programs via Lazy Sequentialization** — ACM TOSEM 2025,
  [DOI:10.1145/3705311](https://doi.org/10.1145/3705311) — models nested
  interrupt masking and bounded atomicity violations.
- **DIDP** — formal verification of preemptive interrupt-driven programs via
  partial-order/SMT modeling, QRS 2025,
  [IEEE 11173463](https://ieeexplore.ieee.org/document/11173463).
- **Clover: Automated detection of atomicity violations in large-scale
  systems** — [arXiv:2504.00521](https://arxiv.org/abs/2504.00521) — 2025,
  multi-agent static analysis for interrupt-driven programs.
- **Concurrency Testing in the Linux Kernel via eBPF (SECT)** —
  [arXiv:2504.21394](https://arxiv.org/abs/2504.21394) — 2025. Runtime
  preemption-admissibility checks and controlled scheduling points in kernel
  contexts.
- **Automatic Detection, Validation and Repair of Race Conditions in
  Interrupt-Driven Embedded Software** — [arXiv:2305.17869](https://arxiv.org/abs/2305.17869)
  — older baseline, useful as a minimal race/repair model.

**Gate to promote.** Promote immediately before adding any spinlock,
deferred-work queue, or preemptible kernel loop; do not turn it into a general
formal-verification project until the IRQ API has used these guards for at
least one milestone.

### 2. One-shot timer queue, tickless idle, and missed-tick accounting

**Idea.** A fixed periodic tick is simple but wakes the CPU forever and ties
time to a 10 ms granularity. The next step is a software timer/deadline queue
(sorted deadlines, insert/cancel/update, overflow-safe) programmed into the
Local APIC timer in one-shot mode. Idle code programs the next deadline and
`sti; hlt`s until it or an external interrupt arrives; time is derived from a
hardware counter and overruns/missed ticks are explicit events rather than
silent counter increments.

**Why Katana.** Our `timer.nim` already has the calibration and minimal tick
handler; the one-shot LVT mode and initial-count register are already exposed.
This is the natural bridge to sleep/wakeup and scheduling, and it directly
addresses the periodic-tick overhead and deferral problems documented by recent
RTOS/Linux tick work. It also gives us a place to test the subtle
re-arm/race cases (a deadline already expired before `sti; hlt`, a timer
interrupt arriving while reprogramming, and a spurious wakeup).

**Concrete probes.**

- Add `TimerQueue` operations with deterministic tests: insert, cancel, update,
  same-deadline ties, wraparound/near-overflow, and "deadline in the past".
- Program APIC timer one-shot mode; on every wakeup or queue change, compute
  the next deadline and reprogram. Compare periodic tick vs tickless idle
  energy/wake counts under QEMU and a counter comparison against PIT/TSC.
- Preserve monotonicity when a tick is late: read the APIC current count (or a
  second reference) to account for elapsed time rather than incrementing by
  exactly one period.
- Test the `sti; hlt` window: schedule a deadline that is already due, then
  enter idle; it must wake immediately, not sleep until the next interrupt.
- Model missed-tick/overrun counters and reason about 64-bit conversion at
  high rates.

**Reading.**

- **CHRONOS: Compensating Hardware Related Overheads with Native Multi Timer
  Support for Real-Time Operating Systems** —
  [arXiv:2503.01444](https://arxiv.org/abs/2503.01444) — 2025. Shows why periodic
  ticks dominate small RTOS overhead and uses multiple timers/GCD task mapping
  to reduce interrupt count (embedded context, but useful framing).
- **LazyTick: Lazy and Efficient Management of Job Release in Real-Time
  Operating Systems** — ACM TECS 2025,
  [DOI:10.1145/3762651](https://dl.acm.org/doi/10.1145/3762651) — partitions
  jobs across timers to reduce reconfiguration/interrupt overhead.
- **TenonOS: A Self-Generating LibOS-on-LibOS Framework for Time-Critical
  Embedded Operating Systems** — [arXiv:2512.00400](https://arxiv.org/abs/2512.00400)
  — 2025. Compares fixed-tick vs tickless timer cost/scalability.
- **Restoring Fair Hrtick Re-arming After Same-Task Repicks in the Linux
  EEVDF Scheduler** — [arXiv:2611.19893](https://arxiv.org/abs/2611.19893) —
  2026. A real one-shot timer re-arming bug; good checklist for same-task fast
  paths and missed reprogramming.
- **SPR: Shielded Processor Reservations with Bounded Management Overhead** —
  RTAS 2025, [PDF](https://people.mpi-sws.org/~bbb/papers/pdf/rtas25-spr.pdf)
  — omits timer interrupts that cannot cause an immediate context switch; a
  useful deadline-batching/omission policy.
- **Timerlat: Real-Time Linux Scheduling Latency Measurements, Tracing, and
  Analysis** — IEEE Transactions on Computers 2025,
  [DOI:10.1109/TC.2025.3566908](https://doi.org/10.1109/TC.2025.3566908) —
  separates timer IRQ latency from thread wakeup latency and attributes noise.

**Gate to promote.** Promote now: `timer.nim` is small and the APIC timer API
already supports one-shot mode; use the current periodic tick as the fallback
baseline in self-tests.

### 3. Interrupt ownership and delegation seam (capability-inspired IRQ objects)

**Idea.** Replace "any kernel code can pass a vector to
`registerIrqHandler()`" with an explicit interrupt object: identity/vector or
line, owner/domain, claim state, mask/unmask authority, acknowledge/EOI
contract, trigger/polarity/routing metadata, and lifetime/revocation rules.
Initially this is a small kernel table; later it becomes the boundary for
IOAPIC/MSI-X routing, isolated drivers, and user-mode interrupt delivery.

**Why Katana.** Katana's architectural direction is capability-inspired,
message-passing isolation, and avoiding monolithic global state. Recent L4/
microkernel systems bind interrupts as capabilities to isolated driver
protection domains; instruction-level verification treats interrupt claims and
MMIO/DMA as owned device state; interrupt-isolation work in confidential VMs
shows that interrupt authenticity and authorization cannot be an afterthought.
We do not have domains yet, so full capabilities are premature, but defining
the ownership seam now prevents the raw-vector API from hardening into a
global mutation surface.

**Concrete probes.**

- Model an `IrqDescriptor` for vectors/lines with state
  `Unclaimed → Claimed → Masked → Active` and an explicit owner token; refuse
  duplicate claims and unmask-without-claim; make EOI valid only for the
  acknowledged owner/vector.
- Separate route configuration (MADT/ACPI/IOAPIC/MSI-X metadata) from handler
  delivery, so future device drivers pass a line/IRQ capability rather than
  writing APIC/IOAPIC registers directly.
- Keep the existing unhandled-vector fail-closed test and add negative tests:
  double claim, wrong-owner EOI/mask, stale handler after revoke, and
  unauthorized unmask.
- Record which operations are mediated by the kernel: vector allocation,
  destination/affinity, priority/TPR, mask, ack/EOI, and spurious handling.

**Reading.**

- **safeL4: Rethinking Safe-Language-Based Single Address Space Microkernels**
  — [arXiv:2610.35999](https://arxiv.org/abs/2610.35999) — 2026. Interrupt
  dispatch remains in the microkernel; drivers bind an `Interrupt` object to an
  IDC interface and access MMIO through `DeviceMemory` capabilities.
- **Fast, Secure, Adaptable: LionsOS Design, Implementation and Performance**
  — [arXiv:2501.06234](https://arxiv.org/abs/2501.06234) — 2025. Event-driven
  isolated single-threaded drivers and zero-copy queue interfaces; practical
  model for driver/interrupt separation.
- **DevLore: Device Interrupt Protection for Confidential VMs** —
  [arXiv:2408.05835](https://arxiv.org/abs/2408.05835) — 2024. Delegate-but-check
  interrupt isolation; registered interrupts and physical authenticity ground
  truth.
- **Verifying Device Drivers with Pancake** —
  [arXiv:2501.08249](https://arxiv.org/abs/2501.08249) — 2025, and the
  follow-up **SMT-based Deductive Verification of Device Drivers using the
  Pancake-to-Viper Transpiler** (2026,
  [PDF](https://trustworthy.systems/publications/papers/Tyler_LZSWTH_26.pdf)) —
  verified single-threaded event handlers with explicit device/OS interfaces.
- **CAPIO: Safe Kernel-Bypass of Commodity Devices using Capabilities** —
  [arXiv:2512.16957](https://arxiv.org/abs/2512.16957) — 2025. Sub-page MMIO
  capability slices; reinforces that interrupt/MMIO ownership should be
  defined at the same boundary.

**Gate to promote.** Promote when adding a second interrupt source (IOAPIC or
MSI-X device) or before exposing drivers outside the kernel. Do not claim
enforcement/revocation guarantees until owner tokens have an actual
capability/domain mechanism.

### 4. Interrupt telemetry, latency budgets, and storm defense

**Idea.** Make interrupts accountable. Timestamp hardware entry and handler
exit (TSC or APIC timer counter), maintain bounded per-vector/per-device
counters and a small lock-free ring of recent ISR timings, and expose worst-case
latency and rate. Add a per-vector budget/credit scheme: when a source exceeds
its budget or storms, mask/coalesce it, record the event, and let deferred work
drain it instead of livelocking the kernel.

**Why Katana.** Latency is now a claim in our tutorial, but we only have a
single `tickCount`. Recent measurement work shows interrupt burstiness can
dominate tail latency and that long-term event monitoring is needed to separate
interrupts from thread execution. Event-triggered systems can be overwhelmed by
out-of-envelope interrupt showers; time-triggered designs are not automatically
immune. A tiny, allocation-free telemetry path is simple and immediately makes
future device/timer work testable.

**Concrete probes.**

- Add a compile-selected or counters-only ISR timing path: entry timestamp in
  assembly before saving registers, exit timestamp after handler/EOI, store a
  bounded max + histogram/ring per vector without allocation in IRQ context.
- Measure hardirq entry latency, handler duration, and idle wake latency under
  synthetic timer rates, self-IPI bursts, and later device IRQs; record QEMU
  numbers rather than assuming hardware behavior.
- Define an interrupt storm policy contract: per-vector max rate / burst
  credits, optional auto-mask with a drain path, and an observable diagnostic
  counter. Test it with a deliberate self-IPI storm and verify the kernel
  remains responsive instead of spinning in handlers.
- Keep telemetry reads out of the critical path via snapshots or a reader
  protocol; never print from an ISR.

**Reading.**

- **Long-term Monitoring of Kernel and Hardware Events to Understand Latency
  Variance (VarMRI)** — [arXiv:2601.10572](https://arxiv.org/abs/2601.10572) —
  2026. Attributes tail-latency variance to interrupt preemption/burstiness
  and shows bursty interrupts can raise p99 while lowering median.
- **Timerlat** — IEEE TC 2025,
  [DOI:10.1109/TC.2025.3566908](https://doi.org/10.1109/TC.2025.3566908) —
  low-overhead tracing and IRQ-vs-thread latency decomposition.
- **Towards Deterministic Sub-0.5 µs Response on Linux through Interrupt
  Isolation** — [arXiv:2509.03855](https://arxiv.org/abs/2509.03855) — 2025.
  Centralized timer handling and IPI suppression; quantifies periodic-tick
  jitter versus isolated execution.
- **Defending Event-Triggered Systems against Out-of-Envelope Environments** —
  [arXiv:2512.06331](https://arxiv.org/abs/2512.06331) — 2025. Threat model for
  interrupt storms and event-triggered overload.
- **IRQ Coloring and the Subtle Art of Mitigating Interrupt-generated
  Interference** — [arXiv:2308.00997](https://arxiv.org/abs/2308.00997) — 2023.
  Fine-grained interrupt classification/masking for mixed-criticality
  interference (multicore-flavored, but the policy idea is portable).

**Gate to promote.** Add the counters/timing seam immediately or alongside the
timer queue; add storm auto-masking when the first device IRQ line exists.

### 5. Deferred-work model: bottom halves vs threaded handlers/direct wake

**Idea.** Decide how an ISR hands work to the rest of the kernel. Options range
from a minimal top half that queues deferred work, to a threaded/preemptible
handler (PREEMPT_RT style), to direct activation that wakes the target task
without an intermediate softirq. The contract must specify: what runs in
hardirq context, what can block, ordering/fairness, whether interrupts stay
enabled, and how wake latency is measured.

**Why Katana.** Right now `timerIrq` only increments a counter and writes EOI.
The first real deferred work will be timer callbacks, device completions, or
scheduler wakeups. Linux experience shows deferred activation can add
non-deterministic latency under load, while always running everything in
hardirq context can starve the rest of the kernel. This should be a small
explicit model before preemptive scheduling or driver interrupts.

**Concrete probes.**

- Define a top-half contract and a simple per-CPU deferred queue (fixed
  capacity, no allocation in hardirq); drain it at a known point, or via a
  dedicated kernel thread later.
- Measure hardirq-only vs direct-wake vs deferred-thread latency with the
  telemetry harness from target 4; include queue-full/backpressure behavior.
- Test ordering and reentrancy: can a second IRQ enqueue while the queue is
  draining? How is EOI ordered relative to deferred work? How are lost
  wakeups prevented between checking a queue and `sti; hlt`?
- Document when a handler is allowed to wake a task directly versus deferring
  (and whether it needs a scheduler/runnable state first).

**Reading.**

- **Scheduling Analysis of UAV Flight Control Workloads using Raspberry Pi 5
  Using PREEMPT_RT Linux** — [arXiv:2604.19275](https://arxiv.org/abs/2604.19275)
  — 2026. Compares deferred SoftIRQ paths with PREEMPT_RT direct activation;
  reports an 88% worst-case latency reduction from flattening activation.
- **Fast, Secure, Adaptable: LionsOS** —
  [arXiv:2501.06234](https://arxiv.org/abs/2501.06234) — 2025. Single-threaded
  event handlers with explicit driver interfaces; shows a clean deferred-work
  boundary compatible with isolation.
- **RTOS Architectures that Solve the Diminishing Bandwidth Problem (with
  Multi-core Support)** — [arXiv:2505.06645](https://arxiv.org/abs/2505.06645)
  — preprint, mixed quality; useful argument for deferred structures and not
  disabling interrupts the application enabled.
- **Proto: A Guided Journey through Modern OS Construction** —
  [arXiv:2504.17984](https://arxiv.org/abs/2504.17984) — 2025. Contrasts
  synchronous UART polling with interrupt-driven I/O; a reminder to defer
  asynchronous complexity until a real consumer needs it.

**Gate to promote.** Promote with the first consumer that needs work beyond
incrementing a counter: timer callbacks, VirtIO completion, or task wakeups.

### 6. Device interrupt delivery and notification policy

**Idea.** When devices arrive, complete the interrupt path in stages: I/O APIC
delivery for legacy lines, MSI/MSI-X for PCIe, one IRQ top half per device
with DMA ownership, then a notification policy seam that chooses interrupt vs
polling vs coalescing per queue and workload. "Calibrated interrupts" let
software mark latency-sensitive requests so the device does not blindly delay
them; coalescing/DVFS trade-offs and interrupt storms require policy, not just
driver defaults.

**Why Katana.** The roadmap's next hardware milestone is framebuffer, PCIe
ECAM, then virtio-blk, poll completions first and add interrupts after. Our
current APIC/IDT foundation is ready for a single device vector, but we have no
IOAPIC, MSI-X table handling, or policy. Recent work shows interrupt
notification is a design space: interrupt coalescing can dominate energy and
tail latency; calibrated interrupts beat device-local heuristics; adaptive
polling and storm defense matter under load. Keep the notification policy
explicit at the device-queue boundary so polling-first VirtIO and later
interrupts share one API.

**Concrete probes.**

- Implement a minimal I/O APIC path from MADT (redirection entries, mask/unmask,
  EOI); route one test source or self-IPI through it before trusting hardware
  lines.
- Map PCIe ECAM/MMIO config, parse MSI/MSI-X capability, allocate a vector per
  queue, and program the MSI-X table with the APIC destination/vector. Define
  vector allocation/ownership using target 3's IRQ object.
- Keep a `NotificationMode = interrupt | polling | hybrid` abstraction at the
  queue interface; implement poll-first VirtIO, then switch to interrupt on
  idle and back to polling under sustained completion pressure.
- Add a coalescing/rate policy seam (hardware ITR/coalescing parameters or
  software batching) with per-request latency hints later; measure latency vs
  completions/CPU. Add storm/backpressure tests from target 4.

**Reading.**

- **Optimizing Storage Performance with Calibrated Interrupts** — OSDI 2021,
  [PDF](https://www.usenix.org/system/files/osdi21-tai.pdf) — software marks
  latency-sensitive requests; modest interface change, large latency/throughput
  gains for NVMe.
- **Taming and Controlling Performance and Energy Trade-offs Automatically in
  Network Applications** — [arXiv:2502.14987](https://arxiv.org/abs/2502.14987)
  — 2025. ITR-delay/coalescing plus DVFS sweet spots; polling can be energy
  efficient when workload-matched.
- **HeteroPod: XPU-Accelerated Infrastructure Offloading for Commodity
  Cloud-Native Applications** — [arXiv:2503.23952](https://arxiv.org/abs/2503.23952)
  — 2025. U-NAPI adapts interrupt vs polling modes; useful pattern for
  queue-level notification policy.
- **Adios to Busy-Waiting for Microsecond-scale Memory Disaggregation** —
  EuroSys 2025, [DOI:10.1145/3689031.3717475](https://doi.org/10.1145/3689031.3717475)
  — yielding vs busy-waiting; tail-latency/head-of-line trade-off when
  microsecond completions replace interrupts.
- **COREC: Concurrent Non-Blocking Single-Queue Receive Driver for Low Latency
  Networking** — [arXiv:2401.12815](https://arxiv.org/abs/2401.12815) — 2024.
  Single-queue concurrency and notification batching context.
- **The NIC should be part of the OS** — [arXiv:2501.10138](https://arxiv.org/abs/2501.10138)
  — 2025. Cache-coherent NIC/OS signaling beyond DMA+interrupt; far-horizon
  context for notification architecture.

**Gate to promote.** Promote after PCIe ECAM and DMA ownership exist and
poll-first virtio-blk works; add interrupts one queue/source at a time.

### 7. Clock-source abstraction and monotonic-time integrity

**Idea.** Treat "current time" as a read-only monotonic value derived from a
chosen, validated clock source (Local APIC timer/current count, TSC, HPET,
PIT calibration), with explicit source switch/migration rules and missed-tick/
overrun accounting. Time writes (wall clock, frequency adjustment) must be a
separate, privileged future API; monotonic time must never move backwards.
Security research on timing stacks reminds us that privileged software and
physical clock components are part of the time trust boundary.

**Why Katana.** We calibrated the APIC timer against the PIT and expose
`ticks`/`uptimeNs`; the TSC is not used yet and the only clock source is the
periodic tick counter. Before adding timeout queues, timers, or wall-clock
concepts, define a small `ClockSource` interface and make missed ticks/excess
latency observable. The timing-security literature is mostly out of scope for
now, but its low-cost lessons (monotonic clock read-only, do not silently
absorb lost ticks, validate source frequency/range, record drift) fit our
current code.

**Concrete probes.**

- Separate `ClockSource` (read raw counter, frequency, stability/quality,
  conversion) from `Timekeeper` (monotonic epoch, overrun accounting, safe
  snapshots). Add a synthetic clock source for deterministic tests.
- Compare APIC current count with the timer deadline after a long masked
  interval to detect missed ticks; report an overrun counter rather than
  pretending ticks happened on time.
- Validate TSC/HPET availability and stability before ever using them; keep PIT
  as a calibration reference only (no PIT IRQ).
- Make all monotonic read APIs interrupt-safe and non-blocking; forbid any
  "set monotonic time" path from normal kernel/driver code.

**Reading.**

- **SoK: State of the time: On Trustworthiness of Digital Clocks** —
  [arXiv:2502.09837](https://arxiv.org/abs/2502.09837) — 2025. Systematic
  security analysis of timing stacks, physical timing components, and trusted
  timing assumptions.
- **Breaking Precision Time: OS Vulnerability Exploits Against IEEE 1588** —
  [arXiv:2510.06421](https://arxiv.org/abs/2510.06421) — 2025. Kernel-level
  clock/time manipulation and the limits of network-level PTP defenses.
- **Resolving Conflicts Between RTOS Timekeeping and Uninterruptable Trusted
  Computing** — [arXiv:2604.24277](https://arxiv.org/abs/2604.24277) — 2026.
  Missed SysTick ticks while interrupts are blocked; compensates the RTOS time
  state on resume without modifying the RTOS.
- **TimeTravel: Real-time Timing Drift Attack on System Time Using Acoustic
  Waves** — USENIX Security 2025,
  [USENIX](https://www.usenix.org/conference/usenixsecurity25/presentation/liu-jianshuo)
  — physical RTC drift via acoustic resonance.
- **Poster Abstract: Time Attacks using Kernel Vulnerabilities** —
  [arXiv:2503.21891](https://arxiv.org/abs/2503.21891) — 2025.

**Gate to promote.** Promote with the timer queue/timeout milestone; defer
wall-clock/PTP/time-trust work until time is writable or externally
synchronized.

## Far-horizon targets and watch list

| Direction | Representative recent work | Suitability now | Gate before revisiting |
| :--- | :--- | :--- | :--- |
| **SMP interrupt routing, affinity, IPI suppression, mixed-criticality IRQ isolation** | Interference-free OS [arXiv:2412.18104](https://arxiv.org/abs/2412.18104); Linux sub-0.5 µs interrupt isolation [arXiv:2509.03855](https://arxiv.org/abs/2509.03855); IRQ Coloring [arXiv:2308.00997](https://arxiv.org/abs/2308.00997); seL4 multikernel IPI API RFC | Low now; Medium later | SMP/AP bring-up, per-CPU state, scheduler/TLB shootdown, and a cross-core coordination design (Barrelfish/message-passing). Keep "avoid unnecessary IPIs" as a design rule now. |
| **User-level interrupts and userspace preemption/device delivery** | NSDI 2025 [The Benefits and Limitations of User Interrupts](https://www.usenix.org/system/files/nsdi25-guo.pdf); SIGMETRICS PER 2025 [Understanding Intel User Interrupts](https://dl.acm.org/doi/10.1145/3744970.3727326); SOSP 2025 [Aeolia](https://doi.org/10.1145/3731569.3764816); SIGMOD 2025 [PreemptDB](https://dl.acm.org/doi/10.1145/3725319); [arXiv:2604.04015](https://arxiv.org/abs/2604.04015); SBB OSDI 2026 [PDF](https://www.usenix.org/system/files/osdi26-hu-kang.pdf) | Low now; High after ring 3/threads | User mode, per-process address spaces, thread/context model, and a decision on UIPI support in QEMU/target CPU. Track delivery authorization and interrupt targeting. |
| **Interrupt virtualization and confidential-computing interrupt isolation** | vCLIC [arXiv:2410.07798](https://arxiv.org/abs/2410.07798); DevLore [arXiv:2408.05835](https://arxiv.org/abs/2408.05835); Heckler [arXiv:2404.03387](https://arxiv.org/abs/2404.03387); PATRONUS [arXiv:2612.20815](https://arxiv.org/abs/2612.20815); machine-checked pKVM [arXiv:2612.35739](https://arxiv.org/abs/2612.35739); SEV-SNP primer [arXiv:2608.04039](https://arxiv.org/abs/2608.04039) | Low | A real hypervisor/guest or intra-kernel compartment model; vGIC/APIC virtualization, interrupt remapping, and authenticated injection requirements. Borrow the authorization/authenticity model, not the ARM/RISC-V mechanisms. |
| **Hardware-assisted interrupt handling and hardware timer queues** | Interrupt Caching (IRIC), IEEE Access 2025 [DOI:10.1109/access.2025.3609234](https://doi.org/10.1109/access.2025.3609234); CVA6-RT [arXiv:2606.26177](https://arxiv.org/abs/2606.26177); hardware timer queue [arXiv:2508.10283](https://arxiv.org/abs/2508.10283); deterministic user-level hardware extension [arXiv:2604.04015](https://arxiv.org/abs/2604.04015) | Low (not software-implementable) | Targeting hardware with those features, or adding emulated models/trace points to understand what software must validate. Treat as assumption/benchmark inputs. |
| **Interrupt-free / dispersed-polling kernels and compiler-transformed polling** | DIP: Eliminating Hardware Interrupts with Dispersed Interrupt Polling, Northwestern TR NU-CS-2025-36 [PDF](https://www.mccormick.northwestern.edu/computer-science/documents/nu-cs-2025-36.pdf); Adios EuroSys 2025 [DOI:10.1145/3689031.3717475](https://doi.org/10.1145/3689031.3717475) | Low/Medium research bet | A workload dominated by polling, compiler/ISA control, or a concrete need for deterministic execution; compare against the simpler per-device interrupt/poll mode in target 6 first. |
| **NIC–OS co-design / cache-coherent device signaling** | The NIC should be part of the OS [arXiv:2501.10138](https://arxiv.org/abs/2501.10138); coherent interconnects (CXL/ECI/CCIX) | Low | CXL/coherent interconnect hardware, a network/device workload, and an OS/device trust model. Keep device notification behind the target 6 abstraction. |
| **Verified interrupt handlers and device drivers** | Pancake Ethernet driver verification [arXiv:2501.08249](https://arxiv.org/abs/2501.08249) + 2026 Pancake-to-Viper [PDF](https://trustworthy.systems/publications/papers/Tyler_LZSWTH_26.pdf); MachCSL xv6 proof [arXiv:2609.04043](https://arxiv.org/abs/2609.04043); safeL4 [arXiv:2610.35999](https://arxiv.org/abs/2610.35999) | Medium long-term | A stable small driver/interrupt API, a verification-friendly language/semantics boundary, and a chosen proof target. Near-term target 1 is the precondition. |
| **Mixed-criticality timing isolation and interrupt storms** | Defending Event-Triggered Systems [arXiv:2512.06331](https://arxiv.org/abs/2512.06331); timing isolation in software-defined vehicles [arXiv:2508.13652](https://arxiv.org/abs/2508.13652); SPR RTAS 2025 [PDF](https://people.mpi-sws.org/~bbb/papers/pdf/rtas25-spr.pdf) | Medium after device IRQs | Priorities/deadlines/scheduling and multiple interrupt sources with independent criticality; first implement storm accounting in target 4. |
| **Wall-clock time, PTP/PTP hardware timestamping, trusted time** | State of the time SoK [arXiv:2502.09837](https://arxiv.org/abs/2502.09837); Breaking Precision Time [arXiv:2510.06421](https://arxiv.org/abs/2510.06421); TimeTravel USENIX Security 2025 [link](https://www.usenix.org/conference/usenixsecurity25/presentation/liu-jianshuo); TEE timekeeping conflict [arXiv:2604.24277](https://arxiv.org/abs/2604.24277) | Low | A network stack/PTP clock, persistent/wall-clock time, or untrusted-domain/TEE model. Until then keep monotonic time read-only and missed-tick accounting visible. |
| **Hardware multi-timer/RTOS tick specialization** | CHRONOS [arXiv:2503.01444](https://arxiv.org/abs/2503.01444); LazyTick TECS 2025 [DOI:10.1145/3762651](https://dl.acm.org/doi/10.1145/3762651) | Low (idea source only) | Multiple exposed hardware timers or an RTOS-style task-release workload. Use the single-timer queue first; revisit multi-timer GCD mapping only if measurements justify it. |

## Other relevant papers surveyed (context)

- **Fast, Secure, Adaptable: LionsOS** —
  [arXiv:2501.06234](https://arxiv.org/abs/2501.06234) — 2025. Isolation-oriented
  OS architecture with isolated drivers and explicit queue interfaces.
- **Proto: A Guided Journey through Modern OS Construction** —
  [arXiv:2504.17984](https://arxiv.org/abs/2504.17984) — 2025. Incremental OS
  design; deliberately keeps UART polling synchronous until an asynchronous
  consumer justifies the complexity.
- **A code-level survey of CPU scheduling mechanisms in open-source embedded
  hypervisors** — [arXiv:2611.27827](https://arxiv.org/abs/2611.27827) — 2026.
  Survey context for one-shot timer/countdown dispatch patterns in hypervisors.
- **Light Virtualization** — [arXiv:2502.15738](https://arxiv.org/abs/2502.15738)
  — 2025. Hardware/coherence-based virtualization; mentions interrupt
  virtualization as a long-term capability.
- **IOMMU Support for Virtual-Address Remote DMA in an ARMv8 environment** —
  [arXiv:2511.19258](https://arxiv.org/abs/2511.19258) — 2025. Context for
  interrupt virtualization in IOMMU/SMMU systems; not x86-specific.
- **CHERIoT-Ibex observational correctness verification** —
  [arXiv:2502.04738](https://arxiv.org/abs/2502.04738) — 2025. Processor
  verification explicitly assumes interrupt liveness/clear semantics; useful
  reminder that hardware/software contracts meet at interrupt assumptions.

## Open tensions to watch

- **Periodic tick vs one-shot/tickless.** Periodic ticks are trivial to reason
  about and test, but waste wakeups and couple timekeeping granularity to a
  timer frequency. One-shot timers introduce re-arm races, overflow, and
  missed-deadline handling (see the Linux hrtick bug); the queue API and
  self-tests must make those cases explicit.
- **Interrupts vs polling/coalescing.** Polling minimizes latency and can save
  energy when load is high, but wastes CPU otherwise; coalescing amortizes
  handler cost but can destroy tail latency for latency-sensitive requests.
  The notification decision belongs at a per-queue policy seam, not hardcoded
  inside drivers.
- **Minimal top half vs direct activation.** Deferring work keeps hardirq
  latency bounded, but intermediate softirq/thread layers can add variable
  latency under load. Decide the wakeup contract before adding a scheduler, and
  measure both paths.
- **Interrupt ownership vs driver simplicity.** Capability-style IRQ objects
  improve isolation/authenticity and enable future user-mode drivers, but can
  become ceremony if they arrive before a second domain or device. Start with
  an explicit ownership table and negative tests; avoid claiming enforcement
  before a real capability mechanism exists.
- **Verification boundary.** Interrupts break sequential/thread-only reasoning
  and can arrive between any two instructions. Static analyses and concurrent
  separation logic need annotations or language semantics to know which
  handoffs mask interrupts. Nim's tooling is less mature than Rust/C; choose a
  small explicit contract and testable invariants first, then borrow analysis
  ideas (interrupt-aware dependency graphs, lazy sequentialization).
- **Time trust and observability.** Monotonic time is currently a pure kernel
  counter with no write path. Once wall-clock/PTP/time adjustment exists,
  privileged software and physical oscillators enter the trust boundary.
  Missed ticks, timer overruns, and clock-source switches should be observable
  events, never silent drift.
- **Hardware assumptions.** xAPIC MMIO, PIT calibration, and later TSC/HPET/
  IOAPIC/MSI-X/UIPI are not interchangeable. Keep clock and interrupt-delivery
  access behind small interfaces so QEMU and future hardware revisions do not
  leak into timer or handler logic.
