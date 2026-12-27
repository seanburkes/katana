# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Now — finish the inner loop (brakes before accelerators)

- [x] Add a local pre-commit hook (or one `just check` target wired into a hook) that
      runs the fast checks before a commit.

## Next milestone — interrupt safety, tickless deadlines, and telemetry

Three ordered checkpoints: first make interrupt masking and interrupt-context
rules explicit and auditable, then replace the fixed periodic tick with a
one-shot deadline queue and free-running time source, then make ISR work
measurable. Normal boot still prints `KATANA: BOOT OK\n` once and sleeps in an
interrupt-enabled idle loop with no periodic timer wakeups.

**Learning goal.** Own what may run when interrupts are masked, make time
event-driven instead of tick-driven, and make interrupt behavior observable.

- **A. Interrupt-safety contract.** Learn why saved-IF restore differs from
  blind `sti`, how nesting depth prevents an inner unlock from re-enabling
  interrupts held by an outer guard, and how interrupt context imposes a
  different execution contract (no serial output, no allocation, no unbounded
  loops, no waiting for interrupts, disciplined EOI). Build a guard API and
  debug/audit counters that make misuse observable instead of silent.
- **B. One-shot deadlines and tickless idle.** Learn how to program the Local
  APIC timer in one-shot mode from a sorted deadline queue, use a free-running
  calibrated TSC for monotonic elapsed time and late-deadline detection, and
  keep time monotonic when interrupts are masked past a deadline. Sleep until
  the next deadline or external interrupt rather than waking 100 times a second.
- **C. Interrupt telemetry.** Learn why ISR latency and frequency need bounded,
  allocation-free accounting; measure entry/exit timestamps and per-vector
  counts without serial I/O in interrupt context, and test a synthetic IPI burst
  against explicit counters.

**Deliverables — A. Interrupt-safety contract**

- Add a nesting-aware interrupt guard (`IrqGuard` + `irqLock`/`irqUnlock`)
  restoring the outermost saved `RFLAGS.IF` instead of assuming interrupts
  should be enabled; track per-CPU disable depth and audit counters for
  unbalanced unlock, wait-for-interrupt while masked or in interrupt context,
  EOI outside an acknowledged real-interrupt handler, duplicate handler
  registration, and registration on exception vectors. Replace all raw
  `irqSave`/`irqRestore` pairs in kernel/test code with the guard.
- Document the ISR contract in code comments and briefing: handlers run with IF
  clear, perform bounded work, write no serial output, allocate nothing, do not
  call `waitForInterrupt` or enable interrupts, and only write EOI for a real
  (non-spurious) acknowledged vector. Keep exception vectors and external
  vectors on the same normalized frame path.
- Add a compile-selected self-test proving nested guard depth/IF restoration,
  violation counters on deliberate misuse, exception/duplicate handler
  rejection, ISR-context visibility, and that the kernel stays responsive after
  recorded violations.

**Deliverables — B. One-shot deadline queue and tickless time**

- Add a fixed-capacity, allocation-free sorted deadline queue with insert,
  cancel, update, next-deadline selection, same-deadline insertion ordering, and
  expired-entry pop. Deterministic unit tests must cover queue full, invalid
  token/callback, cancel/update semantics, same-deadline ties, near-maximum
  deadlines without overflow, and popping deadlines in order.
- Calibrate a free-running time source (TSC via `rdtsc`) against the same
  polled PIT channel-2 reference already used for the LAPIC timer; reject
  implausible frequencies and use overflow-safe nanosecond conversions. Derive
  monotonic `uptimeNs()` and logical 10 ms tick counts from it so time keeps
  advancing while interrupts are masked or the timer is stopped.
- Program the Local APIC timer in one-shot mode for the next queued deadline
  (capped to the 32-bit initial count, re-arming on chunk expiry). Replace the
  normal-boot periodic tick and `sti; hlt` idle loop with a timer-aware idle
  path that stops the timer when no deadlines exist and sleeps until a deadline
  or external interrupt; keep the ISR bounded by limiting callback drains per
  interrupt and deferring remaining work to a minimal re-arm.
- Run timer callbacks in timer-interrupt context after bounded drain, before
  EOI. Track late timer interrupts and overdue deadline callbacks with explicit
  overrun counters, and keep uptime monotonic when interrupts are held off past
  a deadline. Test: no timer IRQs during idle with no deadlines; a deadline
  fires once at roughly the requested delay; cancel/update suppress/re-time
  callbacks; an already-due deadline does not race away into a long `hlt`; and
  masking interrupts past a deadline still advances uptime and increments the
  overrun counters when interrupts resume.

**Deliverables — C. Interrupt telemetry**

- Add allocation-free per-vector counters and a small fixed ring of recent ISR
  samples: entry/exit TSC timestamps and duration, per-vector count/max/last
  duration, and interrupt-context violation/EOI-violation counters. Record
  samples in the shared dispatch path for external vectors without printing;
  expose snapshot/read APIs that are safe to call with interrupts enabled.
- Add a synthetic IPI burst self-test (bounded count, no unbounded loop) that
  verifies per-vector counts, non-zero measured durations, ring samples, and
  that the kernel remains responsive. Storm auto-masking/coalescing policy
  stays deferred until a real device IRQ line exists.

**Reproducible commands**

- `just build` — unchanged build entry point.
- `just check-elf` — existing ELF/segment/request/symbol/no-FP-SIMD checks still pass.
- `just check` — normal boot still emits exactly one `KATANA: BOOT OK\n`, now
  idles tickless with no extra output.
- `just test-irqsafety` — boot interrupt-safety/telemetry self-test; assert
  `KATANA: IRQSAFE OK\n` once.
- `just test-time` — updated boot test for TSC calibration, deadline queue
  unit tests, tickless idle, deadline timing, and overrun/monotonicity cases;
  assert `KATANA: TIME OK\n` once.
- `just test-interrupts`, `just test-exceptions`, `just test-memory`,
  `just test-paging` — existing milestones still pass unchanged (updated only
  where they referenced removed raw helpers/periodic-tick expectations).
- `just debug` — GDB/QEMU inspection of `RFLAGS.IF`, guard depth, LVT one-shot
  mode/initial count, TSC calibration, deadline queue state, telemetry counters,
  and monotonic time across a masked interval.

**Observable acceptance criterion**

- **A.** `just test-irqsafety` prints exactly one `KATANA: IRQSAFE OK\n` after
  proving: nested guards preserve outer IF state and depth; deliberate
  unbalanced unlock/wait-while-masked/EOI-outside-handler increment the expected
  audit counters without hanging or corrupting ISR state; exception-vector and
  duplicate handler registrations are refused; handler context is visible only
  during dispatch; self-IPI telemetry counts/durations/ring samples advance; and
  a bounded self-IPI burst leaves the kernel responsive.
- **B.** `just test-time` prints exactly one `KATANA: TIME OK\n` after proving:
  calibrated TSC/LAPIC rates are in range; deterministic queue unit tests pass;
  LVT timer is unmasked one-shot with the timer vector; idle with no deadlines
  produces no timer IRQs while uptime advances against the PIT reference;
  a scheduled callback fires within tolerance and advances uptime monotonically;
  cancel/update and already-due deadlines behave as specified; and masking
  interrupts past a deadline produces nonzero overrun accounting plus monotonic
  uptime that covers the masked interval. Normal boot under GDB shows no
  periodic timer interrupt storm and a stopped or far-future LVT timer while
  idle with no deadlines.
- **C.** Telemetry snapshots expose per-vector counts, max/last duration, and
  ring records without changing serial output; the serial line-count assertions
  confirm no ISR printing.

**Verification checks**

- `just check-elf` still rejects undefined symbols, forbidden sections,
  relocations, writable+executable segments, TLS, and FP/SIMD operands.
- `just check`, `just test-irqsafety`, `just test-time`, `just test-interrupts`,
  `just test-exceptions`, `just test-memory`, and `just test-paging` pass with
  exact serial line-count assertions and QEMU still alive in the expected
  halt/idle loop.
- Record actual observed TSC/LAPIC frequencies, deadline/overrun values,
  telemetry samples, and tolerances in a new tutorial
  `docs/tutorial/05-interrupt-safety-and-tickless-time.md`, written after
  acceptance from real command output.

**Out of scope**

- Capability-style IRQ ownership/delegation objects and revocation semantics
  (rank 3 design seam), deferred-work/bottom-half queues or kernel threads
  beyond bounded timer callback invocation (rank 5), and device IRQ delivery
  through I/O APIC/MSI/MSI-X with storm auto-masking (rank 6).
- HPET/RTC/clock-source switching, wall-clock/PTP time, sub-tick precision,
  and full clock-source abstraction beyond the TSC timebase calibrated against
  PIT channel 2.
- SMP/APs, cross-CPU IPIs, per-CPU interrupt stacks/state, preemption, context
  switching, locks/spinlocks, user mode, syscalls, and FP/SIMD save/restore.
- General static analysis or formal verification of interrupt-aware locks;
  this milestone defines the guard API, written contract, and runtime audit
  checks needed before those are useful.

## Later
